import CADCore
import Foundation

/// Result of evaluating a `ReliefModel` onto the primary sheet's canonical modeling grid `C_full`.
public struct ReliefCompositeResult: Sendable {
    public var grid: ReliefGrid
    public var datum: ReliefDatum
    public var activeMaskedBounds: Rect2
    public var hasMaskedCells: Bool
    public var diagnostics: [ReliefDiagnostic]

    public init(grid: ReliefGrid, datum: ReliefDatum, activeMaskedBounds: Rect2,
                hasMaskedCells: Bool, diagnostics: [ReliefDiagnostic]) {
        self.grid = grid
        self.datum = datum
        self.activeMaskedBounds = activeMaskedBounds
        self.hasMaskedCells = hasMaskedCells
        self.diagnostics = diagnostics
    }
}

/// Evaluates `ReliefModel` bottom-up onto canonical global grid `C_full`, transfers exact post-combine
/// triangulated surface into CAM `ReliefHeightmap` (using a `+Double.infinity` accumulator so `.subtract`
/// dishes reach their true floor), and builds watertight `Mesh3D` for STL export.
public enum ReliefCompositor {
    /// Evaluates the primary sheet's `ReliefModel` globally onto `C_full`.
    public static func evaluate(model: ReliefModel, document: Document,
                                cache: ReliefEvaluationCache? = nil,
                                strictForCAM: Bool) throws -> ReliefCompositeResult {
        try model.validate()
        let primaryJob = document.job(ofSheet: MaterialSheet.primaryID) ?? document.job
        let spec = try ReliefGridSpec(bounds: primaryJob.materialBounds, resolution: model.resolution)
        var composite = ReliefGrid(spec: spec)
        var allDiagnostics: [ReliefDiagnostic] = []

        for level in model.levels where level.isVisible {
            if Task.isCancelled { throw CancellationError() }
            var levelGrid = ReliefGrid(spec: spec)
            var levelHasAny = false

            for comp in level.components where comp.isVisible {
                if Task.isCancelled { throw CancellationError() }
                let (compGrid, diags) = try evaluateComponent(
                    comp, document: document, spec: spec,
                    cache: strictForCAM ? nil : cache,
                    strictForCAM: strictForCAM
                )
                allDiagnostics.append(contentsOf: diags)
                combine(source: compGrid, into: &levelGrid, mode: comp.combineMode)
                levelHasAny = true
            }

            if levelHasAny {
                combine(source: levelGrid, into: &composite, mode: level.combineMode)
            }
        }

        if model.zPlacement.zeroPlane {
            for k in composite.mask.indices where composite.mask[k] == 0 {
                composite.heights[k] = 0
                composite.mask[k] = 1
            }
        }

        for k in composite.mask.indices where composite.mask[k] != 0 {
            if !composite.heights[k].isFinite {
                throw CAMError.invalidParameter("Composite relief produced a non-finite height value.")
            }
        }

        if let mm = composite.minMaxMaskedHeight() {
            let datum = ReliefDatum(hMin: mm.min, hMax: mm.max, zPlacement: model.zPlacement)
            let activeBounds = model.zPlacement.zeroPlane
                ? primaryJob.materialBounds
                : (composite.activeMaskedBounds() ?? primaryJob.materialBounds)
            return ReliefCompositeResult(
                grid: composite, datum: datum, activeMaskedBounds: activeBounds,
                hasMaskedCells: true, diagnostics: allDiagnostics
            )
        } else {
            if strictForCAM { throw CAMError.noGeometry }
            let datum = ReliefDatum(hMin: 0, hMax: 0, zPlacement: model.zPlacement)
            return ReliefCompositeResult(
                grid: composite, datum: datum, activeMaskedBounds: primaryJob.materialBounds,
                hasMaskedCells: false, diagnostics: allDiagnostics
            )
        }
    }

    /// Evaluates a single component (source + modifiers) onto `spec`, optionally using `cache` when
    /// `strictForCAM == false` and the result has zero diagnostics.
    public static func evaluateComponent(_ component: ReliefComponent, document: Document,
                                         spec: ReliefGridSpec, cache: ReliefEvaluationCache? = nil,
                                         strictForCAM: Bool) throws -> (grid: ReliefGrid, diagnostics: [ReliefDiagnostic]) {
        let cacheKey: ReliefEvaluationCache.Key? = (!strictForCAM && cache != nil)
            ? ReliefEvaluationCache.Key(component: component, document: document, gridSpec: spec)
            : nil
        if let key = cacheKey, let cached = cache?.lookup(key) {
            return (cached, [])
        }

        var (grid, diags): (ReliefGrid, [ReliefDiagnostic])
        switch component.source {
        case .shape(let s):
            (grid, diags) = try ShapeReliefGenerator.generate(
                source: s, componentID: component.id, componentName: component.name,
                document: document, spec: spec, strictForCAM: strictForCAM
            )
        case .twoRailSweep(let s):
            (grid, diags) = try TwoRailSweepGenerator.generate(
                source: s, componentID: component.id, componentName: component.name,
                document: document, spec: spec, strictForCAM: strictForCAM
            )
        case .extrude(let e):
            (grid, diags) = try ExtrudeReliefGenerator.generate(
                source: e, componentID: component.id, componentName: component.name,
                document: document, spec: spec, strictForCAM: strictForCAM
            )
        case .depthMap(let d):
            (grid, diags) = try DepthMapReliefGenerator.generate(
                source: d, componentID: component.id, componentName: component.name,
                spec: spec, strictForCAM: strictForCAM
            )
        case .mesh(let m):
            (grid, diags) = try MeshReliefGenerator.generate(
                source: m, componentID: component.id, componentName: component.name,
                spec: spec, strictForCAM: strictForCAM
            )
        case .baked(let b):
            (grid, diags) = try BakedReliefGenerator.generate(
                source: b, componentID: component.id, componentName: component.name,
                spec: spec, strictForCAM: strictForCAM
            )
        }

        if diags.isEmpty {
            ReliefModifiers.apply(component: component, to: &grid, units: document.units)
            if let key = cacheKey {
                cache?.insert(grid, for: key)
            }
        }
        return (grid, diags)
    }

    /// Combines `source` into `dst` according to `mode`, treating `source.mask == 0` as transparent.
    static func combine(source: ReliefGrid, into dst: inout ReliefGrid, mode: ReliefCombineMode) {
        let count = dst.heights.count
        let bandCount = count >= 65_536 ? min(16, max(1, dst.rows / 32)) : 1
        let rowsPerBand = (dst.rows + bandCount - 1) / bandCount
        let cols = dst.columns, rows = dst.rows

        source.heights.withUnsafeBufferPointer { shBuf in
            source.mask.withUnsafeBufferPointer { smBuf in
                dst.heights.withUnsafeMutableBufferPointer { dhBuf in
                    dst.mask.withUnsafeMutableBufferPointer { dmBuf in
                        let sh = SendablePointer(shBuf.baseAddress!)
                        let sm = SendablePointer(smBuf.baseAddress!)
                        let dh = SendableMutablePointer(dhBuf.baseAddress!)
                        let dm = SendableMutablePointer(dmBuf.baseAddress!)
                        parallelFor(bandCount) { band in
                            let jStart = band * rowsPerBand
                            let jEnd = min(rows, jStart + rowsPerBand)
                            let start = jStart * cols
                            let end = jEnd * cols
                            for k in start..<end {
                                if sm[k] == 0 { continue }
                                let s = sh[k]
                                if dm[k] == 0 {
                                    dh[k] = (mode == .subtract) ? -s : s
                                    dm[k] = 1
                                } else {
                                    switch mode {
                                    case .add: dh[k] += s
                                    case .subtract: dh[k] -= s
                                    case .mergeHigh: if s > dh[k] { dh[k] = s }
                                    case .mergeLow: if s < dh[k] { dh[k] = s }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    /// Transfers canonical global surface `C_full` into a CAM `ReliefHeightmap` over `area` at `cellSize`
    /// using row-band streamed exact cell-square triangle rasterization with a `+Double.infinity` accumulator
    /// (backfilling untouched cells with `datum.baseDepth = depth(0)` afterward so `.subtract` dishes cut to
    /// their true floor and narrow raised ribs are never gouged).
    public static func heightmap(for model: ReliefModel, document: Document,
                                 over area: Rect2, cellSize: Double,
                                 strictForCAM: Bool = true) throws -> ReliefHeightmap {
        let composite = try evaluate(model: model, document: document, cache: nil, strictForCAM: strictForCAM)
        return try heightmap(from: composite, over: area, cellSize: cellSize)
    }

    /// Transfers an already-evaluated canonical `ReliefCompositeResult` into a CAM `ReliefHeightmap`.
    public static func heightmap(from composite: ReliefCompositeResult,
                                 over area: Rect2, cellSize: Double) throws -> ReliefHeightmap {
        guard cellSize > 0, cellSize.isFinite else {
            throw CAMError.invalidParameter("Heightmap resolution must be > 0")
        }
        guard !area.isEmpty, area.width.isFinite, area.height.isFinite else { throw CAMError.noGeometry }
        let colsD = area.width / cellSize
        let rowsD = area.height / cellSize
        guard colsD.isFinite, rowsD.isFinite,
              colsD < Double(ReliefHeightmap.maxCells), rowsD < Double(ReliefHeightmap.maxCells) else {
            throw CAMError.invalidParameter("Heightmap resolution too fine for requested area.")
        }
        let cCols = SafeInt.clampedCeil(colsD, min: 1, max: ReliefHeightmap.maxCells) + 1
        let cRows = SafeInt.clampedCeil(rowsD, min: 1, max: ReliefHeightmap.maxCells) + 1
        let (totalCam, ov) = cCols.multipliedReportingOverflow(by: cRows)
        guard !ov, totalCam <= ReliefHeightmap.maxCells else {
            throw CAMError.invalidParameter("Heightmap resolution too fine (\(cCols)x\(cRows) cells)")
        }

        let datum = composite.datum
        var map = ReliefHeightmap(origin: area.min, cellSize: cellSize, columns: cCols, rows: cRows,
                                  baseDepth: datum.baseDepth, initialDepth: Double.infinity)

        let grid = composite.grid
        let spec = grid.spec
        let mCols = spec.columns, mRows = spec.rows
        guard mCols >= 2, mRows >= 2 else {
            for k in map.depths.indices { map.depths[k] = datum.baseDepth }
            return map
        }

        let camOriginX = area.min.x, camOriginY = area.min.y
        let invCamCS = 1.0 / cellSize
        let halfCam = cellSize * 0.5

        let areaMinX = camOriginX - halfCam
        let areaMaxX = camOriginX + Double(cCols - 1) * cellSize + halfCam
        let fMi0 = (areaMinX - spec.origin.x) / spec.cellSize - 1
        let fMi1 = (areaMaxX - spec.origin.x) / spec.cellSize + 1
        let mi0 = SafeInt.clampedFloor(fMi0, min: 0, max: mCols - 2)
        let mi1 = SafeInt.clampedCeil(fMi1, min: 0, max: mCols - 2)

        if fMi1 >= 0 && fMi0 <= Double(mCols - 2) && mi0 <= mi1 {
            var mxCoords = [Double](repeating: 0, count: mCols)
            for mi in mi0...(mi1 + 1) { mxCoords[mi] = spec.surfaceX(at: mi) }

            let bandCount = cRows >= 64 ? min(16, max(1, cRows / 32)) : 1
            let rowsPerBand = (cRows + bandCount - 1) / bandCount
            let immMX = mxCoords

            grid.heights.withUnsafeBufferPointer { mhBuf in
                grid.mask.withUnsafeBufferPointer { mmBuf in
                    map.depths.withUnsafeMutableBufferPointer { depthBuf in
                        let mhPtr = SendablePointer(mhBuf.baseAddress!)
                        let mmPtr = SendablePointer(mmBuf.baseAddress!)
                        let dPtr = SendableMutablePointer(depthBuf.baseAddress!)

                        parallelFor(bandCount) { band in
                            let cjStart = band * rowsPerBand
                            let cjEnd = min(cRows - 1, cjStart + rowsPerBand - 1)
                            guard cjStart <= cjEnd else { return }

                            let bandMinY = camOriginY + Double(cjStart) * cellSize - halfCam
                            let bandMaxY = camOriginY + Double(cjEnd) * cellSize + halfCam
                            let fMj0 = (bandMinY - spec.origin.y) / spec.cellSize - 1
                            let fMj1 = (bandMaxY - spec.origin.y) / spec.cellSize + 1
                            guard fMj1 >= 0 && fMj0 <= Double(mRows - 2) else { return }
                            let mj0 = SafeInt.clampedFloor(fMj0, min: 0, max: mRows - 2)
                            let mj1 = SafeInt.clampedCeil(fMj1, min: 0, max: mRows - 2)
                            guard mj0 <= mj1 else { return }

                            @inline(__always)
                            func depthAt(_ mi: Int, _ mj: Int) -> Double {
                                let k = mj * mCols + mi
                                let h = mmPtr[k] != 0 ? Double(mhPtr[k]) : 0.0
                                return datum.depth(forHeight: h)
                            }

                            @inline(__always)
                            func rasterizeTri(_ a: Vec3, _ b: Vec3, _ c: Vec3) {
                                guard let tri = TriangleRasterizer.PreparedTriangle(
                                    a: a, b: b, c: c,
                                    origin: area.min, invCS: invCamCS, cols: cCols, rows: cRows
                                ) else { return }
                                let r0 = max(cjStart, tri.j0)
                                let r1 = min(cjEnd, tri.j1)
                                guard r0 <= r1 else { return }
                                for j in r0...r1 {
                                    let cy = camOriginY + Double(j) * cellSize
                                    let by0 = cy - halfCam, by1 = cy + halfCam
                                    let rowBase = j * cCols
                                    for i in tri.i0...tri.i1 {
                                        let k = rowBase + i
                                        if dPtr[k] <= tri.triMin { continue }
                                        let cx = camOriginX + Double(i) * cellSize
                                        if let d = tri.minDepthInBox(cx - halfCam, cx + halfCam, by0, by1),
                                           d < dPtr[k] {
                                            dPtr[k] = d
                                        }
                                    }
                                }
                            }

                            for mj in mj0...mj1 {
                                let y0 = spec.surfaceY(at: mj)
                                let y1 = spec.surfaceY(at: mj + 1)
                                if y1 < bandMinY || y0 > bandMaxY { continue }
                                for mi in mi0...mi1 {
                                    let x0 = immMX[mi]
                                    let x1 = immMX[mi + 1]
                                    let a = Vec3(x0, y0, depthAt(mi, mj))
                                    let b = Vec3(x1, y0, depthAt(mi + 1, mj))
                                    let c = Vec3(x0, y1, depthAt(mi, mj + 1))
                                    let d = Vec3(x1, y1, depthAt(mi + 1, mj + 1))
                                    // Same diagonal as exportMesh: (a, b, d) and (a, d, c).
                                    rasterizeTri(a, b, d)
                                    rasterizeTri(a, d, c)
                                }
                            }
                        }
                    }
                }
            }
        }

        // Backfill untouched +infinity cells (outside primaryJob.materialBounds) with datum.baseDepth.
        let baseD = datum.baseDepth
        for k in map.depths.indices where !map.depths[k].isFinite {
            map.depths[k] = baseD
        }
        return map
    }

    /// Builds a watertight `Mesh3D` (top surface + 4 side walls + flat bottom at `z = 0`) directly from `C_full`.
    public static func exportMesh(for model: ReliefModel, document: Document) throws -> Mesh3D {
        let composite = try evaluate(model: model, document: document, cache: nil, strictForCAM: false)
        guard composite.hasMaskedCells else { throw CAMError.noGeometry }
        return exportMesh(from: composite)
    }

    public static func exportMesh(from composite: ReliefCompositeResult) -> Mesh3D {
        let grid = composite.grid
        let spec = grid.spec
        let nx = spec.columns, ny = spec.rows
        let datum = composite.datum
        // Shift Z so deepest point sits at z = 0 and highest point sits at z = datum.span (Z-up, positive solid).
        let zMaxDepth = datum.maxDepth

        let topVerts = nx * ny
        let wallVerts = 4 * (nx + ny)
        let totalVerts = topVerts + wallVerts + 4
        let topQuads = (nx - 1) * (ny - 1)
        let wallQuads = 2 * ((nx - 1) + (ny - 1))
        let totalIndices = (topQuads + wallQuads + 2) * 3 * 2

        var vertices: [Vec3] = []
        vertices.reserveCapacity(totalVerts)
        var indices: [UInt32] = []
        indices.reserveCapacity(totalIndices)

        var gx = [Double](repeating: 0, count: nx)
        var gy = [Double](repeating: 0, count: ny)
        for i in 0..<nx { gx[i] = spec.surfaceX(at: i) }
        for j in 0..<ny { gy[j] = spec.surfaceY(at: j) }

        @inline(__always)
        func topZ(_ i: Int, _ j: Int) -> Double {
            let k = j * nx + i
            let h = grid.mask[k] != 0 ? Double(grid.heights[k]) : 0.0
            let d = datum.depth(forHeight: h)
            return max(0.0, zMaxDepth - d)
        }

        // Top surface vertices
        for j in 0..<ny {
            let y = gy[j]
            for i in 0..<nx {
                vertices.append(Vec3(gx[i], y, topZ(i, j)))
            }
        }
        // Top surface triangles: (a, b, d) and (a, d, c)
        for j in 0..<(ny - 1) {
            let row = j * nx
            for i in 0..<(nx - 1) {
                let a = UInt32(row + i), b = a + 1, c = a + UInt32(nx), d = c + 1
                indices.append(contentsOf: [a, b, d, a, d, c])
            }
        }

        // Side walls down to z = 0
        func appendWall(count: Int, flip: Bool, sample: (Int) -> (Double, Double, Double)) {
            let base = UInt32(vertices.count)
            for q in 0..<count {
                let (x, y, z) = sample(q)
                vertices.append(Vec3(x, y, z))
                vertices.append(Vec3(x, y, 0))
            }
            for q in 0..<(count - 1) {
                let t0 = base + UInt32(2 * q), b0 = t0 + 1, t1 = t0 + 2, b1 = t0 + 3
                if flip {
                    indices.append(contentsOf: [t0, t1, b0, t1, b1, b0])
                } else {
                    indices.append(contentsOf: [t0, b0, t1, t1, b0, b1])
                }
            }
        }
        appendWall(count: nx, flip: false) { i in (gx[i], gy[0], topZ(i, 0)) }
        appendWall(count: nx, flip: true) { i in (gx[i], gy[ny - 1], topZ(i, ny - 1)) }
        appendWall(count: ny, flip: true) { j in (gx[0], gy[j], topZ(0, j)) }
        appendWall(count: ny, flip: false) { j in (gx[nx - 1], gy[j], topZ(nx - 1, j)) }

        // Flat bottom at z = 0
        let botBase = UInt32(vertices.count)
        vertices.append(Vec3(gx[0], gy[0], 0))
        vertices.append(Vec3(gx[nx - 1], gy[0], 0))
        vertices.append(Vec3(gx[nx - 1], gy[ny - 1], 0))
        vertices.append(Vec3(gx[0], gy[ny - 1], 0))
        indices.append(contentsOf: [botBase, botBase + 2, botBase + 1, botBase, botBase + 3, botBase + 2])

        return Mesh3D(vertices: vertices, indices: indices)
    }
}
