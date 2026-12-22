import CADCore
import Foundation

/// Rotationally symmetric cutter shape: `height(r)` is how far the cutting surface sits above
/// the tool tip at radial distance `r` (0 at the tip).
public struct CutterProfile: Hashable, Sendable {
    public enum Shape: Hashable, Sendable {
        case flat
        case ball
        /// Included angle in degrees, flat tip diameter.
        case vee(angle: Double, tipDiameter: Double)
        /// Bull nose, tapered ball nose or form tool (toolpaths-2d addition).
        case shaped(CutterShape)
    }

    public var shape: Shape
    public var radius: Double

    public init(shape: Shape, radius: Double) { self.shape = shape; self.radius = radius }

    /// Profile matching a library tool (end mills/drills are flat, engraving bits are V).
    public init(tool: Tool) {
        if let s = tool.effectiveShape { self.init(shape: .shaped(s), radius: tool.radius); return }
        switch tool.kind {
        case .endMill, .drill: self.init(shape: .flat, radius: tool.radius)
        case .ballNose: self.init(shape: .ball, radius: tool.radius)
        case .vBit, .engraving:
            // A tool without a usable angle is flat, as `Tool.heightAboveTip` (the one definition of a cutter's
            // shape, which the simulation uses) takes it; guessing a cone here made the plan disagree with the preview.
            if let angle = tool.angle, angle > 0, angle < 180 {
                self.init(shape: .vee(angle: angle, tipDiameter: tool.tipDiameter), radius: tool.radius)
            } else {
                self.init(shape: .flat, radius: tool.radius)
            }
        }
    }

    /// Height of the cutting surface above the tip at radial distance `r` (`r` ≤ radius).
    public func height(at r: Double) -> Double {
        switch shape {
        case .flat: return 0
        case .ball:
            let q = radius * radius - r * r
            return radius - (q > 0 ? q.squareRoot() : 0)
        case .vee(let angle, let tip):
            let half = min(max(angle, 1), 179) / 2 * .pi / 180
            return max(0, r - tip / 2) / tan(half)
        case .shaped(let s):
            return s.heightAboveTip(atRadius: min(r, radius), toolRadius: radius) ?? 0
        }
    }
}

/// Drop-cutter over a `ReliefHeightmap`: the deepest tip depth at an XY position such that the
/// cutter does not dip below any heightmap sample under it.
///
/// Uses a precomputed 4×4 tile-minimum pyramid and sqrt-free algebraic lower-bound tests so
/// tiles and cells that cannot improve on the current best depth are pruned in 1-2 multiplies.
/// Output is mathematically identical to scanning every cell.
public struct DropCutter: Sendable {
    public let map: ReliefHeightmap
    public let cutter: CutterProfile

    private static let tileShift = 2
    private static let tileSize = 1 << tileShift // 4

    private let tileCols: Int
    private let tileRows: Int
    private let tileMins: [Double]

    private enum FastCutter: Sendable {
        case flat
        case ball(r: Double, r2: Double)
        case vee(tipHalf: Double, tanHalf: Double, invTanHalf: Double)
        case bullNose(flat: Double, corner: Double, corner2: Double)
        case taperedBall(tip: Double, tip2: Double, rt: Double, coneBase: Double, invTan: Double)
        case form(points: [FormToolPoint])

        init(profile: CutterProfile) {
            let r = profile.radius
            switch profile.shape {
            case .flat:
                self = .flat
            case .ball:
                self = .ball(r: r, r2: r * r)
            case .vee(let angle, let tip):
                let half = min(max(angle, 1), 179) / 2 * .pi / 180
                let th = tan(half)
                self = .vee(tipHalf: tip * 0.5, tanHalf: th, invTanHalf: 1.0 / th)
            case .shaped(let s):
                switch s {
                case .bullNose(let c0):
                    let c = min(max(c0, 0), r)
                    self = .bullNose(flat: r - c, corner: c, corner2: c * c)
                case .taperedBallNose(let tip0, let half0):
                    let tip = min(max(tip0, 0), r)
                    let a = min(max(half0, 0.01), 89.99) * .pi / 180
                    self = .taperedBall(tip: tip, tip2: tip * tip, rt: tip * cos(a),
                                        coneBase: tip - tip * sin(a), invTan: 1.0 / tan(a))
                case .form(let raw):
                    var p = raw.filter { $0.height.isFinite && $0.radius.isFinite }
                        .map { FormToolPoint(height: max(0, $0.height), radius: max(0, $0.radius)) }
                        .sorted { $0.height < $1.height }
                    if let first = p.first, first.height > 0 {
                        p.insert(FormToolPoint(height: 0, radius: first.radius), at: 0)
                    }
                    self = .form(points: p)
                }
            }
        }

        /// True when `minDepth + height(sqrt(q)) >= best`, tested without `sqrt` for common shapes.
        @inline(__always)
        func cannotImprove(minDepth: Double, dist2 q: Double, best: Double) -> Bool {
            let gap = best - minDepth
            if gap <= 0 { return true }
            switch self {
            case .flat:
                return false
            case .ball(let r, _):
                // r - sqrt(r^2 - q) >= gap  <=>  gap < r && q >= gap * (2*r - gap)
                return gap < r && q >= gap * (2.0 * r - gap)
            case .vee(let tipHalf, let tanHalf, _):
                let maxR = tipHalf + gap * tanHalf
                return q >= maxR * maxR
            default:
                return minDepth + heightAtSq(q) >= best
            }
        }

        /// Height at squared radial distance `q = r^2` (`q <= radius^2`).
        @inline(__always)
        func heightAtSq(_ q: Double) -> Double {
            switch self {
            case .flat:
                return 0
            case .ball(let r, let r2):
                let rem = r2 - q
                return r - (rem > 0 ? rem.squareRoot() : 0)
            case .vee(let tipHalf, _, let invTanHalf):
                let r = q.squareRoot()
                return r <= tipHalf ? 0 : (r - tipHalf) * invTanHalf
            case .bullNose(let flat, let corner, let corner2):
                let r = q.squareRoot()
                guard r > flat else { return 0 }
                let u = min(r - flat, corner)
                let rem = corner2 - u * u
                return corner - (rem > 0 ? rem.squareRoot() : 0)
            case .taperedBall(let tip, let tip2, let rt, let coneBase, let invTan):
                let r = q.squareRoot()
                if r <= rt {
                    let rem = tip2 - q
                    return tip - (rem > 0 ? rem.squareRoot() : 0)
                }
                return coneBase + (r - rt) * invTan
            case .form(let pts):
                let r = q.squareRoot()
                guard let first = pts.first else { return 0 }
                if r <= first.radius { return 0 }
                for k in 1..<pts.count {
                    let b = pts[k]
                    if b.radius >= r {
                        let a = pts[k - 1]
                        guard a.radius < r else { return a.height }
                        let t = (r - a.radius) / (b.radius - a.radius)
                        return a.height + t * (b.height - a.height)
                    }
                }
                return pts.last?.height ?? 0
            }
        }
    }

    private let fast: FastCutter

    public init(map: ReliefHeightmap, cutter: CutterProfile) {
        self.map = map
        self.cutter = cutter
        self.fast = FastCutter(profile: cutter)
        let cols = map.columns, rows = map.rows
        let tCols = (cols + Self.tileSize - 1) >> Self.tileShift
        let tRows = (rows + Self.tileSize - 1) >> Self.tileShift
        self.tileCols = tCols
        self.tileRows = tRows
        var mins = [Double](repeating: Double.infinity, count: tCols * tRows)
        map.depths.withUnsafeBufferPointer { src in
            mins.withUnsafeMutableBufferPointer { dst in
                for tj in 0..<tRows {
                    let j0 = tj << Self.tileShift
                    let j1 = min(rows, j0 + Self.tileSize)
                    let tRow = tj * tCols
                    for ti in 0..<tCols {
                        let i0 = ti << Self.tileShift
                        let i1 = min(cols, i0 + Self.tileSize)
                        var m = Double.infinity
                        for j in j0..<j1 {
                            let row = j * cols
                            for i in i0..<i1 {
                                let v = src[row + i]
                                if v < m { m = v }
                            }
                        }
                        dst[tRow + ti] = m
                    }
                }
            }
        }
        self.tileMins = mins
    }

    /// Tip depth (below the material top) at material-frame `p`. Every cell square the cutter
    /// overlaps is honoured at its point nearest the tool axis (where the cutter is lowest), so
    /// together with the heightmap's per-square minimum the result never gouges the mesh.
    /// Cells outside the map do not constrain the cutter; with none under it the result is
    /// `map.baseDepth`.
    public func depth(at p: Vec2) -> Double {
        let r = cutter.radius
        let cs = map.cellSize
        let half = cs * 0.5
        let invCS = 1.0 / cs
        let cols = map.columns
        let rows = map.rows
        let ox = map.origin.x
        let oy = map.origin.y
        let i0 = max(0, Int(ceil((p.x - r - half - ox) / cs)))
        let i1 = min(cols - 1, Int(floor((p.x + r + half - ox) / cs)))
        let j0 = max(0, Int(ceil((p.y - r - half - oy) / cs)))
        let j1 = min(rows - 1, Int(floor((p.y + r + half - oy) / cs)))
        guard i0 <= i1, j0 <= j1 else { return map.baseDepth }

        let r2 = r * r
        let fast = self.fast
        let tCols = self.tileCols
        var best = Double.infinity

        return map.depths.withUnsafeBufferPointer { d in
            tileMins.withUnsafeBufferPointer { tMins in
                // Seed `best` immediately from the cell directly under the tool axis (r = 0, h = 0).
                let ci = min(max(Int(((p.x - ox) * invCS).rounded()), i0), i1)
                let cj = min(max(Int(((p.y - oy) * invCS).rounded()), j0), j1)
                do {
                    let cdx = max(0.0, abs(ox + Double(ci) * cs - p.x) - half)
                    let cdy = max(0.0, abs(oy + Double(cj) * cs - p.y) - half)
                    let cq = cdx * cdx + cdy * cdy
                    if cq <= r2 {
                        best = d[cj * cols + ci] + fast.heightAtSq(cq)
                    }
                }

                let ti0 = i0 >> Self.tileShift
                let ti1 = i1 >> Self.tileShift
                let tj0 = j0 >> Self.tileShift
                let tj1 = j1 >> Self.tileShift

                @inline(__always)
                func evalTile(_ ti: Int, _ tj: Int) {
                    let tMin = tMins[tj * tCols + ti]
                    if tMin >= best { return }

                    let cellI0 = max(i0, ti << Self.tileShift)
                    let cellI1 = min(i1, ((ti + 1) << Self.tileShift) - 1)
                    let cellJ0 = max(j0, tj << Self.tileShift)
                    let cellJ1 = min(j1, ((tj + 1) << Self.tileShift) - 1)

                    let tx0 = ox + Double(cellI0) * cs - half
                    let tx1 = ox + Double(cellI1) * cs + half
                    let ty0 = oy + Double(cellJ0) * cs - half
                    let ty1 = oy + Double(cellJ1) * cs + half
                    let tdx = p.x < tx0 ? (tx0 - p.x) : (p.x > tx1 ? (p.x - tx1) : 0.0)
                    let tdy = p.y < ty0 ? (ty0 - p.y) : (p.y > ty1 ? (p.y - ty1) : 0.0)
                    let tq = tdx * tdx + tdy * tdy
                    if tq > r2 || fast.cannotImprove(minDepth: tMin, dist2: tq, best: best) { return }

                    switch fast {
                    case .flat:
                        for j in cellJ0...cellJ1 {
                            let dy = max(0.0, abs(oy + Double(j) * cs - p.y) - half)
                            let dy2 = dy * dy
                            if dy2 > r2 { continue }
                            let row = j * cols
                            for i in cellI0...cellI1 {
                                let v = d[row + i]
                                if v >= best { continue }
                                let dx = max(0.0, abs(ox + Double(i) * cs - p.x) - half)
                                if dx * dx + dy2 <= r2 { best = v }
                            }
                        }
                    case .ball(let br, let br2):
                        let twoR = 2.0 * br
                        for j in cellJ0...cellJ1 {
                            let dy = max(0.0, abs(oy + Double(j) * cs - p.y) - half)
                            let dy2 = dy * dy
                            if dy2 > r2 { continue }
                            let rowGap = best - tMin
                            if rowGap <= 0 || (rowGap < br && dy2 >= rowGap * (twoR - rowGap)) { continue }
                            let row = j * cols
                            for i in cellI0...cellI1 {
                                let dx = max(0.0, abs(ox + Double(i) * cs - p.x) - half)
                                let q = dx * dx + dy2
                                if q > r2 { continue }
                                let rem = br2 - q
                                let cand = d[row + i] + (br - (rem > 0 ? rem.squareRoot() : 0))
                                if cand < best { best = cand }
                            }
                        }
                    case .vee(let tipHalf, let tanHalf, let invTanHalf):
                        for j in cellJ0...cellJ1 {
                            let dy = max(0.0, abs(oy + Double(j) * cs - p.y) - half)
                            let dy2 = dy * dy
                            if dy2 > r2 { continue }
                            let rowGap = best - tMin
                            if rowGap <= 0 { continue }
                            let rowMaxR = tipHalf + rowGap * tanHalf
                            if dy2 >= rowMaxR * rowMaxR { continue }
                            let row = j * cols
                            for i in cellI0...cellI1 {
                                let dx = max(0.0, abs(ox + Double(i) * cs - p.x) - half)
                                let q = dx * dx + dy2
                                if q > r2 { continue }
                                let rr = q.squareRoot()
                                let h = rr <= tipHalf ? 0.0 : (rr - tipHalf) * invTanHalf
                                let cand = d[row + i] + h
                                if cand < best { best = cand }
                            }
                        }
                    default:
                        for j in cellJ0...cellJ1 {
                            let dy = max(0.0, abs(oy + Double(j) * cs - p.y) - half)
                            let dy2 = dy * dy
                            if dy2 > r2 { continue }
                            let row = j * cols
                            for i in cellI0...cellI1 {
                                let dv = d[row + i]
                                if dv >= best { continue }
                                let dx = max(0.0, abs(ox + Double(i) * cs - p.x) - half)
                                let q = dx * dx + dy2
                                if q > r2 { continue }
                                let cand = dv + fast.heightAtSq(q)
                                if cand < best { best = cand }
                            }
                        }
                    }
                }

                // Evaluate the centre tile first, then its immediate 3x3 ring, then outer tiles.
                let cti = ci >> Self.tileShift
                let ctj = cj >> Self.tileShift
                evalTile(cti, ctj)
                let nearI0 = max(ti0, cti - 1), nearI1 = min(ti1, cti + 1)
                let nearJ0 = max(tj0, ctj - 1), nearJ1 = min(tj1, ctj + 1)
                for tj in nearJ0...nearJ1 {
                    for ti in nearI0...nearI1 {
                        if ti == cti && tj == ctj { continue }
                        evalTile(ti, tj)
                    }
                }
                for tj in tj0...tj1 {
                    for ti in ti0...ti1 {
                        if ti >= nearI0 && ti <= nearI1 && tj >= nearJ0 && tj <= nearJ1 { continue }
                        evalTile(ti, tj)
                    }
                }
                return best.isFinite ? best : map.baseDepth
            }
        }
    }
}
