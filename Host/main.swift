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

    // 1d-2. Verify universal Mac VirtualDisplay aspect & HiDPI geometry matrix
    let g11 = HostServer.computeVirtualDisplayGeometry(clientW: 1366, clientH: 768, clientScale: 1.0, userMaxW: 0)
    assertHost(g11.width == 1366 && g11.height == 768 && !g11.hiDPI, "11\" MBA 1366x768 @ 1x")
    let g13 = HostServer.computeVirtualDisplayGeometry(clientW: 1440, clientH: 900, clientScale: 1.0, userMaxW: 0)
    assertHost(g13.width == 1440 && g13.height == 900 && !g13.hiDPI, "13\" MBA 1440x900 @ 1x")
    let g27 = HostServer.computeVirtualDisplayGeometry(clientW: 2560, clientH: 1440, clientScale: 1.0, userMaxW: 0)
    assertHost(g27.width == 2560 && g27.height == 1440 && !g27.hiDPI, "27\" iMac 2560x1440 @ 1x must stay LoDPI")
    let gPro = HostServer.computeVirtualDisplayGeometry(clientW: 2560, clientH: 1600, clientScale: 2.0, userMaxW: 0)
    assertHost(gPro.width == 2560 && gPro.height == 1600 && gPro.hiDPI, "13\" rMBP 2560x1600 @ 2x")
    let g5k = HostServer.computeVirtualDisplayGeometry(clientW: 5120, clientH: 2880, clientScale: 2.0, userMaxW: 0)
    assertHost(g5k.width == 3840 && g5k.height == 2160 && g5k.hiDPI, "27\" 5K iMac 5120x2880 -> 3840x2160 HiDPI")
    let gUw = HostServer.computeVirtualDisplayGeometry(clientW: 3440, clientH: 1440, clientScale: 1.0, userMaxW: 0)
    assertHost(gUw.width == 3440 && gUw.height == 1440 && !gUw.hiDPI, "Ultrawide 3440x1440 @ 1x")
    let gCool = HostServer.computeVirtualDisplayGeometry(clientW: 2560, clientH: 1600, clientScale: 2.0, userMaxW: 1920)
    assertHost(gCool.width == 1920 && gCool.height == 1200 && !gCool.hiDPI, "CoolMode 1920 cap on 2560x1600 @ 2x -> 1920x1200 LoDPI")
    let gProScaled = HostServer.computeVirtualDisplayGeometry(clientW: 2880, clientH: 1800, clientScale: 2.0, userMaxW: 0)
    assertHost(gProScaled.width == 2880 && gProScaled.height == 1800 && gProScaled.hiDPI, "13\" rMBP scaled 1440x900 @ 2x -> 2880x1800 HiDPI")
    let gUp2880 = HostServer.computeVirtualDisplayGeometry(clientW: 2560, clientH: 1600, clientScale: 2.0, userMaxW: 2880)
    assertHost(gUp2880.width == 2880 && gUp2880.height == 1800 && gUp2880.hiDPI, "Manual 2880p on 2560x1600 @ 2x -> 2880x1800 HiDPI")
    let gUp4k = HostServer.computeVirtualDisplayGeometry(clientW: 2560, clientH: 1600, clientScale: 2.0, userMaxW: 3840)
    assertHost(gUp4k.width == 3686 && gUp4k.height == 2304 && gUp4k.hiDPI, "Manual 4K on 2560x1600 @ 2x -> 3686x2304 HiDPI (within 2304 HW limit)")
    print("PASS: Host Universal VirtualDisplay geometry matrix (1366x768, 1440x900, 2560x1440@1x, 2880x1800, 3686x2304, 5K->4K, Ultrawide) verified")

    // 1e. Verify HEVC + H.264 encode in both sRGB and native ITU_R_709_2 (Metal) TransferFunction modes
    do {
        for codec in [VideoCodecMode.hevc, VideoCodecMode.h264] {
            for matchNativeTF in [false, true] {
                let bEnc = VideoEncoder()
                let bLock = NSLock()
                let bSem = DispatchSemaphore(value: 0)
                var bCfg: Data?
                var bIdrBytes = 0
                bEnc.onConfig = { cfg in
                    bLock.lock(); bCfg = cfg; bLock.unlock()
                }
                bEnc.onFrame = { data, isKey, _ in
                    bLock.lock()
                    if isKey && bIdrBytes == 0 { bIdrBytes = data.count }
                    let done = (bCfg != nil && bIdrBytes > 100)
                    bLock.unlock()
                    if done { bSem.signal() }
                }
                bEnc.configure(width: 1280, height: 800, fps: 60, bitrateMbps: 15, codec: codec, matchNativeTransferFunction: matchNativeTF)
                var bgraPb: CVPixelBuffer?
                let attrs: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [:]]
                let cst = CVPixelBufferCreate(kCFAllocatorDefault, 1280, 800, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &bgraPb)
                assertHost(cst == kCVReturnSuccess && bgraPb != nil, "create 1280x800 32BGRA CVPixelBuffer")
                if let px = bgraPb {
                    CVPixelBufferLockBaseAddress(px, [])
                    if let ptr = CVPixelBufferGetBaseAddress(px) {
                        memset(ptr, 0x55, CVPixelBufferGetBytesPerRow(px) * 800)
                    }
                    CVPixelBufferUnlockBaseAddress(px, [])
                    bEnc.encode(pixelBuffer: px, pts: CMTime(value: 0, timescale: 60), timestampMs: 0)
                }
                _ = bSem.wait(timeout: .now() + 3.0)
                bEnc.invalidate()
                bLock.lock()
                let cfg = bCfg
                let idrSz = bIdrBytes
                bLock.unlock()
                assertHost(cfg != nil && cfg!.count >= 10 && idrSz > 100, "32BGRA -> \(codec.rawValue) (native709=\(matchNativeTF)) encode must emit config + IDR")
                if codec == .hevc {
                    assertHost(cfg!.first == 0x02, "HEVC config must carry 0x02 tag byte")
                }
            }
        }
        print("PASS: Host VideoEncoder HEVC + H.264 (sRGB & ITU_R_709_2) hardware encode verified")
    }

    // 1f. Verify AudioEncoder AAC-ELD 64kbps compression
    do {
        let aEnc = AudioEncoder()
        assertHost(aEnc.magicCookie.count >= 20, "AudioEncoder AAC-ELD must provide magicCookie")
        var pcm = Data(count: 2048)
        pcm.withUnsafeMutableBytes { raw in
            if let ptr = raw.bindMemory(to: Int16.self).baseAddress {
                for i in 0..<512 {
                    let s = Int16(sin(Double(i) * 0.08) * 14000.0)
                    ptr[i * 2] = s
                    ptr[i * 2 + 1] = s
                }
            }
        }
        let encoded = aEnc.encodeSyncForTest(pcm: pcm)
        assertHost(encoded != nil && encoded!.count >= 20 && encoded!.count < 300, "AAC-ELD must compress 2048B PCM into ~40..250B packet")
        // Verify flushForSilence() preserves monotonic seq across silence gaps (prevents client dropping resumed audio)
        let seqSem = DispatchSemaphore(value: 0)
        var seqList: [UInt16] = []
        let seqLock = NSLock()
        aEnc.onEncodedFrame = { _, seq, _ in
            seqLock.lock()
            seqList.append(seq)
            let cnt = seqList.count
            seqLock.unlock()
            if cnt >= 2 { seqSem.signal() }
        }
        aEnc.encode(pcm: pcm, timestampMs: 10)
        aEnc.flushForSilence()
        aEnc.encode(pcm: pcm, timestampMs: 600)
        assertHost(seqSem.wait(timeout: .now() + 2.0) == .success, "AudioEncoder must emit frames before & after flushForSilence")
        seqLock.lock()
        let seq1 = seqList[0]
        let seq2 = seqList[1]
        seqLock.unlock()
        assertHost(Int16(bitPattern: seq2 &- seq1) > 0, "AudioEncoder flushForSilence must keep seq strictly monotonic (\(seq1) -> \(seq2))")
        print("PASS: Host AudioEncoder AAC-ELD & silence seq continuity verified (cookie=\(aEnc.magicCookie.count)B, 2048B -> \(encoded!.count)B, seq \(seq1)->\(seq2))")
    }

    // 1g. Verify DirtyTileEncoder micro-tile fast path (<=3% area), >=6x text compression gate, and idle refinement pass
    do {
        let dEnc = DirtyTileEncoder()
        dEnc.idleDelayMs = 150
        dEnc.minCooldownSec = 0.0
        var tilePb: CVPixelBuffer?
        let attrs: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [:]]
        let st = CVPixelBufferCreate(kCFAllocatorDefault, 1280, 800, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &tilePb)
        assertHost(st == kCVReturnSuccess && tilePb != nil, "create dirty-tile test CVPixelBuffer")
        if let px = tilePb {
            CVPixelBufferLockBaseAddress(px, [])
            if let base = CVPixelBufferGetBaseAddress(px) {
                memset(base, 0x33, CVPixelBufferGetBytesPerRow(px) * 800)
            }
            CVPixelBufferUnlockBaseAddress(px, [])

            let small = dEnc.tryEncodeMicroTile(pixelBuffer: px, dirtyRects: [CGRect(x: 20, y: 40, width: 64, height: 64)], screenW: 1280, screenH: 800)
            assertHost(small != nil && small!.count > Int(LD_DIRTY_TILE_HEADER_SIZE) && small!.count < 2048, "64x64 micro-tile must LZ4 compress cleanly")

            let large = dEnc.tryEncodeMicroTile(pixelBuffer: px, dirtyRects: [CGRect(x: 0, y: 0, width: 640, height: 400)], screenW: 1280, screenH: 800)
            assertHost(large == nil, ">3% dirty area must bypass micro-tile to VideoEncoder")

            let refSem = DispatchSemaphore(value: 0)
            var gotRef = false
            dEnc.onRefinementTileReady = { pkt in
                if pkt.count > Int(LD_DIRTY_TILE_HEADER_SIZE) {
                    var th = LDDirtyTileHeader()
                    let ok = pkt.withUnsafeBytes { raw -> Bool in
                        guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return false }
                        return ld_read_dirty_tile_header(ptr, pkt.count, &th)
                    }
                    if ok && (th.flags & 1) != 0 {
                        gotRef = true
                        refSem.signal()
                    }
                }
            }
            dEnc.recordVideoFrame(pixelBuffer: px, dirtyRects: [CGRect(x: 100, y: 100, width: 200, height: 120)])
            assertHost(refSem.wait(timeout: .now() + 2.0) == .success && gotRef, "idle 4:4:4 refinement tile must emit")

            // Verify uncompressible noisy/photographic pixels are rejected by >=6x text gate
            CVPixelBufferLockBaseAddress(px, [])
            if let base = CVPixelBufferGetBaseAddress(px) {
                let stride = CVPixelBufferGetBytesPerRow(px)
                let ptr = base.assumingMemoryBound(to: UInt8.self)
                for row in 0..<80 {
                    for col in 0..<80 {
                        let off = row * stride + col * 4
                        ptr[off + 0] = UInt8((row * 73 &+ col * 139) & 0xFF)
                        ptr[off + 1] = UInt8((row * 197 &+ col * 41) & 0xFF)
                        ptr[off + 2] = UInt8((row * 53 &+ col * 211) & 0xFF)
                        ptr[off + 3] = 0xFF
                    }
                }
            }
            CVPixelBufferUnlockBaseAddress(px, [])
            let noisy = dEnc.tryEncodeMicroTile(pixelBuffer: px, dirtyRects: [CGRect(x: 0, y: 0, width: 80, height: 80)], screenW: 1280, screenH: 800)
            assertHost(noisy == nil, "incompressible photo noise must be rejected by text-only LZ4 gate")
        }
        print("PASS: Host DirtyTileEncoder micro-tile, >=6x text gate & on-demand 4:4:4 refinement verified")
    }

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
    // Verify non-finite scroll/pointer floats do not trap InputInjector
    injector.handleMouse(LDMousePayload(subtype: UInt8(LDMouseScroll.rawValue), clickCount: 0, buttonNumber: 0, scrollFlags: (2 | (1 << 16)), normX: .nan, normY: .infinity, deltaX: .nan, deltaY: -.infinity))
    injector.handleMouse(LDMousePayload(subtype: UInt8(LDMouseMove.rawValue), clickCount: 0, buttonNumber: 0, scrollFlags: 0, normX: .infinity, normY: -.nan, deltaX: 0, deltaY: 0))
    let combined = CGEventSource.flagsState(.combinedSessionState)
    assertHost(!combined.contains(.maskCommand) && !combined.contains(.maskShift), "combinedSessionState must have no stuck Cmd/Shift after resetState")
    print("PASS: Host InputInjector modifier state, NaN/Inf guard & trackpad scroll non-stick verified")

    // 2b. FileReceiver path traversal & overflow defense
    do {
        let fr = FileReceiver()
        let badIdJson = try! JSONSerialization.data(withJSONObject: ["id": "../../pwn", "name": "a.txt", "size": 4])
        let badIdRes = fr.handleBegin(badIdJson)
        assertHost(!badIdRes.ok, "FileReceiver must reject path-traversal transfer id")

        let dotNameJson = try! JSONSerialization.data(withJSONObject: ["id": "overflow_test_1", "name": "..", "size": 4])
        let dotRes = fr.handleBegin(dotNameJson)
        assertHost(dotRes.ok, "FileReceiver must sanitize '..' filename safely")
        var overChunk = Data()
        let tidBytes = Data("overflow_test_1".utf8)
        overChunk.append(UInt8(tidBytes.count))
        overChunk.append(tidBytes)
        overChunk.append(Data(repeating: 0x41, count: 8)) // exceeds expectedSize=4
        fr.handleChunk(overChunk)

        let endSem = DispatchSemaphore(value: 0)
        var endOK = true
        let endJson = try! JSONSerialization.data(withJSONObject: ["id": "overflow_test_1"])
        fr.handleEnd(endJson) { ack in
            endOK = (ack["ok"] as? Bool) ?? true
            endSem.signal()
        }
        assertHost(endSem.wait(timeout: .now() + 2.0) == .success && !endOK, "FileReceiver must abort transfer when chunks exceed expectedSize")
        fr.cancelAll()
        print("PASS: Host FileReceiver path-traversal & size-overflow defenses verified")
    }

    // 3. Real LanShareServer HTTP endpoints (/ , /update.sh , /LanDeskClient.zip)
    let share = LanShareServer()
    guard let started = try? share.startOnPort(0), started.port > 0 else {
        assertHost(false, "LanShareServer startOnPort(0)")
        return 1
    }
    let httpSem = DispatchSemaphore(value: 0)
    var indexOK = false
    var pinHiddenOK = false
    var updateScriptOK = false
    var hostInjectionBlockedOK = false
    var zipOK = false

    Task {
        let base = "http://127.0.0.1:\(started.port)"
        if let u1 = URL(string: "\(base)/"),
           let (d1, r1) = try? await URLSession.shared.data(from: u1),
           (r1 as? HTTPURLResponse)?.statusCode == 200,
           let html = String(data: d1, encoding: .utf8), html.contains("LanDesk Client") {
            indexOK = true
            pinHiddenOK = !html.contains(HostConfig.shared.pin)
        }
        if let u2 = URL(string: "\(base)/update.sh"),
           let (d2, r2) = try? await URLSession.shared.data(from: u2),
           (r2 as? HTTPURLResponse)?.statusCode == 200,
           let sh = String(data: d2, encoding: .utf8),
           sh.contains("xattr -cr /Applications/LanDeskClient.app"),
           sh.contains("EXPECTED_SHA=") {
            updateScriptOK = true
        }
        // Raw TCP test with crafted Host header to verify shell-injection sanitization
        do {
            let sock = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            if sock >= 0 {
                defer { Darwin.close(sock) }
                var addr = sockaddr_in()
                addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                addr.sin_family = sa_family_t(AF_INET)
                addr.sin_port = started.port.bigEndian
                inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr)
                let connected = withUnsafePointer(to: &addr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        Darwin.connect(sock, sa, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
                    }
                }
                if connected {
                    let rawReq = "GET /update.sh HTTP/1.1\r\nHost: evil.com\";id;#\r\nConnection: close\r\n\r\n"
                    _ = rawReq.withCString { Darwin.send(sock, $0, strlen($0), 0) }
                    var respData = Data()
                    var buf = [UInt8](repeating: 0, count: 4096)
                    while true {
                        let n = Darwin.recv(sock, &buf, buf.count, 0)
                        if n <= 0 { break }
                        respData.append(buf, count: n)
                    }
                    if let respStr = String(data: respData, encoding: .utf8),
                       respStr.contains("200 OK"),
                       !respStr.contains("evil.com"),
                       !respStr.contains(";id;") {
                        hostInjectionBlockedOK = true
                    }
                }
            }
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
    assertHost(pinHiddenOK, "LanShareServer GET / must not leak pairing PIN")
    assertHost(updateScriptOK, "LanShareServer GET /update.sh returns SHA-256 verified auto-update script")
    assertHost(hostInjectionBlockedOK, "LanShareServer must sanitize malicious Host header in /update.sh")
    assertHost(zipOK, "LanShareServer GET /LanDeskClient.zip returns valid PK zip")
    print("PASS: Host LanShareServer HTTP endpoints & security hardening (no PIN leak, Host sanitization, SHA-256) verified")

    return 0
}

private func runRealMachineBenchmark() async -> Int32 {
    let cap = ScreenCaptureManager()
    let enc = VideoEncoder()
    let tileEnc = DirtyTileEncoder()
    tileEnc.idleDelayMs = 650
    tileEnc.minCooldownSec = 2.0

    let cases: [(codec: VideoCodecMode, match709: Bool, label: String)] = [
        (.h264, false, "H264+sRGB"),
        (.h264, true, "H264+709 "),
        (.hevc, true, "HEVC+709 ")
    ]
    for item in cases {
        do {
            let dims = try await cap.start(displayID: CGMainDisplayID(), fps: 60, maxWidth: 2560, audioEnabled: false, showCursor: false, preferBGRA: false)
            let statsLock = NSLock()
            var capFrames = 0
            var encFrames = 0
            var keyFrames = 0
            var totalBytes = 0

            enc.configure(width: dims.width, height: dims.height, fps: 60, bitrateMbps: 25, codec: item.codec, matchNativeTransferFunction: item.match709)
            enc.onFrame = { data, isKey, _ in
                statsLock.lock()
                encFrames += 1
                if isKey { keyFrames += 1 }
                totalBytes += data.count
                statsLock.unlock()
            }
            cap.onVideoFrame = { pb, pts, tsMs, _ in
                statsLock.lock()
                capFrames += 1
                statsLock.unlock()
                cap.noteUserInput()
                enc.encode(pixelBuffer: pb, pts: pts, timestampMs: tsMs)
            }

            var r0 = rusage()
            getrusage(RUSAGE_SELF, &r0)
            let t0 = DispatchTime.now().uptimeNanoseconds
            try await Task.sleep(nanoseconds: 2_500_000_000)
            await cap.stop()
            enc.invalidate()
            let t1 = DispatchTime.now().uptimeNanoseconds
            var r1 = rusage()
            getrusage(RUSAGE_SELF, &r1)

            let wallSec = Double(t1 &- t0) / 1_000_000_000.0
            let uSec = Double(r1.ru_utime.tv_sec - r0.ru_utime.tv_sec) + Double(r1.ru_utime.tv_usec - r0.ru_utime.tv_usec) / 1e6
            let sSec = Double(r1.ru_stime.tv_sec - r0.ru_stime.tv_sec) + Double(r1.ru_stime.tv_usec - r0.ru_stime.tv_usec) / 1e6
            let cpuPct = ((uSec + sSec) / max(0.01, wallSec)) * 100.0
            let mbps = (Double(totalBytes) * 8.0) / (wallSec * 1_000_000.0)
            print(String(format: "BENCHMARK [%@] %dx%d 420v: cap=%d enc=%d idr=%d avgMbps=%.2f cpu=%.1f%%",
                         item.label, dims.width, dims.height, capFrames, encFrames, keyFrames, mbps, cpuPct))
        } catch {
            fputs("BENCHMARK ERROR (\(item.label)): \(error.localizedDescription)\n", stderr)
            return 1
        }
    }

    // Verify SCScreenshotManager one-shot 32BGRA 4:4:4 grab speed
    do {
        _ = try await cap.start(displayID: CGMainDisplayID(), fps: 60, maxWidth: 2560, audioEnabled: false, showCursor: false, preferBGRA: false)
        let tStart = DispatchTime.now().uptimeNanoseconds
        let pb: CVPixelBuffer? = await withCheckedContinuation { cont in
            cap.captureOneShotBGRA { buf in
                cont.resume(returning: buf)
            }
        }
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- tStart) / 1_000_000.0
        await cap.stop()
        if let px = pb {
            print(String(format: "BENCHMARK [SCScreenshotManager 32BGRA]: %dx%d fetched in %.2f ms",
                         CVPixelBufferGetWidth(px), CVPixelBufferGetHeight(px), elapsedMs))
        } else {
            fputs("BENCHMARK WARN: SCScreenshotManager returned nil (missing screen permission?)\n", stderr)
        }
    } catch {
        fputs("BENCHMARK ERROR (oneShot): \(error.localizedDescription)\n", stderr)
    }
    return 0
}

let args = CommandLine.arguments
if args.contains("--benchmark-real") {
    Task {
        let code = await runRealMachineBenchmark()
        exit(code)
    }
    RunLoop.main.run()
} else if args.contains("--selftest-components") {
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
