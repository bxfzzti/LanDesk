import Foundation
import VideoToolbox
import CoreMedia
import CoreVideo

enum VideoCodecMode: String {
    case h264 = "h264"
    case hevc = "hevc"
}

final class VideoEncoder {
    private var session: VTCompressionSession?
    private let queue = DispatchQueue(label: "com.landesk.videoencoder")
    private var width: Int32 = 0
    private var height: Int32 = 0
    private var fps: Int = 60
    private var bitrateMbps: Int = 20
    private(set) var codecMode: VideoCodecMode = .h264
    private var matchNativeTransferFunction: Bool = false
    private var forceNextKeyframe = true
    private var lastConfigData: Data?
    private let configLock = NSLock()
    private var lastPixelBuffer: CVPixelBuffer?
    private var lastPts: CMTime = .zero
    private var lastSubmittedPts: CMTime = .invalid
    private var lastTimestampMs: UInt32 = 0
    private var lastForcedIdrAtNs: UInt64 = 0
    private var consecutiveEncodeErrors = 0
    private var sessionGeneration: UInt64 = 1
    private let genLock = NSLock()

    private func currentGeneration() -> UInt64 {
        genLock.lock()
        let g = sessionGeneration
        genLock.unlock()
        return g
    }

    var onConfig: ((Data) -> Void)?
    var onFrame: ((Data, Bool, UInt32) -> Void)?

    func configure(width: Int, height: Int, fps: Int, bitrateMbps: Int, codec: VideoCodecMode = .h264, matchNativeTransferFunction: Bool = false) {
        queue.sync {
            let w = Int32(width)
            let h = Int32(height)
            self.configLock.lock()
            self.lastConfigData = nil
            self.configLock.unlock()
            if self.session != nil && self.width == w && self.height == h && self.codecMode == codec && self.matchNativeTransferFunction == matchNativeTransferFunction {
                let fpsChanged = (self.fps != fps)
                self.fps = fps
                self.bitrateMbps = bitrateMbps
                if fpsChanged {
                    self.invalidateLocked()
                    self.forceNextKeyframe = true
                    self.createSessionLocked()
                    return
                }
                self.applyRatePropertiesLocked()
                self.forceNextKeyframe = true
                return
            }
            self.invalidateLocked()
            self.width = w
            self.height = h
            self.fps = fps
            self.bitrateMbps = bitrateMbps
            self.codecMode = codec
            self.matchNativeTransferFunction = matchNativeTransferFunction
            self.forceNextKeyframe = true
            self.createSessionLocked()
        }
    }

    func forceKeyframe(reencodeLastFrame: Bool = true) {
        queue.async {
            if reencodeLastFrame, self.session != nil, let pb = self.lastPixelBuffer {
                let nowNs = DispatchTime.now().uptimeNanoseconds
                let elapsed = nowNs >= self.lastForcedIdrAtNs ? (nowNs - self.lastForcedIdrAtNs) : 100_000_000
                guard elapsed >= 100_000_000 else {
                    self.forceNextKeyframe = true
                    return
                }
                self.lastForcedIdrAtNs = nowNs
                self.configLock.lock()
                self.lastConfigData = nil
                self.configLock.unlock()
                let basePts = self.lastSubmittedPts.isValid
                    ? self.lastSubmittedPts
                    : (self.lastPts.isValid ? self.lastPts : .zero)
                let nextPts = CMTimeAdd(basePts, CMTime(value: 1, timescale: 1000))
                self.lastPts = nextPts
                self.lastTimestampMs = self.lastTimestampMs &+ 1
                self.forceNextKeyframe = false
                self.encodeLocked(pixelBuffer: pb, pts: nextPts, timestampMs: self.lastTimestampMs, forceKey: true)
                return
            }
            self.forceNextKeyframe = true
            self.configLock.lock()
            self.lastConfigData = nil
            self.configLock.unlock()
        }
    }

    private func noteAsyncEncodeError() {
        queue.async { [weak self] in
            self?.forceNextKeyframe = true
        }
    }

    func updateBitrate(_ mbps: Int) {
        queue.async {
            self.bitrateMbps = max(4, min(60, mbps))
            self.applyRatePropertiesLocked()
        }
    }

    func encode(pixelBuffer: CVPixelBuffer, pts: CMTime, timestampMs: UInt32) {
        queue.async { [weak self] in
            guard let self = self else { return }
            let pw = Int32(CVPixelBufferGetWidth(pixelBuffer))
            let ph = Int32(CVPixelBufferGetHeight(pixelBuffer))
            if self.session == nil || self.width != pw || self.height != ph {
                self.invalidateLocked()
                self.width = pw
                self.height = ph
                self.forceNextKeyframe = true
                self.createSessionLocked()
            }
            var submitPts = pts
            if self.lastSubmittedPts.isValid && CMTimeCompare(submitPts, self.lastSubmittedPts) <= 0 {
                submitPts = CMTimeAdd(self.lastSubmittedPts, CMTime(value: 1, timescale: 1000))
            }
            self.lastPixelBuffer = pixelBuffer
            self.lastPts = submitPts
            self.lastTimestampMs = timestampMs

            let forceKey = self.forceNextKeyframe
            if forceKey {
                self.forceNextKeyframe = false
            }
            self.encodeLocked(pixelBuffer: pixelBuffer, pts: submitPts, timestampMs: timestampMs, forceKey: forceKey)
        }
    }

    private func encodeLocked(pixelBuffer: CVPixelBuffer, pts: CMTime, timestampMs: UInt32, forceKey: Bool) {
        guard let sess = self.session else { return }
        self.lastSubmittedPts = pts
        var frameProps: CFDictionary?
        if forceKey {
            frameProps = [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary
        }

        let gen = currentGeneration()
        let ctx = Unmanaged.passRetained(FrameContext(encoder: self, tsMs: timestampMs, generation: gen)).toOpaque()
        let status = VTCompressionSessionEncodeFrame(
            sess,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            duration: CMTime(value: 1, timescale: Int32(max(1, self.fps))),
            frameProperties: frameProps,
            sourceFrameRefcon: ctx,
            infoFlagsOut: nil
        )
        if status != noErr {
            Unmanaged<FrameContext>.fromOpaque(ctx).release()
            consecutiveEncodeErrors += 1
            HostLog.error("VideoEncoder encode failed: \(status) (streak=\(consecutiveEncodeErrors)); recreating session")
            invalidateLocked()
            forceNextKeyframe = true
            createSessionLocked()
            return
        }
        consecutiveEncodeErrors = 0
    }

    func invalidate() {
        queue.sync {
            self.invalidateLocked()
        }
    }

    private func invalidateLocked() {
        genLock.lock()
        sessionGeneration &+= 1
        genLock.unlock()
        if let s = session {
            VTCompressionSessionCompleteFrames(s, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(s)
            session = nil
        }
        lastPixelBuffer = nil
        lastSubmittedPts = .invalid
        consecutiveEncodeErrors = 0
        configLock.lock()
        lastConfigData = nil
        configLock.unlock()
    }

    private func createSessionLocked() {
        guard width > 0, height > 0 else { return }

        let encoderSpec: [String: Any] = [
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder as String: true
        ]
        var outSession: VTCompressionSession?
        let callback: VTCompressionOutputCallback = { _, sourceFrameRefcon, status, _, sampleBuffer in
            guard let refcon = sourceFrameRefcon else { return }
            let frameCtx = Unmanaged<FrameContext>.fromOpaque(refcon).takeRetainedValue()
            guard let enc = frameCtx.encoder else { return }
            guard frameCtx.generation == enc.currentGeneration() else { return }
            guard status == noErr, let sbuf = sampleBuffer else {
                HostLog.error("VideoEncoder output error status=\(status) ts=\(frameCtx.tsMs)")
                enc.noteAsyncEncodeError()
                return
            }
            enc.handleEncodedSample(sbuf, tsMs: frameCtx.tsMs, generation: frameCtx.generation)
        }

        let cmCodec: CMVideoCodecType = (codecMode == .hevc) ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: width,
            height: height,
            codecType: cmCodec,
            encoderSpecification: encoderSpec as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: callback,
            refcon: nil,
            compressionSessionOut: &outSession
        )
        guard status == noErr, let sess = outSession else {
            HostLog.error("VideoEncoder VTCompressionSessionCreate(\(width)x\(height) @\(fps) \(codecMode.rawValue)) failed: \(status)")
            return
        }

        VTSessionSetProperty(sess, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(sess, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(sess, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: NSNumber(value: 0))
        VTSessionSetProperty(sess, key: kVTCompressionPropertyKey_ColorPrimaries, value: kCVImageBufferColorPrimaries_ITU_R_709_2)
        let transferFn = matchNativeTransferFunction
            ? kCVImageBufferTransferFunction_ITU_R_709_2
            : kCVImageBufferTransferFunction_sRGB
        VTSessionSetProperty(sess, key: kVTCompressionPropertyKey_TransferFunction, value: transferFn)
        VTSessionSetProperty(sess, key: kVTCompressionPropertyKey_YCbCrMatrix, value: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        if codecMode == .hevc {
            VTSessionSetProperty(sess, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_HEVC_Main_AutoLevel)
        } else {
            VTSessionSetProperty(sess, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_High_AutoLevel)
            VTSessionSetProperty(sess, key: kVTCompressionPropertyKey_H264EntropyMode, value: kVTH264EntropyMode_CABAC)
        }
        // Infinite GOP: keyframes only on connect, reconfigure, or explicit PLI
        VTSessionSetProperty(sess, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: 0))
        self.session = sess
        applyRatePropertiesLocked()
        let prepStatus = VTCompressionSessionPrepareToEncodeFrames(sess)
        if prepStatus != noErr {
            HostLog.error("VideoEncoder PrepareToEncodeFrames(\(width)x\(height) @\(fps)) failed: \(prepStatus)")
        }
    }

    private func applyRatePropertiesLocked() {
        guard let sess = session else { return }
        let bps = bitrateMbps * 1_000_000
        let maxBytesPerSec = max(500_000, Int(Double(bps) / 8.0 * 1.35))
        VTSessionSetProperty(sess, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: fps))
        VTSessionSetProperty(sess, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: bps))
        VTSessionSetProperty(sess, key: kVTCompressionPropertyKey_DataRateLimits, value: [maxBytesPerSec, 1.0] as CFArray)
    }

    private func handleEncodedSample(_ sampleBuffer: CMSampleBuffer, tsMs: UInt32, generation: UInt64) {
        guard generation == currentGeneration() else { return }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]]
        let notSync = (attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false
        let isKeyframe = !notSync

        if isKeyframe, let fmt = CMSampleBufferGetFormatDescription(sampleBuffer),
           let cfg = Self.extractParameterSets(fmt) {
            configLock.lock()
            let stillCurrent = (generation == currentGeneration())
            let shouldEmit = stillCurrent && (cfg != lastConfigData)
            if shouldEmit {
                lastConfigData = cfg
            }
            configLock.unlock()
            if shouldEmit {
                onConfig?(cfg)
            }
        }

        guard let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
        var totalLen: Int = 0
        var ptr: UnsafeMutablePointer<Int8>?
        let status = CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &totalLen, dataPointerOut: &ptr)
        let data: Data
        if status == kCMBlockBufferNoErr, let rawPtr = ptr, totalLen > 0, CMBlockBufferIsRangeContiguous(block, atOffset: 0, length: totalLen) {
            data = Data(bytes: rawPtr, count: totalLen)
        } else {
            let blockLen = CMBlockBufferGetDataLength(block)
            guard blockLen > 0 else { return }
            var copied = Data(count: blockLen)
            let copyStatus = copied.withUnsafeMutableBytes { raw -> OSStatus in
                guard let dst = raw.baseAddress else { return kCMBlockBufferBadPointerParameterErr }
                return CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: blockLen, destination: dst)
            }
            guard copyStatus == kCMBlockBufferNoErr else { return }
            data = copied
        }
        onFrame?(data, isKeyframe, tsMs)
    }

    private static func extractParameterSets(_ fmt: CMFormatDescription) -> Data? {
        let subType = CMFormatDescriptionGetMediaSubType(fmt)
        if subType == kCMVideoCodecType_HEVC {
            var vpsPtr: UnsafePointer<UInt8>?
            var vpsSize: Int = 0
            var count: Int = 0
            guard CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                fmt, parameterSetIndex: 0, parameterSetPointerOut: &vpsPtr, parameterSetSizeOut: &vpsSize,
                parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil
            ) == noErr, let vps = vpsPtr, count >= 3 else { return nil }

            var spsPtr: UnsafePointer<UInt8>?
            var spsSize: Int = 0
            guard CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                fmt, parameterSetIndex: 1, parameterSetPointerOut: &spsPtr, parameterSetSizeOut: &spsSize,
                parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil
            ) == noErr, let sps = spsPtr else { return nil }

            var ppsPtr: UnsafePointer<UInt8>?
            var ppsSize: Int = 0
            guard CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                fmt, parameterSetIndex: 2, parameterSetPointerOut: &ppsPtr, parameterSetSizeOut: &ppsSize,
                parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil
            ) == noErr, let pps = ppsPtr else { return nil }

            var out = Data(capacity: 7 + vpsSize + spsSize + ppsSize)
            out.append(0x02) // HEVC marker
            var vLenBE = UInt16(vpsSize).bigEndian
            var sLenBE = UInt16(spsSize).bigEndian
            var pLenBE = UInt16(ppsSize).bigEndian
            out.append(Data(bytes: &vLenBE, count: 2))
            out.append(vps, count: vpsSize)
            out.append(Data(bytes: &sLenBE, count: 2))
            out.append(sps, count: spsSize)
            out.append(Data(bytes: &pLenBE, count: 2))
            out.append(pps, count: ppsSize)
            return out
        }

        var spsPtr: UnsafePointer<UInt8>?
        var spsSize: Int = 0
        var count: Int = 0
        var nalHeaderLen: Int32 = 0
        guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            fmt, parameterSetIndex: 0, parameterSetPointerOut: &spsPtr, parameterSetSizeOut: &spsSize,
            parameterSetCountOut: &count, nalUnitHeaderLengthOut: &nalHeaderLen
        ) == noErr, let sps = spsPtr, count >= 2 else { return nil }

        var ppsPtr: UnsafePointer<UInt8>?
        var ppsSize: Int = 0
        guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            fmt, parameterSetIndex: 1, parameterSetPointerOut: &ppsPtr, parameterSetSizeOut: &ppsSize,
            parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil
        ) == noErr, let pps = ppsPtr else { return nil }

        var out = Data(capacity: 4 + spsSize + ppsSize)
        var sLenBE = UInt16(spsSize).bigEndian
        var pLenBE = UInt16(ppsSize).bigEndian
        out.append(Data(bytes: &sLenBE, count: 2))
        out.append(sps, count: spsSize)
        out.append(Data(bytes: &pLenBE, count: 2))
        out.append(pps, count: ppsSize)
        return out
    }

    private final class FrameContext {
        weak var encoder: VideoEncoder?
        let tsMs: UInt32
        let generation: UInt64
        init(encoder: VideoEncoder, tsMs: UInt32, generation: UInt64) {
            self.encoder = encoder
            self.tsMs = tsMs
            self.generation = generation
        }
    }
}
