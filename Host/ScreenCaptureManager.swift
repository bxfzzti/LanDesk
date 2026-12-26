import Foundation
import AppKit
import ScreenCaptureKit
import CoreMedia
import CoreVideo
import CoreGraphics
import AudioToolbox

final class ScreenCaptureManager: NSObject, SCStreamOutput, SCStreamDelegate {
    struct DisplayInfo {
        let id: CGDirectDisplayID
        let name: String
        let width: Int
        let height: Int
        let isMain: Bool
    }

    static func listPhysicalDisplays(excluding excludedID: CGDirectDisplayID) async -> [DisplayInfo] {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false) else {
            return []
        }
        let screenNames: [CGDirectDisplayID: String] = await MainActor.run {
            var map: [CGDirectDisplayID: String] = [:]
            for scr in NSScreen.screens {
                if let num = scr.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
                    map[CGDirectDisplayID(num.uint32Value)] = scr.localizedName
                }
            }
            return map
        }
        let mainID = CGMainDisplayID()
        var seen: Set<CGDirectDisplayID> = []
        var result: [DisplayInfo] = []
        var fallbackIndex = 1
        for d in content.displays {
            if excludedID != 0 && d.displayID == excludedID {
                continue
            }
            if seen.contains(d.displayID) { continue }
            seen.insert(d.displayID)
            let name = screenNames[d.displayID] ?? "显示器 \(fallbackIndex)"
            fallbackIndex += 1
            let mode = CGDisplayCopyDisplayMode(d.displayID)
            let w = mode?.pixelWidth ?? d.width
            let h = mode?.pixelHeight ?? d.height
            result.append(DisplayInfo(id: d.displayID, name: name, width: w, height: h, isMain: d.displayID == mainID))
        }
        return result
    }
    private var stream: SCStream?
    private let videoQueue = DispatchQueue(label: "com.landesk.capture.video")
    private let audioQueue = DispatchQueue(label: "com.landesk.capture.audio")
    private let startTimeNs = DispatchTime.now().uptimeNanoseconds

    private(set) var activeDisplayID: CGDirectDisplayID = CGMainDisplayID()
    private(set) var logicalWidth: Int = 1920
    private(set) var logicalHeight: Int = 1080
    private(set) var pixelWidth: Int = 1920
    private(set) var pixelHeight: Int = 1080
    private(set) var scaleFactor: Double = 1.0
    private var silentAudioStreak: Int = 0
    private let pacingLock = NSLock()
    private var lastInputAtNs: UInt64 = DispatchTime.now().uptimeNanoseconds
    private var lastAudioActiveAtNs: UInt64 = 0
    private var lastEncodedFrameAtNs: UInt64 = 0
    private var configuredFps: Int = 60
    private var forceNextFrame: Bool = false
    private var activeFilter: SCContentFilter?
    private var activeShowsCursor: Bool = false
    private var activeScalesToFit: Bool = false

    var onVideoFrame: ((CVPixelBuffer, CMTime, UInt32, [CGRect]) -> Void)?
    var onAudioPCM: ((Data, UInt32) -> Void)?
    var onAudioSilence: (() -> Void)?
    var onError: ((String) -> Void)?

    private func setActiveFilter(_ filter: SCContentFilter, showCursor: Bool, scalesToFit: Bool) {
        pacingLock.lock()
        self.activeFilter = filter
        self.activeShowsCursor = showCursor
        self.activeScalesToFit = scalesToFit
        pacingLock.unlock()
    }

    private func clearActiveFilter() {
        pacingLock.lock()
        self.activeFilter = nil
        pacingLock.unlock()
    }

    private func resetPacingState(fps: Int) {
        pacingLock.lock()
        configuredFps = fps
        lastEncodedFrameAtNs = 0
        lastInputAtNs = DispatchTime.now().uptimeNanoseconds
        forceNextFrame = true
        pacingLock.unlock()
    }

    func requestImmediateFrame() {
        let now = DispatchTime.now().uptimeNanoseconds
        pacingLock.lock()
        forceNextFrame = true
        lastInputAtNs = now
        pacingLock.unlock()
    }

    func noteUserInput() {
        let now = DispatchTime.now().uptimeNanoseconds
        pacingLock.lock()
        lastInputAtNs = now
        pacingLock.unlock()
    }

    static func shouldEmitFrame(nowNs: UInt64, lastInputNs: UInt64, lastEmitNs: UInt64, configuredFps: Int) -> Bool {
        if lastEmitNs == 0 {
            return true
        }
        let idleNs = nowNs >= lastInputNs ? (nowNs - lastInputNs) : 0
        if idleNs < 1_500_000_000 {
            return true
        }
        let minIntervalNs: UInt64
        if idleNs < 6_000_000_000 {
            if configuredFps <= 15 { return true }
            minIntervalNs = 66_000_000 // ~15 fps during short passive watch
        } else if idleNs < 15_000_000_000 {
            minIntervalNs = 125_000_000 // ~8 fps during medium idle watch
        } else {
            minIntervalNs = 250_000_000 // ~4 fps during long idle watch
        }
        let elapsed = nowNs >= lastEmitNs ? (nowNs - lastEmitNs) : minIntervalNs
        return elapsed >= minIntervalNs
    }

    static func isSilentPCM(_ data: Data) -> Bool {
        let sampleCount = data.count / MemoryLayout<Int16>.size
        guard sampleCount > 0 else { return true }
        return data.withUnsafeBytes { raw in
            guard let ptr = raw.bindMemory(to: Int16.self).baseAddress else { return true }
            for i in 0..<sampleCount {
                let s = Int32(ptr[i])
                if abs(s) >= 8 {
                    return false
                }
            }
            return true
        }
    }

    private func currentTimestampMs() -> UInt32 {
        let elapsed = (DispatchTime.now().uptimeNanoseconds &- startTimeNs) / 1_000_000
        return UInt32(truncatingIfNeeded: elapsed)
    }

    func start(displayID: CGDirectDisplayID, fps: Int, maxWidth: Int, audioEnabled: Bool, showCursor: Bool, preferBGRA: Bool = false) async throws -> (width: Int, height: Int, scale: Double) {
        await stop()

        let pickDisplay: (SCShareableContent) -> SCDisplay? = { content in
            if let exact = content.displays.first(where: { $0.displayID == displayID }) {
                return exact
            }
            if displayID != 0 {
                return content.displays.first(where: { CGDisplayMirrorsDisplay($0.displayID) == displayID })
            }
            return nil
        }

        var content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        var selectedDisplay = pickDisplay(content)

        // Wait up to 1.5s for newly created CGVirtualDisplay to register in ScreenCaptureKit
        if selectedDisplay == nil && displayID != CGMainDisplayID() && displayID != 0 {
            for _ in 0..<10 {
                try? await Task.sleep(nanoseconds: 150_000_000)
                content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                if let found = pickDisplay(content) {
                    selectedDisplay = found
                    break
                }
            }
        }

        if selectedDisplay == nil {
            selectedDisplay = content.displays.first(where: { $0.displayID == CGMainDisplayID() })
                ?? content.displays.first
        }

        guard let display = selectedDisplay else {
            throw NSError(domain: "LanDesk", code: -1, userInfo: [NSLocalizedDescriptionKey: "未找到可用显示器"])
        }

        self.activeDisplayID = display.displayID
        let mode = CGDisplayCopyDisplayMode(display.displayID)
        let logW = max(640, display.width)
        let logH = max(480, display.height)
        let rawPxW = mode?.pixelWidth ?? logW
        let rawPxH = mode?.pixelHeight ?? logH

        let capLimit = max(1024, min(3840, maxWidth))
        var capW = rawPxW
        var capH = rawPxH
        if capW > capLimit {
            let ratio = Double(capLimit) / Double(capW)
            capW = capLimit
            capH = max(480, Int((Double(capH) * ratio).rounded()) & ~1)
        }
        // Make even for NV12 VideoToolbox alignment
        capW = capW & ~1
        capH = capH & ~1

        pacingLock.withLock {
            self.logicalWidth = logW
            self.logicalHeight = logH
            self.pixelWidth = capW
            self.pixelHeight = capH
            self.scaleFactor = Double(capW) / Double(logW)
        }

        let filter = SCContentFilter(display: display, excludingWindows: [])
        let scalesToFit = (capW != rawPxW || capH != rawPxH)
        let config = SCStreamConfiguration()
        config.width = capW
        config.height = capH
        config.minimumFrameInterval = CMTime(value: 1, timescale: Int32(max(15, min(120, fps))))
        config.pixelFormat = preferBGRA ? kCVPixelFormatType_32BGRA : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.colorSpaceName = CGColorSpace.sRGB
        if #available(macOS 14.0, *) {
            config.scalesToFit = scalesToFit
        }
        config.queueDepth = 5
        config.showsCursor = showCursor
        if #available(macOS 13.0, *) {
            config.capturesAudio = audioEnabled
            config.sampleRate = 48000
            config.channelCount = 2
            config.excludesCurrentProcessAudio = true
        }

        let newStream = SCStream(filter: filter, configuration: config, delegate: self)
        try newStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: videoQueue)
        if #available(macOS 13.0, *), audioEnabled {
            try newStream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)
        }
        audioQueue.sync {
            self.silentAudioStreak = 0
        }
        setActiveFilter(filter, showCursor: showCursor, scalesToFit: scalesToFit)
        resetPacingState(fps: fps)
        pacingLock.withLock {
            self.stream = newStream
        }

        do {
            try await newStream.startCapture()
        } catch {
            pacingLock.withLock {
                if self.stream === newStream {
                    self.stream = nil
                }
            }
            clearActiveFilter()
            throw error
        }
        if Task.isCancelled {
            pacingLock.withLock {
                if self.stream === newStream {
                    self.stream = nil
                }
            }
            clearActiveFilter()
            try? await newStream.stopCapture()
            throw CancellationError()
        }
        return (capW, capH, self.scaleFactor)
    }

    func captureOneShotBGRA(completion: @escaping (CVPixelBuffer?) -> Void) {
        pacingLock.lock()
        let filter = activeFilter
        let w = pixelWidth
        let h = pixelHeight
        let cur = activeShowsCursor
        let fit = activeScalesToFit
        pacingLock.unlock()

        guard let filter = filter, w > 0, h > 0 else {
            completion(nil)
            return
        }
        let cfg = SCStreamConfiguration()
        cfg.width = w
        cfg.height = h
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        cfg.colorSpaceName = CGColorSpace.sRGB
        cfg.showsCursor = cur
        if #available(macOS 14.0, *) {
            cfg.scalesToFit = fit
        }
        SCScreenshotManager.captureSampleBuffer(contentFilter: filter, configuration: cfg) { sb, _ in
            guard let sb = sb, let pb = CMSampleBufferGetImageBuffer(sb) else {
                completion(nil)
                return
            }
            completion(pb)
        }
    }

    func stop() async {
        clearActiveFilter()
        let s: SCStream? = pacingLock.withLock {
            let current = stream
            stream = nil
            return current
        }
        guard let active = s else { return }
        try? await active.stopCapture()
    }

    // MARK: - SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of outputType: SCStreamOutputType) {
        pacingLock.lock()
        let isCurrent = (self.stream === stream)
        let curLogW = self.logicalWidth
        let curLogH = self.logicalHeight
        pacingLock.unlock()
        guard isCurrent, CMSampleBufferIsValid(sampleBuffer) else { return }
        if outputType == .screen {
            guard let statusArray = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
                  let info = statusArray.first,
                  let statusRaw = info[.status] as? Int,
                  let status = SCFrameStatus(rawValue: statusRaw),
                  status == .complete else {
                return
            }
            guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

            let nowNs = DispatchTime.now().uptimeNanoseconds
            var extractedDirty: [CGRect] = []
            if let dirtyRaw = info[.dirtyRects] as? [Any], !dirtyRaw.isEmpty {
                extractedDirty.reserveCapacity(dirtyRaw.count)
                for item in dirtyRaw {
                    if let dict = item as? NSDictionary,
                       let r = CGRect(dictionaryRepresentation: dict as CFDictionary) {
                        extractedDirty.append(r)
                    } else if let val = item as? NSValue {
                        extractedDirty.append(val.rectValue)
                    }
                }
            }
            var dirtyArea: Double = 0.0
            for r in extractedDirty where r.width > 0 && r.height > 0 {
                dirtyArea += Double(r.width * r.height)
            }
            let logicalArea = Double(max(1, curLogW * curLogH))
            let significantMotion = (dirtyArea >= logicalArea * 0.01)

            pacingLock.lock()
            let forced = forceNextFrame
            if forced {
                forceNextFrame = false
                lastEncodedFrameAtNs = nowNs
                pacingLock.unlock()
            } else {
                let hasEmittedFirst = (lastEncodedFrameAtNs != 0)
                if hasEmittedFirst, let dirty = info[.dirtyRects] as? [Any], dirty.isEmpty {
                    pacingLock.unlock()
                    return
                }
                let audioRecent = (lastAudioActiveAtNs > 0 && nowNs >= lastAudioActiveAtNs && (nowNs - lastAudioActiveAtNs) < 2_000_000_000)
                let activityNs = (significantMotion || audioRecent) ? nowNs : lastInputAtNs
                let allow = Self.shouldEmitFrame(nowNs: nowNs, lastInputNs: activityNs, lastEmitNs: lastEncodedFrameAtNs, configuredFps: configuredFps)
                if allow {
                    lastEncodedFrameAtNs = nowNs
                }
                pacingLock.unlock()
                if !allow {
                    return
                }
            }

            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            onVideoFrame?(pb, pts, currentTimestampMs(), extractedDirty)
        } else if outputType == .audio {
            handleAudioBuffer(sampleBuffer)
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        pacingLock.lock()
        let isCurrent = (self.stream === stream)
        pacingLock.unlock()
        guard isCurrent else { return }
        onError?(error.localizedDescription)
    }

    private func handleAudioBuffer(_ sampleBuffer: CMSampleBuffer) {
        guard let fmtDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(fmtDesc) else { return }
        let asbd = asbdPtr.pointee
        let numSamples = CMSampleBufferGetNumSamples(sampleBuffer)
        guard numSamples > 0 else { return }

        let maxBuffers = max(1, Int(asbd.mChannelsPerFrame))
        let ablSize = MemoryLayout<AudioBufferList>.size + (maxBuffers - 1) * MemoryLayout<AudioBuffer>.size
        let ablRaw = UnsafeMutableRawPointer.allocate(byteCount: ablSize, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { ablRaw.deallocate() }
        let abl = ablRaw.assumingMemoryBound(to: AudioBufferList.self)
        var blockBuffer: CMBlockBuffer?

        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: abl,
            bufferListSize: ablSize,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard status == noErr else { return }

        let buffers = UnsafeMutableAudioBufferListPointer(abl)
        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let ch = Int(asbd.mChannelsPerFrame)

        // Convert to 48kHz Stereo Int16 interleaved PCM
        var pcm = Data(count: numSamples * 2 * MemoryLayout<Int16>.size)
        pcm.withUnsafeMutableBytes { outRaw in
            guard let out = outRaw.bindMemory(to: Int16.self).baseAddress else { return }
            if isFloat && isNonInterleaved && buffers.count >= 1 {
                let left = buffers[0].mData?.assumingMemoryBound(to: Float32.self)
                let right = buffers.count > 1 ? buffers[1].mData?.assumingMemoryBound(to: Float32.self) : left
                for i in 0..<numSamples {
                    let l = max(-1.0, min(1.0, left?[i] ?? 0))
                    let r = max(-1.0, min(1.0, right?[i] ?? l))
                    out[i * 2] = Int16(l * 32767.0)
                    out[i * 2 + 1] = Int16(r * 32767.0)
                }
            } else if isFloat && !isNonInterleaved && buffers.count >= 1, let src = buffers[0].mData?.assumingMemoryBound(to: Float32.self) {
                for i in 0..<numSamples {
                    let l = max(-1.0, min(1.0, src[i * ch]))
                    let r = max(-1.0, min(1.0, ch > 1 ? src[i * ch + 1] : l))
                    out[i * 2] = Int16(l * 32767.0)
                    out[i * 2 + 1] = Int16(r * 32767.0)
                }
            } else if !isFloat && asbd.mBitsPerChannel == 16 && !isNonInterleaved && buffers.count >= 1,
                      let src = buffers[0].mData?.assumingMemoryBound(to: Int16.self) {
                if ch == 2 {
                    memcpy(out, src, numSamples * 4)
                } else {
                    for i in 0..<numSamples {
                        out[i * 2] = src[i]
                        out[i * 2 + 1] = src[i]
                    }
                }
            }
        }
        if Self.isSilentPCM(pcm) {
            silentAudioStreak += 1
            if silentAudioStreak == 26 {
                onAudioSilence?()
            }
            if silentAudioStreak > 25 {
                return
            }
        } else {
            silentAudioStreak = 0
            let nowNs = DispatchTime.now().uptimeNanoseconds
            pacingLock.lock()
            lastAudioActiveAtNs = nowNs
            pacingLock.unlock()
        }
        onAudioPCM?(pcm, currentTimestampMs())
    }
}
