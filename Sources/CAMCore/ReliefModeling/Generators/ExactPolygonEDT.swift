import CADCore
import Foundation

/// Exact continuous Euclidean distance transform from masked grid cell centers to polygon boundary segments.
///
/// Algorithm:
/// 1. Seed boundary-band cells (within ±1 cell of any segment) with nearest segment ID.
/// 2. Two-pass 8-SSED segment-ID propagation produces a tight upper bound `dUpperSq` at every masked cell.
/// 3. Parallel compact segment-BVH certification prunes any node farther than `dUpperSq` and shrinks
///    `bestSq` whenever any segment (including tiny inward kinks not captured by boundary seeding) is closer.
enum ExactPolygonEDT {
    struct Segment: Sendable {
        let ax: Double, ay: Double
        let bx: Double, by: Double
        let dx: Double, dy: Double
        let invLenSq: Double
        let minX: Double, maxX: Double, minY: Double, maxY: Double
        let cx: Double, cy: Double

        init(a: Vec2, b: Vec2) {
            self.ax = a.x; self.ay = a.y
            self.bx = b.x; self.by = b.y
            let dx = b.x - a.x, dy = b.y - a.y
            self.dx = dx; self.dy = dy
            let lenSq = dx * dx + dy * dy
            self.invLenSq = lenSq > 1e-24 ? (1.0 / lenSq) : 0.0
            self.minX = min(a.x, b.x); self.maxX = max(a.x, b.x)
            self.minY = min(a.y, b.y); self.maxY = max(a.y, b.y)
            self.cx = 0.5 * (a.x + b.x); self.cy = 0.5 * (a.y + b.y)
        }

        @inline(__always)
        func distSq(toX px: Double, y py: Double) -> Double {
            let vx = px - ax, vy = py - ay
            if invLenSq == 0 { return vx * vx + vy * vy }
            let t = min(1.0, max(0.0, (vx * dx + vy * dy) * invLenSq))
            let qx = ax + dx * t - px
            let qy = ay + dy * t - py
            return qx * qx + qy * qy
        }
    }

    private struct BVHNode: Sendable {
        let minX: Double, minY: Double, maxX: Double, maxY: Double
        /// When `count > 0`, leaf range `start ..< start + count` in `orderedSegments`.
        /// When `count == 0`, internal node with children `left = start`, `right = rightChild`.
        let start: Int32
        let rightChild: Int32
        let count: Int32

        @inline(__always)
        func aabbDistSq(toX px: Double, y py: Double) -> Double {
            let dx = px < minX ? (minX - px) : (px > maxX ? (px - maxX) : 0.0)
            let dy = py < minY ? (minY - py) : (py > maxY ? (py - maxY) : 0.0)
            return dx * dx + dy * dy
        }
    }

    private struct SegmentBVH: Sendable {
        let nodes: [BVHNode]
        let segments: [Segment]

        init(segments raw: [Segment]) {
            guard !raw.isEmpty else { self.nodes = []; self.segments = []; return }
            var ordered = raw
            var nodes: [BVHNode] = []
            nodes.reserveCapacity(raw.count * 2)

            func build(range: Range<Int>) -> Int32 {
                var minX = Double.infinity, minY = Double.infinity
                var maxX = -Double.infinity, maxY = -Double.infinity
                var cMinX = Double.infinity, cMinY = Double.infinity
                var cMaxX = -Double.infinity, cMaxY = -Double.infinity
                for i in range {
                    let s = ordered[i]
                    if s.minX < minX { minX = s.minX }
                    if s.minY < minY { minY = s.minY }
                    if s.maxX > maxX { maxX = s.maxX }
                    if s.maxY > maxY { maxY = s.maxY }
                    if s.cx < cMinX { cMinX = s.cx }
                    if s.cy < cMinY { cMinY = s.cy }
                    if s.cx > cMaxX { cMaxX = s.cx }
                    if s.cy > cMaxY { cMaxY = s.cy }
                }
                let nodeIdx = Int32(nodes.count)
                let count = range.count
                if count <= 8 {
                    nodes.append(BVHNode(minX: minX, minY: minY, maxX: maxX, maxY: maxY,
                                         start: Int32(range.lowerBound), rightChild: -1, count: Int32(count)))
                    return nodeIdx
                }
                let useX = (cMaxX - cMinX) >= (cMaxY - cMinY)
                let midVal = useX ? 0.5 * (cMinX + cMaxX) : 0.5 * (cMinY + cMaxY)
                var lo = range.lowerBound
                var hi = range.upperBound - 1
                while lo <= hi {
                    let c = useX ? ordered[lo].cx : ordered[lo].cy
                    if c < midVal {
                        lo += 1
                    } else {
                        ordered.swapAt(lo, hi)
                        hi -= 1
                    }
                }
                var split = lo
                if split <= range.lowerBound || split >= range.upperBound {
                    split = (range.lowerBound + range.upperBound) >> 1
                }
                nodes.append(BVHNode(minX: minX, minY: minY, maxX: maxX, maxY: maxY,
                                     start: 0, rightChild: 0, count: 0))
                let left = build(range: range.lowerBound..<split)
                let right = build(range: split..<range.upperBound)
                nodes[Int(nodeIdx)] = BVHNode(minX: minX, minY: minY, maxX: maxX, maxY: maxY,
                                              start: left, rightChild: right, count: 0)
                return nodeIdx
            }

            _ = build(range: 0..<ordered.count)
            self.nodes = nodes
            self.segments = ordered
        }

        @inline(__always)
        func certify(x px: Double, y py: Double, upperBoundSq: Double) -> Double {
            guard !nodes.isEmpty else { return upperBoundSq }
            var best = upperBoundSq
            var stack = (0 as Int32, 0 as Int32, 0 as Int32, 0 as Int32,
                         0 as Int32, 0 as Int32, 0 as Int32, 0 as Int32,
                         0 as Int32, 0 as Int32, 0 as Int32, 0 as Int32,
                         0 as Int32, 0 as Int32, 0 as Int32, 0 as Int32,
                         0 as Int32, 0 as Int32, 0 as Int32, 0 as Int32,
                         0 as Int32, 0 as Int32, 0 as Int32, 0 as Int32,
                         0 as Int32, 0 as Int32, 0 as Int32, 0 as Int32,
                         0 as Int32, 0 as Int32, 0 as Int32, 0 as Int32)
            var sp = 1
            // Using fixed inline stack up to depth 32; rare deeper trees fall back to array.
            var overflow: [Int32] = []
            withUnsafeMutableBytes(of: &stack) { raw in
                let st = raw.bindMemory(to: Int32.self)
                st[0] = 0
                while sp > 0 || !overflow.isEmpty {
                    let idx: Int
                    if !overflow.isEmpty {
                        idx = Int(overflow.removeLast())
                    } else {
                        sp -= 1
                        idx = Int(st[sp])
                    }
                    let node = nodes[idx]
                    if node.aabbDistSq(toX: px, y: py) >= best { continue }
                    if node.count > 0 {
                        let s0 = Int(node.start)
                        let s1 = s0 + Int(node.count)
                        for sIdx in s0..<s1 {
                            let d2 = segments[sIdx].distSq(toX: px, y: py)
                            if d2 < best { best = d2 }
                        }
                    } else {
                        let l = node.start, r = node.rightChild
                        let dl = nodes[Int(l)].aabbDistSq(toX: px, y: py)
                        let dr = nodes[Int(r)].aabbDistSq(toX: px, y: py)
                        // Visit nearer child first to shrink `best` rapidly.
                        let first = dl <= dr ? l : r
                        let second = dl <= dr ? r : l
                        let dFirst = dl <= dr ? dl : dr
                        let dSecond = dl <= dr ? dr : dl
                        if dSecond < best {
                            if sp < 32 { st[sp] = second; sp += 1 } else { overflow.append(second) }
                        }
                        if dFirst < best {
                            if sp < 32 { st[sp] = first; sp += 1 } else { overflow.append(first) }
                        }
                    }
                }
            }
            return best
        }
    }

    /// Computes exact Euclidean distance from every masked cell center in `mask` to the nearest boundary
    /// segment in `loops`. Unmasked cells hold `0`.
    static func computeDistances(loops: [[Vec2]], spec: ReliefGridSpec, mask: [UInt8]) -> [Double] {
        var segs: [Segment] = []
        for loop in loops where loop.count >= 2 {
            let n = loop.count
            for i in 0..<n {
                let a = loop[i], b = loop[(i + 1) % n]
                if a.distance(to: b) > 1e-12 {
                    segs.append(Segment(a: a, b: b))
                }
            }
        }
        let cols = spec.columns, rows = spec.rows
        let count = cols * rows
        guard !segs.isEmpty else { return [Double](repeating: 0, count: count) }

        let bvh = SegmentBVH(segments: segs)
        let orderedSegs = bvh.segments
        let ox = spec.origin.x, oy = spec.origin.y
        let cs = spec.cellSize, invCS = 1.0 / cs

        var bestDistSq = [Double](repeating: .infinity, count: count)
        var nearestSeg = [Int32](repeating: -1, count: count)

        for (sIdx, seg) in orderedSegs.enumerated() {
            let fi0 = (seg.minX - ox) * invCS - 1
            let fi1 = (seg.maxX - ox) * invCS + 1
            let fj0 = (seg.minY - oy) * invCS - 1
            let fj1 = (seg.maxY - oy) * invCS + 1
            if fi1 < 0 || fi0 > Double(cols - 1) || fj1 < 0 || fj0 > Double(rows - 1) { continue }
            let i0 = SafeInt.clampedFloor(fi0, min: 0, max: cols - 1)
            let i1 = SafeInt.clampedCeil(fi1, min: 0, max: cols - 1)
            let j0 = SafeInt.clampedFloor(fj0, min: 0, max: rows - 1)
            let j1 = SafeInt.clampedCeil(fj1, min: 0, max: rows - 1)
            guard i0 <= i1, j0 <= j1 else { continue }
            let sid = Int32(sIdx)
            for j in j0...j1 {
                let cy = oy + Double(j) * cs
                let rowBase = j * cols
                for i in i0...i1 {
                    let k = rowBase + i
                    if mask[k] == 0 { continue }
                    let cx = ox + Double(i) * cs
                    let d2 = seg.distSq(toX: cx, y: cy)
                    if d2 < bestDistSq[k] {
                        bestDistSq[k] = d2
                        nearestSeg[k] = sid
                    }
                }
            }
        }

        bestDistSq.withUnsafeMutableBufferPointer { distBuf in
            nearestSeg.withUnsafeMutableBufferPointer { segBuf in
                mask.withUnsafeBufferPointer { maskBuf in
                    let dist = distBuf.baseAddress!
                    let nSeg = segBuf.baseAddress!
                    let mPtr = maskBuf.baseAddress!

                    @inline(__always)
                    func relax(_ k: Int, from neighbor: Int, cx: Double, cy: Double) {
                        let sid = nSeg[neighbor]
                        if sid < 0 || sid == nSeg[k] { return }
                        let d2 = orderedSegs[Int(sid)].distSq(toX: cx, y: cy)
                        if d2 < dist[k] {
                            dist[k] = d2
                            nSeg[k] = sid
                        }
                    }

                    // Forward pass
                    for j in 0..<rows {
                        let cy = oy + Double(j) * cs
                        let row = j * cols
                        let prevRow = (j - 1) * cols
                        for i in 0..<cols {
                            let k = row + i
                            if mPtr[k] == 0 { continue }
                            let cx = ox + Double(i) * cs
                            if i > 0 { relax(k, from: k - 1, cx: cx, cy: cy) }
                            if j > 0 {
                                relax(k, from: prevRow + i, cx: cx, cy: cy)
                                if i > 0 { relax(k, from: prevRow + i - 1, cx: cx, cy: cy) }
                                if i + 1 < cols { relax(k, from: prevRow + i + 1, cx: cx, cy: cy) }
                            }
                        }
                    }

                    // Backward pass
                    for j in (0..<rows).reversed() {
                        let cy = oy + Double(j) * cs
                        let row = j * cols
                        let nextRow = (j + 1) * cols
                        for i in (0..<cols).reversed() {
                            let k = row + i
                            if mPtr[k] == 0 { continue }
                            let cx = ox + Double(i) * cs
                            if i + 1 < cols { relax(k, from: k + 1, cx: cx, cy: cy) }
                            if j + 1 < rows {
                                relax(k, from: nextRow + i, cx: cx, cy: cy)
                                if i + 1 < cols { relax(k, from: nextRow + i + 1, cx: cx, cy: cy) }
                                if i > 0 { relax(k, from: nextRow + i - 1, cx: cx, cy: cy) }
                            }
                        }
                    }
                }
            }
        }

        var out = [Double](repeating: 0, count: count)
        let bandCount = rows >= 64 ? min(16, max(1, rows / 32)) : 1
        let rowsPerBand = (rows + bandCount - 1) / bandCount
        out.withUnsafeMutableBufferPointer { outBuf in
            bestDistSq.withUnsafeBufferPointer { distBuf in
                mask.withUnsafeBufferPointer { maskBuf in
                    let oPtr = SendableMutablePointer(outBuf.baseAddress!)
                    let dPtr = SendablePointer(distBuf.baseAddress!)
                    let mPtr = SendablePointer(maskBuf.baseAddress!)
                    parallelFor(bandCount) { band in
                        let jStart = band * rowsPerBand
                        let jEnd = min(rows, jStart + rowsPerBand)
                        for j in jStart..<jEnd {
                            let cy = oy + Double(j) * cs
                            let row = j * cols
                            for i in 0..<cols {
                                let k = row + i
                                if mPtr[k] == 0 { continue }
                                let cx = ox + Double(i) * cs
                                let exactSq = bvh.certify(x: cx, y: cy, upperBoundSq: dPtr[k])
                                oPtr[k] = exactSq > 0 && exactSq.isFinite ? exactSq.squareRoot() : 0.0
                            }
                        }
                    }
                }
            }
        }
        return out
    }
}
