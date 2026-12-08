import CGVirtualDisplayPrivate
import CoreVideo
import Foundation

/// High-performance Kitty graphics renderer over POSIX shared memory (`t=s`):
/// 1. Zero-copy previous-frame retention (retains SCK's `CVPixelBuffer` directly — zero `prev` `memcpy`).
/// 2. ARM64 NEON 64-byte SIMD tight dirty-box diff + `vqtbl1q_u8` BGRA->RGBA swizzle (`~0.59 ms/frame`).
/// 3. Adaptive coalescing: 1..4 dirty tiles upload in-place; larger updates coalesce into 1 single upload.
final class KittyRenderer {
    private let tty: TTY
    private var cellW = 1, cellH = 1
    private var tileW = 1, tileH = 1
    private var frameW = 0, frameH = 0
    private var prevBuffer: CVPixelBuffer?
    private var needsFull = true
    private var activeOverlayIDs = Set<UInt32>()

    private var shmCounter: UInt64 = 0
    private let pidPrefix = "/tn\(getpid())_"

    private(set) var renderTime: TimeInterval = 0
    private(set) var framesSeen = 0
    private(set) var framesDrawn = 0
    private(set) var fullFrames = 0
    private(set) var tileFrames = 0
    private(set) var uploads = 0
    private(set) var bytesSent = 0

    private var limitW = Int.max, limitH = Int.max
    private let coalesceTileThreshold = 4
    /// A remote client is watching (Rex on an iPhone): the terminal server re-encodes every image
    /// for it, so changes go out as dirty tiles (up to half the frame) rather than whole frames.
    /// Render queue only.
    var sparse = false
    /// When true (window fills the pane), fills rounded-corner transparent cutouts with the window's own titlebar color.
    var fillRoundedCorners = true
    private var sampledEdgeRGBA: UInt32 = 0xff1e_1e1e

    init(tty: TTY) { self.tty = tty }

    func cleanup() { prevBuffer = nil }

    func reset(cellWidth: Int, cellHeight: Int, paneWidth: Int, paneHeight: Int) {
        limitW = max(paneWidth, 1)
        limitH = max(paneHeight, 1)
        needsFull = true
        prevBuffer = nil
        guard cellWidth != cellW || cellHeight != cellH else { return }
        cellW = max(cellWidth, 1)
        cellH = max(cellHeight, 1)
        tileW = cellW * max(1, 256 / cellW)
        tileH = cellH * max(1, 144 / cellH)
        frameW = 0
        frameH = 0
        activeOverlayIDs.removeAll()
        tty.write("\u{1b}_Ga=d,d=A,q=2\u{1b}\\\u{1b}[2J")
    }

    func render(_ pb: CVPixelBuffer) {
        let started = ProcessInfo.processInfo.systemUptime
        defer {
            renderTime += ProcessInfo.processInfo.systemUptime - started
            framesSeen += 1
        }

        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return }

        let w = min(CVPixelBufferGetWidth(pb), limitW)
        let h = min(CVPixelBufferGetHeight(pb), limitH)
        guard w > 0, h > 0 else { return }

        let bpr = CVPixelBufferGetBytesPerRow(pb)
        let src = base.assumingMemoryBound(to: UInt8.self)

        if w != frameW || h != frameH {
            frameW = w
            frameH = h
            prevBuffer = nil
            needsFull = true
        }

        if needsFull || prevBuffer == nil {
            needsFull = false
            sampleEdgeColor(src: src, bpr: bpr, w: w, h: h)
            sendFullFrame(src: src, bpr: bpr, w: w, h: h)
            prevBuffer = pb
            return
        }

        let prevPB = prevBuffer!
        if prevPB === pb { return }
        CVPixelBufferLockBaseAddress(prevPB, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(prevPB, .readOnly) }
        guard let prevBaseRaw = CVPixelBufferGetBaseAddress(prevPB) else {
            sendFullFrame(src: src, bpr: bpr, w: w, h: h)
            prevBuffer = pb
            return
        }
        let prevBpr = CVPixelBufferGetBytesPerRow(prevPB)
        let prevSrc = prevBaseRaw.assumingMemoryBound(to: UInt8.self)

        let box = tapp_find_dirty_box(src, bpr, prevSrc, prevBpr, 0, 0, Int32(w), Int32(h))
        guard box.dirty != 0 else { return }

        let cols = (w + tileW - 1) / tileW
        let tx0 = Int(box.x0) / tileW
        let tx1 = min(cols - 1, (Int(box.x1) - 1) / tileW)
        let ty0 = Int(box.y0) / tileH
        let ty1 = min(((h + tileH - 1) / tileH) - 1, (Int(box.y1) - 1) / tileH)
        let boxArea = Int(box.x1 - box.x0) * Int(box.y1 - box.y0)

        let spanTiles = (tx1 - tx0 + 1) * (ty1 - ty0 + 1)
        let rows = (h + tileH - 1) / tileH
        // Sparse: up to half the tiles, and never all of them (a whole frame is one upload).
        let maxTiles = sparse ? min(max(1, cols * rows - 1), max(coalesceTileThreshold, cols * rows / 2)) : coalesceTileThreshold
        if !sparse, spanTiles > coalesceTileThreshold * 2 || boxArea * 3 > w * h {
            sendFullFrame(src: src, bpr: bpr, w: w, h: h)
            prevBuffer = pb
            return
        }

        var dirtyTiles: [(tx: Int, ty: Int, x0: Int, y0: Int, tw: Int, th: Int)] = []
        dirtyTiles.reserveCapacity(coalesceTileThreshold + 1)

        if tx0 == tx1 && ty0 == ty1 {
            let x0 = tx0 * tileW, y0 = ty0 * tileH
            dirtyTiles.append((tx0, ty0, x0, y0, min(tileW, w - x0), min(tileH, h - y0)))
        } else {
            for ty in ty0...ty1 {
                let y0 = ty * tileH
                let th = min(tileH, h - y0)
                for tx in tx0...tx1 {
                    let x0 = tx * tileW
                    let tw = min(tileW, w - x0)
                    let tb = tapp_find_dirty_box(src, bpr, prevSrc, prevBpr, Int32(x0), Int32(y0), Int32(x0 + tw), Int32(y0 + th))
                    if tb.dirty != 0 {
                        dirtyTiles.append((tx, ty, x0, y0, tw, th))
                        if dirtyTiles.count > maxTiles {
                            sendFullFrame(src: src, bpr: bpr, w: w, h: h)
                            prevBuffer = pb
                            return
                        }
                    }
                }
            }
        }
        guard !dirtyTiles.isEmpty else { return }

        var out: [UInt8] = []
        out.reserveCapacity(dirtyTiles.count * 128 + 32)
        out.append(contentsOf: Self.syncBegin)

        for t in dirtyTiles {
            let id = UInt32(2 + t.ty * cols + t.tx)
            let row = t.y0 / cellH + 1
            let col = t.x0 / cellW + 1
            let tilePtr = src + t.y0 * bpr + t.x0 * 4
            let touchesEdge = fillRoundedCorners && (t.y0 < 28 || t.y0 + t.th > h - 28)
            if appendSHM(&out, id: id, zIndex: 1, src: tilePtr, bpr: bpr, w: t.tw, h: t.th, row: row, col: col, fillCorners: touchesEdge) {
                activeOverlayIDs.insert(id)
            }
        }

        out.append(contentsOf: Self.syncEnd)
        bytesSent += out.count
        framesDrawn += 1
        tileFrames += 1
        tty.write(out)
        prevBuffer = pb
    }

    private func sendFullFrame(src: UnsafePointer<UInt8>, bpr: Int, w: Int, h: Int) {
        var out: [UInt8] = []
        out.reserveCapacity(256 + activeOverlayIDs.count * 24)
        out.append(contentsOf: Self.syncBegin)
        if framesDrawn == 0 {
            // Clear startup status line on row 1 so it never peeks through top corners
            out.append(contentsOf: "\u{1b}[2J".utf8)
        }

        if !activeOverlayIDs.isEmpty {
            for id in activeOverlayIDs {
                out.append(contentsOf: "\u{1b}_Ga=d,d=I,i=\(id),q=2\u{1b}\\".utf8)
            }
            activeOverlayIDs.removeAll(keepingCapacity: true)
        }

        _ = appendSHM(&out, id: 1, zIndex: 0, src: src, bpr: bpr, w: w, h: h, row: 1, col: 1, fillCorners: fillRoundedCorners)

        out.append(contentsOf: Self.syncEnd)
        bytesSent += out.count
        framesDrawn += 1
        fullFrames += 1
        tty.write(out)
    }

    private func sampleEdgeColor(src: UnsafePointer<UInt8>, bpr: Int, w: Int, h: Int) {
        guard w > 40, h > 8 else { return }
        // Sample an opaque pixel from the window's top titlebar chrome (away from rounded corners)
        let sx = min(w / 2, 120)
        for sy in [2, 4, 8, 12] where sy < h {
            let p = src + sy * bpr + sx * 4
            if p[3] >= 250 {
                // BGRA -> packed RGBA (r in low byte)
                sampledEdgeRGBA = UInt32(p[2]) | (UInt32(p[1]) << 8) | (UInt32(p[0]) << 16) | (0xff << 24)
                return
            }
        }
    }

    @discardableResult
    private func appendSHM(
        _ out: inout [UInt8],
        id: UInt32,
        zIndex: Int,
        src: UnsafePointer<UInt8>,
        bpr: Int,
        w: Int,
        h: Int,
        row: Int,
        col: Int,
        fillCorners: Bool
    ) -> Bool {
        let size = w * h * 4
        shmCounter &+= 1
        let name = "\(pidPrefix)\(shmCounter)"
        guard let ptr = tapp_shm_create(name, size) else {
            log("shm_open failed: \(errno)")
            return false
        }
        tapp_swizzle_bgra_rgba(
            src, bpr,
            ptr.assumingMemoryBound(to: UInt8.self), w * 4,
            Int32(w), Int32(h),
            fillCorners ? 1 : 0,
            sampledEdgeRGBA
        )
        tapp_shm_unmap(ptr, size)
        uploads += 1
        out.append(contentsOf: "\u{1b}[\(row);\(col)H\u{1b}_Ga=T,f=32,s=\(w),v=\(h),i=\(id),p=1,z=\(zIndex),q=2,C=1,t=s,S=\(size);".utf8)
        out.append(contentsOf: Data(name.utf8).base64EncodedData())
        out.append(0x1b)
        out.append(0x5c)
        return true
    }

    private static let syncBegin = Array("\u{1b}[?2026h".utf8)
    private static let syncEnd = Array("\u{1b}[?2026l".utf8)
}
