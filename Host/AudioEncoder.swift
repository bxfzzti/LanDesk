import Foundation
import AudioToolbox

final class AudioEncoder {
    private let queue = DispatchQueue(label: "com.landesk.audioencoder", qos: .userInitiated)
    private var converter: AudioConverterRef?
    private var pcmAccum = Data()
    private var seq: UInt16 = 0
    private(set) var magicCookie = Data()
    private let pcmScratch = UnsafeMutablePointer<UInt8>.allocate(capacity: 512 * 4)

    var onEncodedFrame: ((Data, UInt16, UInt32) -> Void)?

    private let frameBytes = 512 * 4 // 512 stereo Int16 samples = 2048 bytes (~10.67 ms at 48kHz)

    init() {
        setupConverter()
    }

    deinit {
        if let c = converter {
            AudioConverterDispose(c)
            converter = nil
        }
        pcmScratch.deallocate()
    }

    private func setupConverter() {
        var inFmt = AudioStreamBasicDescription(
            mSampleRate: 48000.0,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 16,
            mReserved: 0
        )

        var outFmt = AudioStreamBasicDescription(
            mSampleRate: 48000.0,
            mFormatID: kAudioFormatMPEG4AAC_ELD,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: 512,
            mBytesPerFrame: 0,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 0,
            mReserved: 0
        )

        var conv: AudioConverterRef?
        let st = AudioConverterNew(&inFmt, &outFmt, &conv)
        guard st == noErr, let c = conv else {
            HostLog.error("AudioEncoder AudioConverterNew(AAC-ELD) failed: \(st)")
            return
        }

        var bitrate: UInt32 = 64000
        AudioConverterSetProperty(c, kAudioConverterEncodeBitRate, UInt32(MemoryLayout<UInt32>.size), &bitrate)

        var cookieSize: UInt32 = 0
        if AudioConverterGetPropertyInfo(c, kAudioConverterCompressionMagicCookie, &cookieSize, nil) == noErr, cookieSize > 0 {
            var cookie = Data(count: Int(cookieSize))
            let cst = cookie.withUnsafeMutableBytes { raw -> OSStatus in
                guard let ptr = raw.baseAddress else { return -1 }
                return AudioConverterGetProperty(c, kAudioConverterCompressionMagicCookie, &cookieSize, ptr)
            }
            if cst == noErr {
                self.magicCookie = cookie
            }
        }
        self.converter = c
        HostLog.info("AudioEncoder AAC-ELD 64kbps initialized (cookie=\(self.magicCookie.count)B)")
    }

    /// Clears buffered PCM and encoder state after silence without resetting `seq`
    /// so clients never reject resumed audio packets as stale sequence numbers.
    func flushForSilence() {
        queue.async { [weak self] in
            self?.pcmAccum.removeAll(keepingCapacity: true)
            if let c = self?.converter {
                AudioConverterReset(c)
            }
        }
    }

    func reset() {
        queue.async { [weak self] in
            self?.pcmAccum.removeAll(keepingCapacity: true)
            self?.seq = 0
            if let c = self?.converter {
                AudioConverterReset(c)
            }
        }
    }

    func encode(pcm: Data, timestampMs: UInt32) {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.encodeLocked(pcm: pcm, timestampMs: timestampMs)
        }
    }

    func encodeSyncForTest(pcm: Data) -> Data? {
        var result: Data?
        queue.sync {
            let prevCb = self.onEncodedFrame
            self.onEncodedFrame = { data, _, _ in
                result = data
            }
            self.encodeLocked(pcm: pcm, timestampMs: 0)
            self.onEncodedFrame = prevCb
        }
        return result
    }

    private func encodeLocked(pcm: Data, timestampMs: UInt32) {
        guard let c = converter else { return }
        pcmAccum.append(pcm)

        while pcmAccum.count >= frameBytes {
            pcmAccum.copyBytes(to: pcmScratch, count: frameBytes)
            pcmAccum.removeSubrange(0..<frameBytes)

            var inCtx = PCMInputContext(ptr: pcmScratch, total: frameBytes, offset: 0)
            var outBuf = [UInt8](repeating: 0, count: 1024)
            var outDesc = AudioStreamPacketDescription()
            var outPkts: UInt32 = 1

            let st: OSStatus = outBuf.withUnsafeMutableBytes { outRaw in
                guard let outPtr = outRaw.baseAddress else { return -1 }
                var abl = AudioBufferList(
                    mNumberBuffers: 1,
                    mBuffers: AudioBuffer(
                        mNumberChannels: 2,
                        mDataByteSize: UInt32(outRaw.count),
                        mData: outPtr
                    )
                )
                return withUnsafeMutablePointer(to: &inCtx) { ctxPtr in
                    AudioConverterFillComplexBuffer(
                        c,
                        Self.inputDataProc,
                        ctxPtr,
                        &outPkts,
                        &abl,
                        &outDesc
                    )
                }
            }

            if st == noErr, outPkts > 0, outDesc.mDataByteSize > 0 {
                let startOff = Int(outDesc.mStartOffset)
                let size = Int(outDesc.mDataByteSize)
                if startOff + size <= outBuf.count {
                    seq &+= 1
                    let encoded = Data(outBuf[startOff..<(startOff + size)])
                    onEncodedFrame?(encoded, seq, timestampMs)
                }
            }
        }
    }

    private struct PCMInputContext {
        let ptr: UnsafeMutablePointer<UInt8>
        let total: Int
        var offset: Int
    }

    private static let inputDataProc: AudioConverterComplexInputDataProc = { _, ioNumberDataPackets, ioData, _, inUserData in
        guard let user = inUserData else {
            ioNumberDataPackets.pointee = 0
            return -1
        }
        let ctx = user.assumingMemoryBound(to: PCMInputContext.self)
        let availFrames = (ctx.pointee.total - ctx.pointee.offset) / 4
        if availFrames <= 0 {
            ioNumberDataPackets.pointee = 0
            return -1
        }
        let take = min(Int(ioNumberDataPackets.pointee), availFrames)
        let byteCount = take * 4
        ioData.pointee.mNumberBuffers = 1
        ioData.pointee.mBuffers.mNumberChannels = 2
        ioData.pointee.mBuffers.mData = UnsafeMutableRawPointer(ctx.pointee.ptr.advanced(by: ctx.pointee.offset))
        ioData.pointee.mBuffers.mDataByteSize = UInt32(byteCount)
        ioNumberDataPackets.pointee = UInt32(take)
        ctx.pointee.offset += byteCount
        return noErr
    }
}
