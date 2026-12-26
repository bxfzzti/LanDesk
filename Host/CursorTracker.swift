import Foundation
import AppKit
import CoreGraphics
import Compression
import Darwin

final class CursorTracker {
    private typealias SeedFn = @convention(c) () -> Int32

    private let pollQueue = DispatchQueue(label: "com.landesk.cursortracker", qos: .userInitiated)
    private var timer: DispatchSourceTimer?
    private var running = false
    private var lastSeed: Int32 = -1
    private var lastSentCursorId: UInt32 = 0
    // Bounded 64-entry LRU matching Client LDVideoView.cursorCache so host and client never desync
    private static let maxClientCacheEntries = 64
    private var sentCursorIds: Set<UInt32> = []
    private var sentCursorOrder: [UInt32] = []

    private let seedFn: SeedFn?

    var onCursorShape: ((Data) -> Void)?
    var onCursorId: ((UInt32, Bool) -> Void)?

    init() {
        if let handle = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_LAZY),
           let sym = dlsym(handle, "CGSCurrentCursorSeed") {
            self.seedFn = unsafeBitCast(sym, to: SeedFn.self)
        } else {
            self.seedFn = nil
        }
    }

    deinit {
        timer?.cancel()
        timer = nil
    }

    func start() {
        pollQueue.async { [weak self] in
            guard let self = self, !self.running else { return }
            self.running = true
            self.lastSeed = -1
            self.lastSentCursorId = 0
            self.sentCursorIds.removeAll()
            self.sentCursorOrder.removeAll()

            let t = DispatchSource.makeTimerSource(queue: self.pollQueue)
            t.schedule(deadline: .now(), repeating: .milliseconds(33), leeway: .milliseconds(5))
            t.setEventHandler { [weak self] in
                self?.checkSeedOnPollQueue(force: false)
            }
            self.timer = t
            t.resume()
        }
    }

    func stop() {
        pollQueue.async { [weak self] in
            guard let self = self else { return }
            self.running = false
            self.timer?.cancel()
            self.timer = nil
            self.lastSeed = -1
            self.lastSentCursorId = 0
            self.sentCursorIds.removeAll()
            self.sentCursorOrder.removeAll()
        }
    }

    func resetClientCache() {
        pollQueue.async { [weak self] in
            self?.sentCursorIds.removeAll()
            self?.sentCursorOrder.removeAll()
            self?.lastSentCursorId = 0
            self?.lastSeed = -1
            self?.checkSeedOnPollQueue(force: true)
        }
    }

    func checkNow() {
        pollQueue.async { [weak self] in
            self?.checkSeedOnPollQueue(force: false)
        }
    }

    private func checkSeedOnPollQueue(force: Bool) {
        guard running else { return }
        let seed = seedFn?() ?? 0
        guard force || seed != lastSeed || seed == 0 else { return }
        lastSeed = seed

        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            guard let cur = NSCursor.currentSystem ?? Optional(NSCursor.arrow) else { return }
            let captured = Self.captureCursor(cur)
            self.pollQueue.async { [weak self] in
                guard let self = self, self.running, let cap = captured else { return }
                if !force && cap.cursorId == self.lastSentCursorId && self.sentCursorIds.contains(cap.cursorId) {
                    return
                }
                self.lastSentCursorId = cap.cursorId
                if self.sentCursorIds.contains(cap.cursorId) {
                    if let idx = self.sentCursorOrder.firstIndex(of: cap.cursorId) {
                        self.sentCursorOrder.remove(at: idx)
                    }
                    self.sentCursorOrder.append(cap.cursorId)
                    self.onCursorId?(cap.cursorId, true)
                } else {
                    self.sentCursorIds.insert(cap.cursorId)
                    self.sentCursorOrder.append(cap.cursorId)
                    while self.sentCursorOrder.count > Self.maxClientCacheEntries {
                        let evicted = self.sentCursorOrder.removeFirst()
                        self.sentCursorIds.remove(evicted)
                    }
                    if let packet = cap.packetData {
                        self.onCursorShape?(packet)
                    }
                }
            }
        }
    }

    private struct CapturedCursor {
        let cursorId: UInt32
        let packetData: Data?
    }

    private static func captureCursor(_ cursor: NSCursor) -> CapturedCursor? {
        let image = cursor.image
        let ptSize = image.size
        guard ptSize.width > 0, ptSize.height > 0 else { return nil }

        // Choose scale (1.0 or 2.0) bounded to max 128x128 px
        var scale: CGFloat = 2.0
        if ptSize.width * scale > 128.0 || ptSize.height * scale > 128.0 {
            scale = 1.0
        }
        let pxW = max(1, min(128, Int((ptSize.width * scale).rounded())))
        let pxH = max(1, min(128, Int((ptSize.height * scale).rounded())))

        let rawLen = pxW * pxH * 4
        var rgba = [UInt8](repeating: 0, count: rawLen)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        let ok = rgba.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: pxW,
                      height: pxH,
                      bitsPerComponent: 8,
                      bytesPerRow: pxW * 4,
                      space: colorSpace,
                      bitmapInfo: bitmapInfo
                  ) else {
                return false
            }
            ctx.clear(CGRect(x: 0, y: 0, width: pxW, height: pxH))
            let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = nsCtx
            image.draw(in: NSRect(x: 0, y: 0, width: pxW, height: pxH),
                       from: .zero,
                       operation: .copy,
                       fraction: 1.0)
            NSGraphicsContext.restoreGraphicsState()
            return true
        }
        guard ok else { return nil }

        let hot = cursor.hotSpot
        let hotX = UInt16(max(0, min(pxW - 1, Int((hot.x * scale).rounded()))))
        let hotY = UInt16(max(0, min(pxH - 1, Int((hot.y * scale).rounded()))))
        let scaleX10 = UInt8(max(10, min(40, Int((scale * 10.0).rounded()))))

        // FNV-1a 32-bit hash over pixels + dimensions + hotSpot
        var hash: UInt32 = 2166136261
        for b in rgba {
            hash ^= UInt32(b)
            hash = hash &* 16777619
        }
        hash ^= UInt32(pxW) | (UInt32(pxH) << 16)
        hash = hash &* 16777619
        hash ^= UInt32(hotX) | (UInt32(hotY) << 16)
        hash = hash &* 16777619
        if hash == 0 { hash = 1 }

        let maxDst = rawLen + 512
        var lz4Buf = [UInt8](repeating: 0, count: maxDst)
        let csz = rgba.withUnsafeBytes { srcRaw -> Int in
            guard let srcPtr = srcRaw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return lz4Buf.withUnsafeMutableBytes { dstRaw -> Int in
                guard let dstPtr = dstRaw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_encode_buffer(dstPtr, maxDst, srcPtr, rawLen, nil, COMPRESSION_LZ4)
            }
        }
        guard csz > 0 else { return nil }

        var ch = LDCursorHeader(
            cursorId: hash,
            width: UInt16(pxW),
            height: UInt16(pxH),
            hotX: hotX,
            hotY: hotY,
            visible: 1,
            scaleX10: scaleX10,
            reserved: 0,
            lz4Len: UInt32(csz)
        )
        var pkt = Data(count: Int(LD_CURSOR_HEADER_SIZE) + csz)
        pkt.withUnsafeMutableBytes { raw in
            guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            ld_write_cursor_header(ptr, &ch)
            memcpy(ptr.advanced(by: Int(LD_CURSOR_HEADER_SIZE)), lz4Buf, csz)
        }
        return CapturedCursor(cursorId: hash, packetData: pkt)
    }
}
