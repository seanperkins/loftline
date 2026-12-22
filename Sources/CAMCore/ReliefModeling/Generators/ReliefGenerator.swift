import CADCore
import Foundation

/// Shared helpers for relief component generators.
enum ReliefGeneratorSupport {
    /// Resolves a referenced shape ensuring it belongs to an active, non-parked, non-keep-out,
    /// top-side primary-sheet layer with finite, in-range coordinates.
    static func resolveShape(id: UUID, in document: Document, componentID: UUID, componentName: String,
                             role: String, strictForCAM: Bool,
                             diagnostics: inout [ReliefDiagnostic]) throws -> Shape? {
        func reject(_ msg: String) throws -> Shape? {
            try failOrDiagnose(msg, componentID: componentID, componentName: componentName,
                               strictForCAM: strictForCAM, diagnostics: &diagnostics)
            return nil
        }
        guard let shape = document.shape(id: id) else {
            return try reject("Component \"\(componentName)\" references a missing \(role) vector (\(id.uuidString)).")
        }
        if NestSheets.parkedLayerIDs(in: document).contains(shape.layerID) {
            return try reject("Component \"\(componentName)\" references a \(role) vector on a parked nest sheet.")
        }
        if Fixtures.keepOutLayerIDs(in: document).contains(shape.layerID) {
            return try reject("Component \"\(componentName)\" references a \(role) vector on a clamp / keep-out layer.")
        }
        let primaryJob = document.job(ofSheet: MaterialSheet.primaryID) ?? document.job
        if let layer = document.layer(id: shape.layerID) {
            if let sheetID = layer.sheetID, sheetID != MaterialSheet.primaryID {
                return try reject("Component \"\(componentName)\" references a \(role) vector on a secondary material sheet.")
            }
            if primaryJob.isTwoSided && layer.side == .bottom {
                return try reject("Component \"\(componentName)\" references a \(role) vector on the bottom side (composite reliefs are top-side only).")
            }
        }
        let b = shape.bounds()
        if !b.isEmpty,
           (!b.min.x.isFinite || !b.min.y.isFinite || !b.max.x.isFinite || !b.max.y.isFinite
            || abs(b.min.x) > ReliefModel.maxMagnitude || abs(b.min.y) > ReliefModel.maxMagnitude
            || abs(b.max.x) > ReliefModel.maxMagnitude || abs(b.max.y) > ReliefModel.maxMagnitude) {
            return try reject("Component \"\(componentName)\" references a \(role) vector whose coordinates exceed ±\(ReliefModel.maxMagnitude).")
        }
        return shape
    }

    static func failOrDiagnose(_ message: String, componentID: UUID, componentName: String,
                               strictForCAM: Bool, diagnostics: inout [ReliefDiagnostic]) throws {
        if strictForCAM { throw CAMError.invalidParameter(message) }
        diagnostics.append(ReliefDiagnostic(componentID: componentID, componentName: componentName, message: message))
    }

    /// Scanline-fills `loops` with the even-odd rule into `grid.mask`, returning the count of masked cells.
    @discardableResult
    static func scanlineFillEvenOdd(loops: [[Vec2]], into grid: inout ReliefGrid) -> Int {
        guard !loops.isEmpty else { return 0 }
        let cols = grid.columns, rows = grid.rows
        let ox = grid.spec.origin.x, oy = grid.spec.origin.y
        let cs = grid.spec.cellSize, invCS = 1.0 / cs

        struct Edge {
            let yMin: Double, yMax: Double
            let xAtYMin: Double
            let dxPerY: Double
        }
        var edges: [Edge] = []
        var globalMinY = Double.infinity
        var globalMaxY = -Double.infinity
        for loop in loops where loop.count >= 3 {
            var j = loop.count - 1
            for i in loop.indices {
                let a = loop[j], b = loop[i]
                j = i
                guard a.x.isFinite, a.y.isFinite, b.x.isFinite, b.y.isFinite else { continue }
                if abs(a.y - b.y) <= 1e-12 { continue }
                if a.y < b.y {
                    edges.append(Edge(yMin: a.y, yMax: b.y, xAtYMin: a.x, dxPerY: (b.x - a.x) / (b.y - a.y)))
                    if a.y < globalMinY { globalMinY = a.y }
                    if b.y > globalMaxY { globalMaxY = b.y }
                } else {
                    edges.append(Edge(yMin: b.y, yMax: a.y, xAtYMin: b.x, dxPerY: (a.x - b.x) / (a.y - b.y)))
                    if b.y < globalMinY { globalMinY = b.y }
                    if a.y > globalMaxY { globalMaxY = a.y }
                }
            }
        }
        guard !edges.isEmpty else { return 0 }

        let fMinJ = (globalMinY - oy) * invCS
        let fMaxJ = (globalMaxY - oy) * invCS
        if fMaxJ < 0 || fMinJ > Double(rows - 1) { return 0 }
        let jStart = SafeInt.clampedFloor(fMinJ, min: 0, max: rows - 1)
        let jEnd = SafeInt.clampedCeil(fMaxJ, min: 0, max: rows - 1)
        guard jStart <= jEnd else { return 0 }

        var filled = 0
        var xs: [Double] = []
        xs.reserveCapacity(32)
        grid.mask.withUnsafeMutableBufferPointer { buf in
            let base = buf.baseAddress!
            for row in jStart...jEnd {
                let y = oy + Double(row) * cs
                xs.removeAll(keepingCapacity: true)
                for e in edges {
                    if y >= e.yMin && y < e.yMax {
                        let x = e.xAtYMin + (y - e.yMin) * e.dxPerY
                        if x.isFinite { xs.append(x) }
                    }
                }
                guard xs.count >= 2 else { continue }
                xs.sort()
                let rowBase = row * cols
                var idx = 0
                while idx + 1 < xs.count {
                    let x0 = xs[idx], x1 = xs[idx + 1]
                    idx += 2
                    let fi0 = (x0 - ox) * invCS
                    let fi1 = (x1 - ox) * invCS
                    if fi1 < 0 || fi0 > Double(cols - 1) { continue }
                    let i0 = SafeInt.clampedCeil(fi0, min: 0, max: cols - 1)
                    let i1 = SafeInt.clampedFloor(fi1, min: 0, max: cols - 1)
                    if i0 <= i1 {
                        for i in i0...i1 {
                            if base[rowBase + i] == 0 {
                                base[rowBase + i] = 1
                                filled += 1
                            }
                        }
                    }
                }
            }
        }
        return filled
    }

    /// Piecewise-linear 1D cross-section profile `z(v)` for `v ∈ [0, 1]` where highest `z` wins at duplicate `v`.
    struct CrossSectionProfile: Sendable {
        struct Segment: Sendable {
            let v0: Double, z0: Double
            let v1: Double, z1: Double
        }
        let segments: [Segment]
        let naturalWidth: Double

        init?(shape: Shape, reverse: Bool, tolerance: Double) {
            guard let path = shape.paths.first else { return nil }
            let pts = path.flattened(tolerance: tolerance)
            guard pts.count >= 2 else { return nil }
            var minX = Double.infinity, maxX = -Double.infinity
            var minY = Double.infinity
            for p in pts {
                guard p.x.isFinite, p.y.isFinite else { return nil }
                if p.x < minX { minX = p.x }
                if p.x > maxX { maxX = p.x }
                if p.y < minY { minY = p.y }
            }
            let width = maxX - minX
            guard width > 1e-9, width.isFinite else { return nil }
            self.naturalWidth = width
            let invW = 1.0 / width
            var segs: [Segment] = []
            segs.reserveCapacity(pts.count)
            let count = path.isClosed ? pts.count : (pts.count - 1)
            for i in 0..<count {
                let a = pts[i], b = pts[(i + 1) % pts.count]
                var va = (a.x - minX) * invW
                var vb = (b.x - minX) * invW
                if reverse { va = 1.0 - va; vb = 1.0 - vb }
                let za = a.y - minY
                let zb = b.y - minY
                if va <= vb {
                    segs.append(Segment(v0: va, z0: za, v1: vb, z1: zb))
                } else {
                    segs.append(Segment(v0: vb, z0: zb, v1: va, z1: za))
                }
            }
            guard !segs.isEmpty else { return nil }
            self.segments = segs
        }

        /// Evaluates the upper envelope `z(v)` at normalized `v ∈ [0, 1]`.
        @inline(__always)
        func eval(v rawV: Double) -> Double {
            let v = min(1.0, max(0.0, rawV))
            var best = -Double.infinity
            let eps = 1e-9
            for s in segments {
                if v >= s.v0 - eps && v <= s.v1 + eps {
                    let span = s.v1 - s.v0
                    let z: Double
                    if span <= 1e-12 {
                        z = max(s.z0, s.z1)
                    } else {
                        let t = min(1.0, max(0.0, (v - s.v0) / span))
                        z = s.z0 + (s.z1 - s.z0) * t
                    }
                    if z > best { best = z }
                }
            }
            return best.isFinite ? best : 0.0
        }
    }

    /// Arc-length parameterized polyline with optional closed loop wrap.
    struct SampledRail: Sendable {
        let points: [Vec2]
        let cumulative: [Double]
        let totalLength: Double
        let isClosed: Bool

        init?(path: Path, tolerance: Double, reverse: Bool = false) {
            var pts = path.flattened(tolerance: tolerance)
            guard pts.count >= 2 else { return nil }
            if reverse { pts.reverse() }
            self.init(points: pts, isClosed: path.isClosed)
        }

        init?(points rawPoints: [Vec2], isClosed: Bool) {
            var pts = rawPoints
            guard pts.count >= 2 else { return nil }
            if isClosed, let first = pts.first, let last = pts.last, first.distance(to: last) > 1e-9 {
                pts.append(first)
            }
            var cum = [Double](repeating: 0, count: pts.count)
            var total = 0.0
            for i in 1..<pts.count {
                let d = pts[i - 1].distance(to: pts[i])
                guard d.isFinite else { return nil }
                total += d
                cum[i] = total
            }
            guard total > 1e-9, total.isFinite else { return nil }
            self.points = pts
            self.cumulative = cum
            self.totalLength = total
            self.isClosed = isClosed
        }

        /// Rotates a closed rail so its start vertex is the vertex closest to `target`.
        func alignedStart(nearestTo target: Vec2) -> SampledRail {
            guard isClosed, points.count > 2 else { return self }
            let open = Array(points.dropLast())
            var bestIdx = 0
            var bestD2 = Double.infinity
            for (i, p) in open.enumerated() {
                let dx = p.x - target.x, dy = p.y - target.y
                let d2 = dx * dx + dy * dy
                if d2 < bestD2 { bestD2 = d2; bestIdx = i }
            }
            guard bestIdx != 0 else { return self }
            let rotated = Array(open[bestIdx...]) + Array(open[..<bestIdx])
            return SampledRail(points: rotated, isClosed: true) ?? self
        }

        func point(atFraction u: Double) -> Vec2 {
            let target = min(1.0, max(0.0, u)) * totalLength
            var lo = 0, hi = cumulative.count - 1
            while lo + 1 < hi {
                let mid = (lo + hi) >> 1
                if cumulative[mid] <= target { lo = mid } else { hi = mid }
            }
            let segLen = cumulative[hi] - cumulative[lo]
            if segLen <= 1e-12 { return points[lo] }
            let t = (target - cumulative[lo]) / segLen
            return points[lo].lerp(to: points[hi], t)
        }
    }
}
