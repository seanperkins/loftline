import CADCore
import Foundation

/// Simulates material removal of toolpaths into a `Heightfield`. Owned by the preview workstream.
///
/// Each straight motion segment is swept with the tool profile: for every cell near the
/// segment, the tool axis is placed at the closest point of the segment (in XY) and the cell is
/// lowered to the cutting surface there. Segments that change Z are subdivided so each piece
/// descends at most about one cell size, which keeps ramps and helices accurate.
/// Cut depth is clamped to the material thickness (through-cuts).
public struct MaterialSimulator: Sendable {
    public var heightfield: Heightfield
    public var coords: MachineCoordinates

    public init(job: JobSetup, cellSize: Double) {
        coords = MachineCoordinates(job: job)
        heightfield = Heightfield(width: job.width, height: job.height, cellSize: cellSize)
    }

    /// Precomputed cutter parameters avoiding per-cell trig or allocations in the inner loop.
    enum FastShape: Sendable {
        case flat(r: Float, r2: Float)
        case ball(r: Float, r2: Float)
        case vee(r: Float, r2: Float, tipR: Float, invTanHalf: Float)
        case bullNose(r: Float, r2: Float, flat: Float, corner: Float, corner2: Float)
        case taperedBall(r: Float, r2: Float, tip: Float, tip2: Float, rt: Float, coneBase: Float, invTan: Float)
        case form(r: Float, r2: Float, points: [FormToolPoint])

        init(_ shape: ToolShape) {
            let rD = shape.radius
            let r = Float(rD), r2 = Float(rD * rD)
            switch shape {
            case .flat:
                self = .flat(r: r, r2: r2)
            case .ball:
                self = .ball(r: r, r2: r2)
            case .vee(_, let tip, let half):
                self = .vee(r: r, r2: r2, tipR: Float(tip), invTanHalf: Float(1.0 / tan(half)))
            case .shaped(_, let cs):
                switch cs {
                case .bullNose(let c0):
                    let c = min(max(c0, 0), rD)
                    self = .bullNose(r: r, r2: r2, flat: Float(rD - c), corner: Float(c), corner2: Float(c * c))
                case .taperedBallNose(let tip0, let half0):
                    let tip = min(max(tip0, 0), rD)
                    let a = min(max(half0, 0.01), 89.99) * .pi / 180
                    self = .taperedBall(r: r, r2: r2, tip: Float(tip), tip2: Float(tip * tip),
                                        rt: Float(tip * cos(a)), coneBase: Float(tip - tip * sin(a)),
                                        invTan: Float(1.0 / tan(a)))
                case .form(let raw):
                    var p = raw.filter { $0.height.isFinite && $0.radius.isFinite }
                        .map { FormToolPoint(height: max(0, $0.height), radius: max(0, $0.radius)) }
                        .sorted { $0.height < $1.height }
                    if let first = p.first, first.height > 0 {
                        p.insert(FormToolPoint(height: 0, radius: first.radius), at: 0)
                    }
                    self = .form(r: r, r2: r2, points: p)
                }
            }
        }

        @inline(__always)
        var radiusDouble: Double {
            switch self {
            case .flat(let r, _), .ball(let r, _), .vee(let r, _, _, _),
                 .bullNose(let r, _, _, _, _), .taperedBall(let r, _, _, _, _, _, _), .form(let r, _, _):
                return Double(r)
            }
        }

        @inline(__always)
        func heightAboveTip(dist2: Float) -> Float {
            switch self {
            case .flat:
                return 0
            case .ball(let r, let r2):
                let rem = r2 - dist2
                return r - (rem > 0 ? rem.squareRoot() : 0)
            case .vee(_, _, let tipR, let invTanHalf):
                let d = dist2.squareRoot()
                return d <= tipR ? 0 : (d - tipR) * invTanHalf
            case .bullNose(_, _, let flat, let corner, let corner2):
                let d = dist2.squareRoot()
                guard d > flat else { return 0 }
                let u = min(d - flat, corner)
                let rem = corner2 - u * u
                return corner - (rem > 0 ? rem.squareRoot() : 0)
            case .taperedBall(_, _, let tip, let tip2, let rt, let coneBase, let invTan):
                let d = dist2.squareRoot()
                if d <= rt {
                    let rem = tip2 - dist2
                    return tip - (rem > 0 ? rem.squareRoot() : 0)
                }
                return coneBase + (d - rt) * invTan
            case .form(_, _, let pts):
                let d = Double(dist2.squareRoot())
                guard let first = pts.first else { return 0 }
                if d <= first.radius { return 0 }
                for k in 1..<pts.count {
                    let b = pts[k]
                    if b.radius >= d {
                        let a = pts[k - 1]
                        guard a.radius < d else { return Float(a.height) }
                        let t = (d - a.radius) / (b.radius - a.radius)
                        return Float(a.height + t * (b.height - a.height))
                    }
                }
                return Float(pts.last?.height ?? 0)
            }
        }
    }

    struct PreparedPiece: Sendable {
        let p0x: Float, p0y: Float, d0: Float
        let dx: Float, dy: Float, dd: Float
        let len2: Float, invLen2: Float
        let minX: Float, maxX: Float
        let i0: Int, i1: Int, j0: Int, j1: Int
        let shapeIndex: Int
    }

    /// Carves every move of `toolpath` with its tool.
    public mutating func apply(_ toolpath: Toolpath) {
        let shape = ToolShape(tool: toolpath.tool)
        let segs = MotionPath.segments(of: toolpath.moves, arcTolerance: arcTolerance)
        _ = applyBatch(segments: segs, shape: shape)
    }

    /// Chord tolerance used when flattening arcs (half a cell).
    public var arcTolerance: Double { max(heightfield.cellSize / 2, 1e-4) }

    /// Carves one machine-coordinate segment; `fraction` < 1 carves only its first part
    /// (used to show a move in progress).
    public mutating func apply(_ segment: MotionSegment, shape: ToolShape, fraction: Double = 1) {
        _ = applyTrackingDirty(segment, shape: shape, fraction: fraction)
    }

    /// Carves one machine-coordinate segment and returns the cell bounding box touched, if any.
    @discardableResult
    mutating func applyTrackingDirty(_ segment: MotionSegment, shape: ToolShape,
                                     fraction: Double = 1) -> Heightfield.CellRect? {
        let f = min(max(fraction, 0), 1)
        let a = coords.material(fromMachine: segment.start)
        let endMachine = f < 1 ? segment.point(at: f) : segment.end
        let b = coords.material(fromMachine: endMachine)
        return carveTrackingDirty(from: a.xy, depth: a.depth, to: b.xy, depth: b.depth, shape: FastShape(shape))
    }

    /// Carves a batch of segments with a single tool shape, using horizontal row-band parallelism
    /// when there are enough cutting pieces to saturate multiple cores.
    @discardableResult
    mutating func applyBatch(segments: [MotionSegment], shape: ToolShape) -> Heightfield.CellRect? {
        guard !segments.isEmpty else { return nil }
        let fastShapes = [FastShape(shape)]
        let cs = heightfield.cellSize
        let cols = heightfield.columns, rows = heightfield.rows
        var pieces: [PreparedPiece] = []
        pieces.reserveCapacity(segments.count)
        var dirty: Heightfield.CellRect?

        for seg in segments {
            let a = coords.material(fromMachine: seg.start)
            let b = coords.material(fromMachine: seg.end)
            Self.appendPieces(from: a.xy, d0: a.depth, to: b.xy, d1: b.depth,
                              shape: fastShapes[0], shapeIndex: 0,
                              cs: cs, cols: cols, rows: rows, into: &pieces, dirty: &dirty)
        }
        guard !pieces.isEmpty else { return nil }
        executePieces(pieces, shapes: fastShapes)
        return dirty
    }

    /// Carves a slice of `SimulationTimeline.Step`s in parallel across horizontal row bands.
    @discardableResult
    mutating func applySteps(_ steps: ArraySlice<SimulationTimeline.Step>,
                             shapes: [ToolShape]) -> Heightfield.CellRect? {
        guard !steps.isEmpty else { return nil }
        let fastShapes = shapes.map(FastShape.init)
        let cs = heightfield.cellSize
        let cols = heightfield.columns, rows = heightfield.rows
        var pieces: [PreparedPiece] = []
        pieces.reserveCapacity(steps.count)
        var dirty: Heightfield.CellRect?

        for step in steps {
            let a = coords.material(fromMachine: step.segment.start)
            let b = coords.material(fromMachine: step.segment.end)
            let si = step.toolpathIndex
            Self.appendPieces(from: a.xy, d0: a.depth, to: b.xy, d1: b.depth,
                              shape: fastShapes[si], shapeIndex: si,
                              cs: cs, cols: cols, rows: rows, into: &pieces, dirty: &dirty)
        }
        guard !pieces.isEmpty else { return nil }
        executePieces(pieces, shapes: fastShapes)
        return dirty
    }

    /// Carves a straight sweep in the material frame (depths below the material top).
    public mutating func carve(from p0: Vec2, depth d0: Double, to p1: Vec2, depth d1: Double,
                               shape: ToolShape) {
        _ = carveTrackingDirty(from: p0, depth: d0, to: p1, depth: d1, shape: FastShape(shape))
    }

    @discardableResult
    private mutating func carveTrackingDirty(from p0: Vec2, depth d0: Double, to p1: Vec2, depth d1: Double,
                                             shape: FastShape) -> Heightfield.CellRect? {
        guard max(d0, d1) > 0 else { return nil }
        let cs = heightfield.cellSize
        let cols = heightfield.columns, rows = heightfield.rows
        var pieces: [PreparedPiece] = []
        var dirty: Heightfield.CellRect?
        Self.appendPieces(from: p0, d0: d0, to: p1, d1: d1,
                          shape: shape, shapeIndex: 0,
                          cs: cs, cols: cols, rows: rows, into: &pieces, dirty: &dirty)
        guard !pieces.isEmpty else { return nil }
        let thickness = Float(coords.job.thickness)
        let csF = Float(cs)
        let invCSF = Float(1.0 / cs)
        heightfield.depths.withUnsafeMutableBufferPointer { buf in
            let ptr = buf.baseAddress!
            for pc in pieces {
                Self.carvePiece(pc, shape: shape, jStart: pc.j0, jEnd: pc.j1,
                                cs: csF, invCS: invCSF, columns: cols, thickness: thickness, ptr: ptr)
            }
        }
        return dirty
    }

    private static func appendPieces(from p0: Vec2, d0: Double, to p1: Vec2, d1: Double,
                                     shape: FastShape, shapeIndex: Int,
                                     cs: Double, cols: Int, rows: Int,
                                     into out: inout [PreparedPiece], dirty: inout Heightfield.CellRect?) {
        guard max(d0, d1) > 0 else { return }
        let r = shape.radiusDouble
        // With exact per-row capsule X-span clipping, constant-Z segments need no XY subdivision.
        // Ramping segments still subdivide so each piece descends at most one cell size.
        let dz = abs(d1 - d0)
        let n = dz > 1e-12 ? max(1, min(100_000, Int(ceil(dz / cs)))) : 1
        let invCS = 1.0 / cs

        var prevP = p0, prevD = d0
        for k in 1...n {
            let t = Double(k) / Double(n)
            let p = k == n ? p1 : p0.lerp(to: p1, t)
            let d = k == n ? d1 : d0 + (d1 - d0) * t
            if max(prevD, d) > 0 {
                let minX = min(prevP.x, p.x) - r, maxX = max(prevP.x, p.x) + r
                let minY = min(prevP.y, p.y) - r, maxY = max(prevP.y, p.y) + r
                let i0 = max(0, Int(floor(minX * invCS - 0.5)))
                let i1 = min(cols - 1, Int(ceil(maxX * invCS - 0.5)))
                let j0 = max(0, Int(floor(minY * invCS - 0.5)))
                let j1 = min(rows - 1, Int(ceil(maxY * invCS - 0.5)))
                if i0 <= i1 && j0 <= j1 {
                    let dx = Float(p.x - prevP.x)
                    let dy = Float(p.y - prevP.y)
                    let len2 = dx * dx + dy * dy
                    let invLen2 = len2 > 1e-24 ? 1.0 / len2 : 0.0
                    out.append(PreparedPiece(
                        p0x: Float(prevP.x), p0y: Float(prevP.y), d0: Float(prevD),
                        dx: dx, dy: dy, dd: Float(d - prevD),
                        len2: len2, invLen2: invLen2,
                        minX: Float(minX), maxX: Float(maxX),
                        i0: i0, i1: i1, j0: j0, j1: j1, shapeIndex: shapeIndex
                    ))
                    let rect = Heightfield.CellRect(minI: i0, maxI: i1, minJ: j0, maxJ: j1)
                    if dirty == nil { dirty = rect } else { dirty!.formUnion(rect) }
                }
            }
            prevP = p; prevD = d
        }
    }

    private mutating func executePieces(_ pieces: [PreparedPiece], shapes: [FastShape]) {
        let cols = heightfield.columns
        let csF = Float(heightfield.cellSize)
        let invCSF = Float(1.0 / heightfield.cellSize)
        let thickness = Float(coords.job.thickness)

        // Partition the ACTIVE Y span of this batch (not the full stock height) into disjoint
        // horizontal bands so localized batches (like one raster slice or one pocket) still
        // saturate every CPU core with zero lock contention or merging.
        var activeJ0 = Int.max, activeJ1 = Int.min
        for pc in pieces {
            if pc.j0 < activeJ0 { activeJ0 = pc.j0 }
            if pc.j1 > activeJ1 { activeJ1 = pc.j1 }
        }
        guard activeJ0 <= activeJ1 else { return }
        let activeRows = activeJ1 - activeJ0 + 1

        let bandCount = (pieces.count >= 24 && activeRows >= 16) ? min(16, max(1, activeRows / 8)) : 1
        if bandCount == 1 {
            heightfield.depths.withUnsafeMutableBufferPointer { buf in
                let ptr = buf.baseAddress!
                for pc in pieces {
                    Self.carvePiece(pc, shape: shapes[pc.shapeIndex], jStart: pc.j0, jEnd: pc.j1,
                                    cs: csF, invCS: invCSF, columns: cols, thickness: thickness, ptr: ptr)
                }
            }
            return
        }

        let rowsPerBand = (activeRows + bandCount - 1) / bandCount
        var bins = [[Int]](repeating: [], count: bandCount)
        for idx in pieces.indices {
            let pc = pieces[idx]
            let b0 = (pc.j0 - activeJ0) / rowsPerBand
            let b1 = min(bandCount - 1, (pc.j1 - activeJ0) / rowsPerBand)
            for b in b0...b1 { bins[b].append(idx) }
        }
        let immutableBins = bins
        let baseJ = activeJ0
        let maxJ = activeJ1
        heightfield.depths.withUnsafeMutableBufferPointer { buf in
            let ptr = SendableMutablePointer(buf.baseAddress!)
            parallelFor(bandCount) { band in
                let bandJ0 = baseJ + band * rowsPerBand
                let bandJ1 = min(maxJ, bandJ0 + rowsPerBand - 1)
                guard bandJ0 <= bandJ1 else { return }
                let rawPtr = ptr.pointer
                for idx in immutableBins[band] {
                    let pc = pieces[idx]
                    let r0 = max(bandJ0, pc.j0)
                    let r1 = min(bandJ1, pc.j1)
                    Self.carvePiece(pc, shape: shapes[pc.shapeIndex], jStart: r0, jEnd: r1,
                                    cs: csF, invCS: invCSF, columns: cols, thickness: thickness, ptr: rawPtr)
                }
            }
        }
    }

    @inline(__always)
    private static func rowISpan(pc: PreparedPiece, cy: Float, r: Float, invCS: Float) -> (Int, Int) {
        let absDY = abs(pc.dy)
        if absDY <= 1e-6 {
            let dy0 = abs(cy - pc.p0y)
            if dy0 > r { return (1, 0) }
            let dxSpan = (r * r - dy0 * dy0).squareRoot()
            let xLo = min(pc.p0x, pc.p0x + pc.dx) - dxSpan
            let xHi = max(pc.p0x, pc.p0x + pc.dx) + dxSpan
            let i0 = max(pc.i0, Int(floor(xLo * invCS - 0.5)))
            let i1 = min(pc.i1, Int(ceil(xHi * invCS - 0.5)))
            return (i0, i1)
        }
        let invDY = 1.0 / pc.dy
        let tA = (cy - r - pc.p0y) * invDY
        let tB = (cy + r - pc.p0y) * invDY
        let tLo = max(Float(0), min(tA, tB))
        let tHi = min(Float(1), max(tA, tB))
        if tLo > tHi { return (1, 0) }
        let xA = pc.p0x + pc.dx * tLo
        let xB = pc.p0x + pc.dx * tHi
        let xLo = min(xA, xB) - r
        let xHi = max(xA, xB) + r
        let i0 = max(pc.i0, Int(floor(xLo * invCS - 0.5)))
        let i1 = min(pc.i1, Int(ceil(xHi * invCS - 0.5)))
        return (i0, i1)
    }

    private static func carvePiece(_ pc: PreparedPiece, shape: FastShape,
                                   jStart: Int, jEnd: Int,
                                   cs: Float, invCS: Float, columns: Int, thickness: Float,
                                   ptr: UnsafeMutablePointer<Float>) {
        let p0x = pc.p0x, p0y = pc.p0y, d0 = pc.d0
        let dx = pc.dx, dy = pc.dy, dd = pc.dd
        let hasLen = pc.len2 > 1e-24
        let invLen2 = pc.invLen2
        let maxD = max(d0, d0 + dd)

        let p0xV = SIMD4<Float>(repeating: p0x)
        let dxV = SIMD4<Float>(repeating: dx)
        let ddV = SIMD4<Float>(repeating: dd)
        let d0V = SIMD4<Float>(repeating: d0)
        let invLen2V = SIMD4<Float>(repeating: invLen2)
        let zeroV = SIMD4<Float>(repeating: 0)
        let oneV = SIMD4<Float>(repeating: 1)
        let thickV = SIMD4<Float>(repeating: thickness)
        let stepOffset = SIMD4<Float>(0, cs, 2 * cs, 3 * cs)
        let step4 = SIMD4<Float>(repeating: 4 * cs)

        switch shape {
        case .flat(let r, let r2):
            let r2V = SIMD4<Float>(repeating: r2)
            let flatTip = min(maxD, thickness)
            let flatTipV = SIMD4<Float>(repeating: flatTip)
            let constantZ = abs(dd) <= 1e-7
            for j in jStart...jEnd {
                let cy = (Float(j) + 0.5) * cs
                let (ri0, ri1) = rowISpan(pc: pc, cy: cy, r: r, invCS: invCS)
                guard ri0 <= ri1 else { continue }
                let rowBase = j * columns
                let cym = cy - p0y
                let cymDy = cym * dy
                let cymV = SIMD4<Float>(repeating: cym)
                let cymDyV = SIMD4<Float>(repeating: cymDy)
                let dyV = SIMD4<Float>(repeating: dy)

                var i = ri0
                var cxV = SIMD4<Float>(repeating: (Float(i) + 0.5) * cs) + stepOffset
                let iVecEnd = ri1 - 2
                while i < iVecEnd {
                    let tV: SIMD4<Float>
                    let dist2V: SIMD4<Float>
                    if hasLen {
                        let rawT = ((cxV - p0xV) * dxV + cymDyV) * invLen2V
                        tV = pointwiseMin(pointwiseMax(rawT, zeroV), oneV)
                        let qx = p0xV + dxV * tV - cxV
                        let qy = dyV * tV - cymV
                        dist2V = qx * qx + qy * qy
                    } else {
                        tV = zeroV
                        let qx = p0xV - cxV
                        dist2V = qx * qx + cymV * cymV
                    }
                    let mask = dist2V .<= r2V
                    if any(mask) {
                        let cutV = (constantZ || !hasLen) ? flatTipV : pointwiseMin(d0V + ddV * tV, thickV)
                        let k = rowBase + i
                        let cur = SIMD4<Float>(ptr[k], ptr[k + 1], ptr[k + 2], ptr[k + 3])
                        let upd = cur.replacing(with: pointwiseMax(cur, cutV), where: mask .& (cutV .> zeroV))
                        ptr[k] = upd[0]; ptr[k + 1] = upd[1]; ptr[k + 2] = upd[2]; ptr[k + 3] = upd[3]
                    }
                    i += 4
                    cxV += step4
                }
                while i <= ri1 {
                    let cx = (Float(i) + 0.5) * cs
                    var t: Float = 0
                    let dist2: Float
                    if hasLen {
                        t = min(max(((cx - p0x) * dx + cymDy) * invLen2, 0), 1)
                        let qx = p0x + dx * t - cx
                        let qy = dy * t - cym
                        dist2 = qx * qx + qy * qy
                    } else {
                        let qx = p0x - cx
                        dist2 = qx * qx + cym * cym
                    }
                    if dist2 <= r2 {
                        let cut = min(hasLen ? d0 + dd * t : maxD, thickness)
                        let idx = rowBase + i
                        if cut > ptr[idx] { ptr[idx] = cut }
                    }
                    i += 1
                }
            }

        case .ball(let r, let r2):
            let rV = SIMD4<Float>(repeating: r)
            let r2V = SIMD4<Float>(repeating: r2)
            for j in jStart...jEnd {
                let cy = (Float(j) + 0.5) * cs
                let (ri0, ri1) = rowISpan(pc: pc, cy: cy, r: r, invCS: invCS)
                guard ri0 <= ri1 else { continue }
                let rowBase = j * columns
                let cym = cy - p0y
                let cymDy = cym * dy
                let cymV = SIMD4<Float>(repeating: cym)
                let cymDyV = SIMD4<Float>(repeating: cymDy)
                let dyV = SIMD4<Float>(repeating: dy)

                var i = ri0
                var cxV = SIMD4<Float>(repeating: (Float(i) + 0.5) * cs) + stepOffset
                let iVecEnd = ri1 - 2
                while i < iVecEnd {
                    let tV: SIMD4<Float>
                    let dist2V: SIMD4<Float>
                    if hasLen {
                        let rawT = ((cxV - p0xV) * dxV + cymDyV) * invLen2V
                        tV = pointwiseMin(pointwiseMax(rawT, zeroV), oneV)
                        let qx = p0xV + dxV * tV - cxV
                        let qy = dyV * tV - cymV
                        dist2V = qx * qx + qy * qy
                    } else {
                        tV = zeroV
                        let qx = p0xV - cxV
                        dist2V = qx * qx + cymV * cymV
                    }
                    let mask = dist2V .<= r2V
                    if any(mask) {
                        let rem = pointwiseMax(r2V - dist2V, zeroV)
                        let hV = rV - rem.squareRoot()
                        let tipV = hasLen ? (d0V + ddV * tV) : SIMD4<Float>(repeating: maxD)
                        let cutV = pointwiseMin(tipV - hV, thickV)
                        let k = rowBase + i
                        let cur = SIMD4<Float>(ptr[k], ptr[k + 1], ptr[k + 2], ptr[k + 3])
                        let upd = cur.replacing(with: pointwiseMax(cur, cutV), where: mask .& (cutV .> zeroV))
                        ptr[k] = upd[0]; ptr[k + 1] = upd[1]; ptr[k + 2] = upd[2]; ptr[k + 3] = upd[3]
                    }
                    i += 4
                    cxV += step4
                }
                while i <= ri1 {
                    let cx = (Float(i) + 0.5) * cs
                    var t: Float = 0
                    let dist2: Float
                    if hasLen {
                        t = min(max(((cx - p0x) * dx + cymDy) * invLen2, 0), 1)
                        let qx = p0x + dx * t - cx
                        let qy = dy * t - cym
                        dist2 = qx * qx + qy * qy
                    } else {
                        let qx = p0x - cx
                        dist2 = qx * qx + cym * cym
                    }
                    if dist2 <= r2 {
                        let rem = r2 - dist2
                        let h = r - (rem > 0 ? rem.squareRoot() : 0)
                        let tip = hasLen ? d0 + dd * t : maxD
                        let cut = min(tip - h, thickness)
                        let idx = rowBase + i
                        if cut > ptr[idx] { ptr[idx] = cut }
                    }
                    i += 1
                }
            }

        case .vee(let r, let r2, let tipR, let invTanHalf):
            let r2V = SIMD4<Float>(repeating: r2)
            let tipRV = SIMD4<Float>(repeating: tipR)
            let invTanV = SIMD4<Float>(repeating: invTanHalf)
            for j in jStart...jEnd {
                let cy = (Float(j) + 0.5) * cs
                let (ri0, ri1) = rowISpan(pc: pc, cy: cy, r: r, invCS: invCS)
                guard ri0 <= ri1 else { continue }
                let rowBase = j * columns
                let cym = cy - p0y
                let cymDy = cym * dy
                let cymV = SIMD4<Float>(repeating: cym)
                let cymDyV = SIMD4<Float>(repeating: cymDy)
                let dyV = SIMD4<Float>(repeating: dy)

                var i = ri0
                var cxV = SIMD4<Float>(repeating: (Float(i) + 0.5) * cs) + stepOffset
                let iVecEnd = ri1 - 2
                while i < iVecEnd {
                    let tV: SIMD4<Float>
                    let dist2V: SIMD4<Float>
                    if hasLen {
                        let rawT = ((cxV - p0xV) * dxV + cymDyV) * invLen2V
                        tV = pointwiseMin(pointwiseMax(rawT, zeroV), oneV)
                        let qx = p0xV + dxV * tV - cxV
                        let qy = dyV * tV - cymV
                        dist2V = qx * qx + qy * qy
                    } else {
                        tV = zeroV
                        let qx = p0xV - cxV
                        dist2V = qx * qx + cymV * cymV
                    }
                    let mask = dist2V .<= r2V
                    if any(mask) {
                        let distV = dist2V.squareRoot()
                        let hV = pointwiseMax(distV - tipRV, zeroV) * invTanV
                        let tipV = hasLen ? (d0V + ddV * tV) : SIMD4<Float>(repeating: maxD)
                        let cutV = pointwiseMin(tipV - hV, thickV)
                        let k = rowBase + i
                        let cur = SIMD4<Float>(ptr[k], ptr[k + 1], ptr[k + 2], ptr[k + 3])
                        let upd = cur.replacing(with: pointwiseMax(cur, cutV), where: mask .& (cutV .> zeroV))
                        ptr[k] = upd[0]; ptr[k + 1] = upd[1]; ptr[k + 2] = upd[2]; ptr[k + 3] = upd[3]
                    }
                    i += 4
                    cxV += step4
                }
                while i <= ri1 {
                    let cx = (Float(i) + 0.5) * cs
                    var t: Float = 0
                    let dist2: Float
                    if hasLen {
                        t = min(max(((cx - p0x) * dx + cymDy) * invLen2, 0), 1)
                        let qx = p0x + dx * t - cx
                        let qy = dy * t - cym
                        dist2 = qx * qx + qy * qy
                    } else {
                        let qx = p0x - cx
                        dist2 = qx * qx + cym * cym
                    }
                    if dist2 <= r2 {
                        let d = dist2.squareRoot()
                        let h = d <= tipR ? 0 : (d - tipR) * invTanHalf
                        let tip = hasLen ? d0 + dd * t : maxD
                        let cut = min(tip - h, thickness)
                        let idx = rowBase + i
                        if cut > ptr[idx] { ptr[idx] = cut }
                    }
                    i += 1
                }
            }

        case .bullNose(let r, let r2, _, _, _), .taperedBall(let r, let r2, _, _, _, _, _), .form(let r, let r2, _):
            for j in jStart...jEnd {
                let cy = (Float(j) + 0.5) * cs
                let (ri0, ri1) = rowISpan(pc: pc, cy: cy, r: r, invCS: invCS)
                guard ri0 <= ri1 else { continue }
                let rowBase = j * columns
                let cym = cy - p0y
                let cymDy = cym * dy
                for i in ri0...ri1 {
                    let cx = (Float(i) + 0.5) * cs
                    var t: Float = 0
                    let dist2: Float
                    if hasLen {
                        t = min(max(((cx - p0x) * dx + cymDy) * invLen2, 0), 1)
                        let qx = p0x + dx * t - cx
                        let qy = dy * t - cym
                        dist2 = qx * qx + qy * qy
                    } else {
                        let qx = p0x - cx
                        dist2 = qx * qx + cym * cym
                    }
                    if dist2 <= r2 {
                        let h = shape.heightAboveTip(dist2: dist2)
                        let tip = hasLen ? d0 + dd * t : maxD
                        let cut = min(tip - h, thickness)
                        let idx = rowBase + i
                        if cut > ptr[idx] { ptr[idx] = cut }
                    }
                }
            }
        }
    }
}
