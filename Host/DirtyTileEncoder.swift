import Foundation
import CoreVideo
import CoreGraphics
import Compression

final class DirtyTileEncoder {
    private let tileQueue = DispatchQueue(label: "com.landesk.dirtytile", qos: .userInitiated)
    private var lastPixelBuffer: CVPixelBuffer?
    private var accumulatedDirtyRect: CGRect = .null
    private var refinementWork: DispatchWorkItem?
    private var lastRefinementAtNs: UInt64 = 0
    private var generation: UInt64 = 0
    private let encodeLock = NSLock()
    private var rawScratch = UnsafeMutablePointer<UInt8>.allocate(capacity: 640 * 320 * 4)
    private var rawScratchCap: Int = 640 * 320 * 4
    private var lz4Scratch = UnsafeMutablePointer<UInt8>.allocate(capacity: 640 * 320 * 4 + 4096)
    private var lz4ScratchCap: Int = 640 * 320 * 4 + 4096

    var idleDelayMs: Int = 650
    var minCooldownSec: Double = 2.0
    var minCompressionRatio: Int = 6

    var requestOneShotBGRA: ((@escaping (CVPixelBuffer?) -> Void) -> Void)?
    var onRefinementTileReady: ((Data) -> Void)?

    deinit {
        cancelPending()
        encodeLock.lock()
        rawScratch.deallocate()
        lz4Scratch.deallocate()
        encodeLock.unlock()
    }

    func cancelPending() {
        tileQueue.async { [weak self] in
            self?.generation &+= 1
            self?.refinementWork?.cancel()
            self?.refinementWork = nil
            self?.accumulatedDirtyRect = .null
            self?.lastPixelBuffer = nil
            self?.lastRefinementAtNs = 0
        }
    }

    static func boundingDirtyRect(from rects: [CGRect], width: Int, height: Int) -> CGRect {
        guard width > 0, height > 0 else { return .null }
        var unionRect = CGRect.null
        for r in rects where r.width > 0 && r.height > 0 {
            if unionRect.isNull {
                unionRect = r
            } else {
                unionRect = unionRect.union(r)
            }
        }
        if unionRect.isNull { return .null }
        let x0 = max(0, Int(floor(unionRect.minX)) & ~1)
        let y0 = max(0, Int(floor(unionRect.minY)) & ~1)
        let x1 = min(width, (Int(ceil(unionRect.maxX)) + 1) & ~1)
        let y1 = min(height, (Int(ceil(unionRect.maxY)) + 1) & ~1)
        guard x1 > x0, y1 > y0 else { return .null }
        return CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
    }

    func tryEncodeMicroTile(pixelBuffer: CVPixelBuffer, dirtyRects: [CGRect], screenW: Int, screenH: Int) -> Data? {
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA else {
            return nil
        }
        let pw = CVPixelBufferGetWidth(pixelBuffer)
        let ph = CVPixelBufferGetHeight(pixelBuffer)
        guard pw > 0, ph > 0 else { return nil }

        let rect = Self.boundingDirtyRect(from: dirtyRects, width: pw, height: ph)
        guard !rect.isNull else { return nil }
        let rw = Int(rect.width)
        let rh = Int(rect.height)
        let area = rw * rh
        let screenArea = max(1, screenW * screenH)
        guard area * 100 <= screenArea * 3, area <= 160_000 else {
            return nil
        }

        guard let pkt = encodeTilePacket(
            pixelBuffer: pixelBuffer,
            x: Int(rect.minX),
            y: Int(rect.minY),
            w: rw,
            h: rh,
            isRefinement: false,
            maxCompressedBytes: 8_192,
            minRatio: minCompressionRatio
        ) else {
            return nil
        }

        tileQueue.async { [weak self] in
            self?.refinementWork?.cancel()
            self?.refinementWork = nil
        }
        return pkt
    }

    func recordVideoFrame(pixelBuffer: CVPixelBuffer, dirtyRects: [CGRect]) {
        let fmt = CVPixelBufferGetPixelFormatType(pixelBuffer)
        let pw = CVPixelBufferGetWidth(pixelBuffer)
        let ph = CVPixelBufferGetHeight(pixelBuffer)
        guard pw > 0, ph > 0 else { return }

        let explicitDirty = Self.boundingDirtyRect(from: dirtyRects, width: pw, height: ph)

        tileQueue.async { [weak self] in
            guard let self = self else { return }
            self.generation &+= 1
            let gen = self.generation

            if !explicitDirty.isNull {
                if self.accumulatedDirtyRect.isNull {
                    self.accumulatedDirtyRect = explicitDirty
                } else {
                    self.accumulatedDirtyRect = self.accumulatedDirtyRect.union(explicitDirty)
                }
            } else if self.accumulatedDirtyRect.isNull {
                let rw = min(1280, pw) & ~1
                let rh = min(640, ph) & ~1
                if rw > 0 && rh > 0 {
                    self.accumulatedDirtyRect = CGRect(x: ((pw - rw) / 2) & ~1, y: ((ph - rh) / 2) & ~1, width: rw, height: rh)
                }
            }

            if fmt == kCVPixelFormatType_32BGRA {
                self.lastPixelBuffer = pixelBuffer
            } else {
                self.lastPixelBuffer = nil
            }

            self.refinementWork?.cancel()
            let delayMs = max(50, self.idleDelayMs)
            let work = DispatchWorkItem { [weak self] in
                self?.triggerRefinement(generation: gen)
            }
            self.refinementWork = work
            self.tileQueue.asyncAfter(deadline: .now() + .milliseconds(delayMs), execute: work)
        }
    }

    private func triggerRefinement(generation gen: UInt64) {
        guard self.generation == gen, !accumulatedDirtyRect.isNull else { return }

        let nowNs = DispatchTime.now().uptimeNanoseconds
        let cooldownNs = UInt64(max(0.0, minCooldownSec) * 1_000_000_000.0)
        if cooldownNs > 0 && lastRefinementAtNs > 0 && nowNs >= lastRefinementAtNs && (nowNs - lastRefinementAtNs) < cooldownNs {
            let remainMs = max(20, Int((cooldownNs - (nowNs - lastRefinementAtNs)) / 1_000_000) + 10)
            let work = DispatchWorkItem { [weak self] in
                self?.triggerRefinement(generation: gen)
            }
            self.refinementWork = work
            self.tileQueue.asyncAfter(deadline: .now() + .milliseconds(remainMs), execute: work)
            return
        }

        let dirtySnapshot = accumulatedDirtyRect
        if let bgra = lastPixelBuffer {
            accumulatedDirtyRect = .null
            lastRefinementAtNs = nowNs
            emitRefinementTiles(pixelBuffer: bgra, rect: dirtySnapshot)
            return
        }

        guard let fetcher = requestOneShotBGRA else { return }
        fetcher { [weak self] optPb in
            guard let self = self, let pb = optPb else { return }
            self.tileQueue.async { [weak self] in
                guard let self = self, self.generation == gen else { return }
                self.accumulatedDirtyRect = .null
                self.lastRefinementAtNs = DispatchTime.now().uptimeNanoseconds
                self.emitRefinementTiles(pixelBuffer: pb, rect: dirtySnapshot)
            }
        }
    }

    private func emitRefinementTiles(pixelBuffer pb: CVPixelBuffer, rect rawDirty: CGRect) {
        guard CVPixelBufferGetPixelFormatType(pb) == kCVPixelFormatType_32BGRA else { return }
        let pw = CVPixelBufferGetWidth(pb)
        let ph = CVPixelBufferGetHeight(pb)
        let dirty = rawDirty.intersection(CGRect(x: 0, y: 0, width: pw, height: ph))
        guard !dirty.isNull, dirty.width >= 2, dirty.height >= 2 else { return }

        let x0 = Int(floor(dirty.minX)) & ~1
        let y0 = Int(floor(dirty.minY)) & ~1
        let x1 = min(pw, (Int(ceil(dirty.maxX)) + 1) & ~1)
        let y1 = min(ph, (Int(ceil(dirty.maxY)) + 1) & ~1)

        var emitted = 0
        var cy = y0
        while cy < y1 && emitted < 4 {
            let th = min(320, y1 - cy)
            var cx = x0
            while cx < x1 && emitted < 4 {
                let tw = min(640, x1 - cx)
                if tw >= 2 && th >= 2 {
                    if let pkt = encodeTilePacket(
                        pixelBuffer: pb,
                        x: cx,
                        y: cy,
                        w: tw,
                        h: th,
                        isRefinement: true,
                        maxCompressedBytes: 24_576,
                        minRatio: minCompressionRatio
                    ) {
                        onRefinementTileReady?(pkt)
                        emitted += 1
                    }
                }
                cx += tw
            }
            cy += th
        }
    }

    private func encodeTilePacket(
        pixelBuffer: CVPixelBuffer,
        x: Int,
        y: Int,
        w: Int,
        h: Int,
        isRefinement: Bool,
        maxCompressedBytes: Int,
        minRatio: Int
    ) -> Data? {
        guard w > 0, h > 0, x >= 0, y >= 0 else { return nil }
        let rawLen = w * h * 4

        encodeLock.lock()
        defer { encodeLock.unlock() }

        if rawLen > rawScratchCap {
            rawScratch.deallocate()
            rawScratchCap = rawLen
            rawScratch = UnsafeMutablePointer<UInt8>.allocate(capacity: rawScratchCap)
        }
        let lz4Need = rawLen + 4096
        if lz4Need > lz4ScratchCap {
            lz4Scratch.deallocate()
            lz4ScratchCap = lz4Need
            lz4Scratch = UnsafeMutablePointer<UInt8>.allocate(capacity: lz4ScratchCap)
        }

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let srcStride = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let dstRowBytes = w * 4
        let srcPtr = base.assumingMemoryBound(to: UInt8.self)

        for row in 0..<h {
            let srcRow = srcPtr.advanced(by: (y + row) * srcStride + x * 4)
            memcpy(rawScratch.advanced(by: row * dstRowBytes), srcRow, dstRowBytes)
        }

        let csz = compression_encode_buffer(lz4Scratch, lz4ScratchCap, rawScratch, rawLen, nil, COMPRESSION_LZ4)
        guard csz > 0, csz <= maxCompressedBytes, rawLen >= csz * max(1, minRatio) else {
            return nil
        }

        var th = LDDirtyTileHeader(
            x: UInt16(x),
            y: UInt16(y),
            width: UInt16(w),
            height: UInt16(h),
            flags: isRefinement ? 1 : 0,
            reserved8: 0,
            reserved16: 0,
            rawLen: UInt32(rawLen)
        )
        var out = Data(count: Int(LD_DIRTY_TILE_HEADER_SIZE) + csz)
        out.withUnsafeMutableBytes { raw in
            guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            ld_write_dirty_tile_header(ptr, &th)
            memcpy(ptr.advanced(by: Int(LD_DIRTY_TILE_HEADER_SIZE)), lz4Scratch, csz)
        }
        return out
    }
}
