import AppKit
import CoreVideo
import CoreMedia

private func runHostComponentSelfTests(h264OutPath: String) -> Int32 {
    func assertHost(_ cond: Bool, _ msg: String) {
        if !cond {
            fputs("FAIL (HostComponentSelfTest): \(msg)\n", stderr)
            exit(1)
        }
    }

    // 1. Real VideoToolbox H.264 Hardware Encode Test (1280x800 NV12 -> SPS/PPS + IDR + Delta)
    let encoder = VideoEncoder()
    var capturedConfig: Data?
    var capturedFrames: [(data: Data, isKey: Bool)] = []
    let frameLock = NSLock()
    let encodeSem = DispatchSemaphore(value: 0)

    encoder.onConfig = { cfg in
        frameLock.lock()
        capturedConfig = cfg
        frameLock.unlock()
    }
    encoder.onFrame = { data, isKey, _ in
        frameLock.lock()
        capturedFrames.append((data, isKey))
        let count = capturedFrames.count
        frameLock.unlock()
        if count >= 2 {
            encodeSem.signal()
        }
    }
    encoder.configure(width: 1280, height: 800, fps: 60, bitrateMbps: 15)

    for idx in 0..<10 {
        var pb: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]
        let st = CVPixelBufferCreate(
            kCFAllocatorDefault,
            1280,
            800,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            attrs as CFDictionary,
            &pb
        )
        assertHost(st == kCVReturnSuccess && pb != nil, "create 1280x800 NV12 CVPixelBuffer")
        if let pixelBuf = pb {
            CVPixelBufferLockBaseAddress(pixelBuf, [])
            if let yPlane = CVPixelBufferGetBaseAddressOfPlane(pixelBuf, 0) {
                let yStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuf, 0)
                memset(yPlane, Int32((40 + idx * 25) & 0xFF), yStride * 800)
            }
            if let uvPlane = CVPixelBufferGetBaseAddressOfPlane(pixelBuf, 1) {
                let uvStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuf, 1)
                memset(uvPlane, 128, uvStride * 400)
            }
            CVPixelBufferUnlockBaseAddress(pixelBuf, [])
            let pts = CMTime(value: CMTimeValue(idx), timescale: 60)
            encoder.encode(pixelBuffer: pixelBuf, pts: pts, timestampMs: UInt32(idx * 16))
        }
    }

    _ = encodeSem.wait(timeout: .now() + 5.0)
    encoder.invalidate()

    frameLock.lock()
    let cfgData = capturedConfig
    let frames = capturedFrames
    frameLock.unlock()

    assertHost(cfgData != nil && cfgData!.count >= 10, "VideoEncoder must emit H.264 SPS/PPS config")
    assertHost(frames.count >= 2 && frames[0].isKey && frames[0].data.count > 100, "VideoEncoder must emit IDR keyframe")
    let avgFrameKB = frames.reduce(0) { $0 + $1.data.count } / max(1, frames.count) / 1024
    assertHost(avgFrameKB < 250, "VideoEncoder bitrate must remain bounded (< 250 KB/frame)")

    // Write [4B cfgLen][cfgData][4B idrLen][idrData] so Client LDVideoView decodes real Host output
    if !h264OutPath.isEmpty, let cfg = cfgData {
        var blob = Data()
        var cfgLenBE = UInt32(cfg.count).bigEndian
        var idrLenBE = UInt32(frames[0].data.count).bigEndian
        blob.append(Data(bytes: &cfgLenBE, count: 4))
        blob.append(cfg)
        blob.append(Data(bytes: &idrLenBE, count: 4))
        blob.append(frames[0].data)
        try? blob.write(to: URL(fileURLWithPath: h264OutPath))
    }
    print("PASS: Host VideoEncoder real H.264 hardware encode (cfg=\(cfgData!.count)B, idr=\(frames[0].data.count)B, avg=\(avgFrameKB)KB)")

    // 1a. Verify 16:10 virtual display and HiDPI encode matrix never hits ProfileLevel -12902
    let vdMatrix: [(w: Int, h: Int, fps: Int, mbps: Int)] = [
        (1920, 1200, 30, 10),
        (2560, 1600, 30, 15),
        (2560, 1440, 30, 15),
        (2560, 1600, 60, 25),
    ]
    for mode in vdMatrix {
        let mEnc = VideoEncoder()
        let mLock = NSLock()
        let mSem = DispatchSemaphore(value: 0)
        var mCfg: Data?
        var mIdrBytes = 0
        mEnc.onConfig = { cfg in
            mLock.lock()
            mCfg = cfg
            mLock.unlock()
        }
        mEnc.onFrame = { data, isKey, _ in
            mLock.lock()
            if isKey && mIdrBytes == 0 {
                mIdrBytes = data.count
            }
            let ready = (mCfg != nil && mIdrBytes > 100)
            mLock.unlock()
            if ready {
                mSem.signal()
            }
        }
        mEnc.configure(width: mode.w, height: mode.h, fps: mode.fps, bitrateMbps: mode.mbps)
        var mPb: CVPixelBuffer?
        let mAttrs: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [:]]
        let mSt = CVPixelBufferCreate(
            kCFAllocatorDefault,
            mode.w,
            mode.h,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            mAttrs as CFDictionary,
            &mPb
        )
        assertHost(mSt == kCVReturnSuccess && mPb != nil, "create \(mode.w)x\(mode.h) NV12 CVPixelBuffer")
        if let px = mPb {
            let pts = CMTime(value: 0, timescale: Int32(mode.fps))
            mEnc.encode(pixelBuffer: px, pts: pts, timestampMs: 0)
        }
        _ = mSem.wait(timeout: .now() + 3.0)
        mEnc.invalidate()
        mLock.lock()
        let okCfg = (mCfg?.count ?? 0) >= 10
        let okIdr = mIdrBytes > 100
        mLock.unlock()
        assertHost(okCfg && okIdr, "VideoEncoder 16:10/HiDPI encode \(mode.w)x\(mode.h)@\(mode.fps) failed")
    }
    print("PASS: Host VideoEncoder 16:10 virtual display matrix (1920x1200@30, 2560x1600@30/60, 2560x1440@30) verified")

    // 1b. Audio Silence Gate Verification
    let silentPcm = Data(count: 3840)
    assertHost(ScreenCaptureManager.isSilentPCM(silentPcm), "zero PCM buffer must be detected as silence")
    var noisyPcm = Data(count: 3840)
    noisyPcm.withUnsafeMutableBytes { raw in
        if let ptr = raw.bindMemory(to: Int16.self).baseAddress {
            ptr[10] = 600
        }
    }
    assertHost(!ScreenCaptureManager.isSilentPCM(noisyPcm), "audible PCM buffer must pass silence gate")
    print("PASS: Host ScreenCaptureManager audio silence gate verified")

    // 1c. Adaptive Idle Frame-Rate Pacing (VFR) Verification
    let baseNs: UInt64 = 100_000_000_000
    assertHost(ScreenCaptureManager.shouldEmitFrame(nowNs: baseNs, lastInputNs: baseNs, lastEmitNs: 0, configuredFps: 60), "first frame must emit")
    assertHost(ScreenCaptureManager.shouldEmitFrame(nowNs: baseNs + 200_000_000, lastInputNs: baseNs, lastEmitNs: baseNs + 184_000_000, configuredFps: 60), "active input (0.2s idle) must allow full 60fps")
    assertHost(!ScreenCaptureManager.shouldEmitFrame(nowNs: baseNs + 3_000_000_000, lastInputNs: baseNs, lastEmitNs: baseNs + 2_980_000_000, configuredFps: 60), "short idle (3.0s) must throttle 20ms interval")
    assertHost(ScreenCaptureManager.shouldEmitFrame(nowNs: baseNs + 3_000_000_000, lastInputNs: baseNs, lastEmitNs: baseNs + 2_930_000_000, configuredFps: 60), "short idle (3.0s) must allow 70ms interval (~15fps)")
    assertHost(!ScreenCaptureManager.shouldEmitFrame(nowNs: baseNs + 10_000_000_000, lastInputNs: baseNs, lastEmitNs: baseNs + 9_930_000_000, configuredFps: 60), "medium idle (10.0s) must throttle 70ms interval")
    assertHost(ScreenCaptureManager.shouldEmitFrame(nowNs: baseNs + 10_000_000_000, lastInputNs: baseNs, lastEmitNs: baseNs + 9_870_000_000, configuredFps: 60), "medium idle (10.0s) must allow 130ms interval (~8fps)")
    assertHost(!ScreenCaptureManager.shouldEmitFrame(nowNs: baseNs + 20_000_000_000, lastInputNs: baseNs, lastEmitNs: baseNs + 19_870_000_000, configuredFps: 60), "long idle (20.0s) must throttle 130ms interval")
    assertHost(ScreenCaptureManager.shouldEmitFrame(nowNs: baseNs + 20_000_000_000, lastInputNs: baseNs, lastEmitNs: baseNs + 19_740_000_000, configuredFps: 60), "long idle (20.0s) must allow 260ms interval (~4fps)")
    // 1d. Verify forceKeyframe(reencodeLastFrame: true) emits fresh SPS/PPS + IDR on static screen
    //     and subsequent encode with earlier/duplicate PTS is clamped monotonically without error.
    let reEnc = VideoEncoder()
    let reLock = NSLock()
    var reCfg: Data?
    var reKeyCount = 0
    var reTotalCount = 0
    let firstSem = DispatchSemaphore(value: 0)
    let secondSem = DispatchSemaphore(value: 0)
    let thirdSem = DispatchSemaphore(value: 0)
    reEnc.onConfig = { cfg in
        reLock.lock()
        reCfg = cfg
        reLock.unlock()
    }
    reEnc.onFrame = { data, isKey, _ in
        guard !data.isEmpty else { return }
        reLock.lock()
        reTotalCount += 1
        let total = reTotalCount
        if isKey && data.count > 100 {
            reKeyCount += 1
        }
        let keys = reKeyCount
        reLock.unlock()
        if isKey && data.count > 100 && keys == 1 {
            firstSem.signal()
        } else if isKey && data.count > 100 && keys >= 2 {
            secondSem.signal()
        }
        if total >= 3 {
            thirdSem.signal()
        }
    }
    reEnc.configure(width: 1280, height: 800, fps: 30, bitrateMbps: 10)
    var staticPb: CVPixelBuffer?
    let staticAttrs: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [:]]
    let staticSt = CVPixelBufferCreate(
        kCFAllocatorDefault,
        1280,
        800,
        kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        staticAttrs as CFDictionary,
        &staticPb
    )
    assertHost(staticSt == kCVReturnSuccess && staticPb != nil, "create static re-encode CVPixelBuffer")
    if let px = staticPb {
        reEnc.encode(pixelBuffer: px, pts: CMTime(value: 1, timescale: 30), timestampMs: 33)
    }
    assertHost(firstSem.wait(timeout: .now() + 3.0) == .success, "initial static IDR frame emitted")
    reLock.lock()
    reCfg = nil
    reLock.unlock()
    reEnc.forceKeyframe(reencodeLastFrame: true)
    assertHost(secondSem.wait(timeout: .now() + 3.0) == .success, "forceKeyframe(reencodeLastFrame: true) must emit fresh IDR without new encode call")
    if let px = staticPb {
        // Submit an earlier/duplicate PTS immediately after forced static IDR to verify monotonic PTS clamping
        reEnc.encode(pixelBuffer: px, pts: CMTime(value: 1, timescale: 30), timestampMs: 33)
    }
    assertHost(thirdSem.wait(timeout: .now() + 3.0) == .success, "subsequent frame with duplicate PTS after forced IDR must encode cleanly")
    reLock.lock()
    let gotReCfg = (reCfg?.count ?? 0) >= 10
    reLock.unlock()
    reEnc.invalidate()
    assertHost(gotReCfg, "forceKeyframe(reencodeLastFrame: true) must re-emit SPS/PPS config")

    let scmProbe = ScreenCaptureManager()
    scmProbe.requestImmediateFrame()
    let lockState = HostServer.currentSessionLockState()
    print("PASS: Host ScreenCaptureManager adaptive VFR, static IDR re-encode & session state (\(lockState)) verified")

    // 2. Real InputInjector Modifier Non-Stick Verification (dryRun avoids posting Cmd+= into active apps)
    let injector = InputInjector()
    injector.dryRun = true
    let cmdMask = UInt64(NSEvent.ModifierFlags.command.rawValue)
    injector.handleKey(LDKeyPayload(subtype: UInt8(LDKeyDown.rawValue), isRepeat: 0, keyCode: 24, modifiers: cmdMask))
    injector.handleKey(LDKeyPayload(subtype: UInt8(LDKeyUp.rawValue), isRepeat: 0, keyCode: 24, modifiers: cmdMask))
    assertHost(!injector.currentModifiers.contains(.maskCommand), "synthetic Cmd key combo must not stick currentModifiers")

    injector.handleKey(LDKeyPayload(subtype: UInt8(LDKeyFlagsChanged.rawValue), isRepeat: 0, keyCode: 55, modifiers: cmdMask))
    assertHost(injector.currentModifiers.contains(.maskCommand), "LDKeyFlagsChanged must set command modifier")
    injector.handleKey(LDKeyPayload(subtype: UInt8(LDKeyFlagsChanged.rawValue), isRepeat: 0, keyCode: 0, modifiers: 0))
    assertHost(injector.currentModifiers.isEmpty, "LDKeyFlagsChanged(keyCode=0, modifiers=0) must clear all modifiers")
    injector.handleKey(LDKeyPayload(subtype: UInt8(LDKeyFlagsChanged.rawValue), isRepeat: 0, keyCode: 55, modifiers: cmdMask))
    assertHost(injector.currentModifiers.contains(.maskCommand), "LDKeyFlagsChanged must set command modifier again")
    injector.resetState()
    assertHost(injector.currentModifiers.isEmpty, "resetState must clear all modifiers")
    // Verify trackpad scroll injection (zero-delta phase-only MayBegin/Ended + pixel scroll) leaves modifiers clean
    injector.handleMouse(LDMousePayload(subtype: UInt8(LDMouseScroll.rawValue), clickCount: 0, buttonNumber: 0, scrollFlags: (128 | (1 << 16)), normX: 0.5, normY: 0.5, deltaX: 0, deltaY: 0))
    injector.handleMouse(LDMousePayload(subtype: UInt8(LDMouseScroll.rawValue), clickCount: 0, buttonNumber: 0, scrollFlags: (2 | (1 << 16)), normX: 0.5, normY: 0.5, deltaX: 0, deltaY: -18.5))
    injector.handleMouse(LDMousePayload(subtype: UInt8(LDMouseScroll.rawValue), clickCount: 0, buttonNumber: 0, scrollFlags: (4 | (1 << 16)), normX: 0.5, normY: 0.5, deltaX: 0, deltaY: 0))
    assertHost(injector.currentModifiers.isEmpty, "trackpad scroll sequence must not stick modifiers")
    let combined = CGEventSource.flagsState(.combinedSessionState)
    assertHost(!combined.contains(.maskCommand) && !combined.contains(.maskShift), "combinedSessionState must have no stuck Cmd/Shift after resetState")
    print("PASS: Host InputInjector modifier state & trackpad scroll non-stick verified")

    // 3. Real LanShareServer HTTP endpoints (/ , /update.sh , /LanDeskClient.zip)
    let share = LanShareServer()
    guard let started = try? share.startOnPort(0), started.port > 0 else {
        assertHost(false, "LanShareServer startOnPort(0)")
        return 1
    }
    let httpSem = DispatchSemaphore(value: 0)
    var indexOK = false
    var updateScriptOK = false
    var zipOK = false

    Task {
        let base = "http://127.0.0.1:\(started.port)"
        if let u1 = URL(string: "\(base)/"),
           let (d1, r1) = try? await URLSession.shared.data(from: u1),
           (r1 as? HTTPURLResponse)?.statusCode == 200,
           let html = String(data: d1, encoding: .utf8), html.contains("LanDesk Client") {
            indexOK = true
        }
        if let u2 = URL(string: "\(base)/update.sh"),
           let (d2, r2) = try? await URLSession.shared.data(from: u2),
           (r2 as? HTTPURLResponse)?.statusCode == 200,
           let sh = String(data: d2, encoding: .utf8), sh.contains("xattr -cr /Applications/LanDeskClient.app") {
            updateScriptOK = true
        }
        if let u3 = URL(string: "\(base)/LanDeskClient.zip"),
           let (d3, r3) = try? await URLSession.shared.data(from: u3),
           (r3 as? HTTPURLResponse)?.statusCode == 200,
           d3.count > 100_000, d3.prefix(2) == Data([0x50, 0x4B]) {
            zipOK = true
        }
        httpSem.signal()
    }
    _ = httpSem.wait(timeout: .now() + 8.0)
    share.stop()
    assertHost(indexOK, "LanShareServer GET / returns 200 HTML")
    assertHost(updateScriptOK, "LanShareServer GET /update.sh returns auto-update script")
    assertHost(zipOK, "LanShareServer GET /LanDeskClient.zip returns valid PK zip")
    print("PASS: Host LanShareServer HTTP endpoints (/, /update.sh, /LanDeskClient.zip) verified")

    return 0
}

let args = CommandLine.arguments
if args.contains("--selftest-components") {
    var outPath = ""
    if let idx = args.firstIndex(of: "--h264-out"), idx + 1 < args.count {
        outPath = args[idx + 1]
    }
    exit(runHostComponentSelfTests(h264OutPath: outPath))
} else if args.contains("--selftest") {
    var testPort: UInt16 = 0
    var testPin = "123456"
    if let idx = args.firstIndex(of: "--port"), idx + 1 < args.count, let p = UInt16(args[idx + 1]) {
        testPort = p
    }
    if let idx = args.firstIndex(of: "--pin"), idx + 1 < args.count {
        testPin = args[idx + 1]
    }
    let testServer = HostServer(selfTestMode: true, overridePort: testPort, overridePin: testPin)
    signal(SIGTERM, SIG_IGN)
    signal(SIGINT, SIG_IGN)
    let termSrc = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
    termSrc.setEventHandler { testServer.stop(); exit(0) }
    termSrc.resume()
    let intSrc = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
    intSrc.setEventHandler { testServer.stop(); exit(0) }
    intSrc.resume()
    do {
        try testServer.start()
        RunLoop.main.run()
    } catch {
        fputs("SelfTest start failed: \(error.localizedDescription)\n", stderr)
        exit(1)
    }
} else {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}
