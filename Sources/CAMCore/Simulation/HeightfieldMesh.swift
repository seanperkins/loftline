import CADCore
import Foundation

/// Simple RGB colour (0...1) so the core stays free of AppKit/SceneKit.
public struct RGBColor: Hashable, Sendable {
    public var r: Float, g: Float, b: Float
    public init(_ r: Float, _ g: Float, _ b: Float) { self.r = r; self.g = g; self.b = b }

    @inline(__always)
    public func mixed(with o: RGBColor, _ t: Float) -> RGBColor {
        RGBColor(r + (o.r - r) * t, g + (o.g - g) * t, b + (o.b - b) * t)
    }
}

/// Colour ramps shared by the 2D overlay and the 3D preview.
public enum DepthColorRamp {
    /// Toolpath overlay: shallow cuts cyan → mid blue → deep magenta/red.
    public static func toolpath(normalizedDepth t: Double) -> RGBColor {
        let stops: [RGBColor] = [RGBColor(0.10, 0.80, 0.90), RGBColor(0.15, 0.35, 0.95),
                                 RGBColor(0.65, 0.20, 0.85), RGBColor(0.90, 0.15, 0.25)]
        return sample(stops, t)
    }

    /// Stock surface: light wood at the top, darker as it gets deeper.
    public static func material(normalizedDepth t: Double) -> RGBColor {
        let stops: [RGBColor] = [RGBColor(0.90, 0.76, 0.54), RGBColor(0.66, 0.47, 0.27),
                                 RGBColor(0.40, 0.26, 0.14)]
        return sample(stops, t)
    }

    static func sample(_ stops: [RGBColor], _ t: Double) -> RGBColor {
        let c = min(max(t.isFinite ? t : 0, 0), 1) * Double(stops.count - 1)
        let i = min(Int(c), stops.count - 2)
        return stops[i].mixed(with: stops[i + 1], Float(c - Double(i)))
    }
}

/// Triangle mesh of the simulated stock: carved top surface plus side walls and bottom.
/// Material frame, Z up: top at z = 0, bottom at z = -thickness.
public struct HeightfieldMesh: Sendable {
    /// xyz triples.
    public var positions: [Float] = []
    /// Unit normals, xyz triples.
    public var normals: [Float] = []
    /// rgb triples.
    public var colors: [Float] = []
    public var indices: [UInt32] = []

    // Cached grid topology for incremental dirty-rect updates during scrubbing.
    private var cachedColumns = 0
    private var cachedRows = 0
    private var cachedCellSize: Double = 0
    private var cachedMaxVertices = 0
    private var cachedThickness: Double = 0
    private var cachedAppearance: StockAppearance?
    private var cachedUnitsPerInch: Double = 0
    private var cachedReliefMode: Bool = false
    private var xs: [Int] = []
    private var ys: [Int] = []
    private var gx: [Float] = []
    private var gy: [Float] = []
    private var invDx: [Float] = []
    private var invDy: [Float] = []
    private var grainTables: StockAppearance.GrainGridTables?

    public var vertexCount: Int { positions.count / 3 }
    public var triangleCount: Int { indices.count / 3 }

    public init() {}

    /// - Parameters:
    ///   - maxVertices: the top surface is decimated (by striding the grid) to stay under this.
    ///   - appearance: material colours, grain, paint and machined-area colour.
    ///   - unitsPerInch: 1 for inch documents, 25.4 for mm (scales the grain).
    public init(heightfield hf: Heightfield, thickness: Double, maxVertices: Int = 250_000,
                appearance: StockAppearance = .default, unitsPerInch: Double = 1) {
        self.init()
        buildFull(heightfield: hf, thickness: thickness, maxVertices: maxVertices,
                  appearance: appearance, unitsPerInch: unitsPerInch)
    }

    /// Incrementally updates an existing mesh after a `SimulationPlayer.seekTrackingDirty` call.
    /// Returns `true` if any mesh vertex changed, `false` if the mesh is already up to date.
    ///
    /// When the grid dimensions match, static triangle `indices` and vertex X/Y coordinates are
    /// preserved in place; for `.region` updates, only the vertices inside the dirty cell rect
    /// (plus a 1-vertex normal halo and any touched edge wall) are recomputed.
    @discardableResult
    public mutating func update(from hf: Heightfield, thickness: Double, dirty: SimulationDirty,
                                maxVertices: Int = 250_000, appearance: StockAppearance = .default,
                                unitsPerInch: Double = 1) -> Bool {
        let layoutMatches = !positions.isEmpty
            && !cachedReliefMode
            && cachedColumns == hf.columns
            && cachedRows == hf.rows
            && cachedCellSize == hf.cellSize
            && cachedMaxVertices == maxVertices
            && cachedThickness == thickness

        if !layoutMatches {
            buildFull(heightfield: hf, thickness: thickness, maxVertices: maxVertices,
                      appearance: appearance, unitsPerInch: unitsPerInch)
            return true
        }

        let appearanceChanged = cachedAppearance != appearance || cachedUnitsPerInch != unitsPerInch
        if appearanceChanged {
            cachedAppearance = appearance
            cachedUnitsPerInch = unitsPerInch
            grainTables = StockAppearance.GrainGridTables(appearance: appearance, gx: gx, gy: gy,
                                                          unitsPerInch: unitsPerInch)
            updateRegion(heightfield: hf, thickness: thickness, k0: 0, k1: gx.count - 1, l0: 0, l1: gy.count - 1,
                         updateWalls: true, updateBottomColor: true)
            return true
        }

        switch dirty {
        case .none:
            return false
        case .full:
            updateRegion(heightfield: hf, thickness: thickness, k0: 0, k1: gx.count - 1, l0: 0, l1: gy.count - 1,
                         updateWalls: true, updateBottomColor: false)
            return true
        case .region(let rect):
            let nx = gx.count, ny = gy.count
            let stride = Self.stride(columns: hf.columns, rows: hf.rows, maxVertices: maxVertices)
            // Map cell indices to sampled mesh vertex indices, expanded by ±1 for central-difference normals.
            // xs = [0, 0, stride, 2*stride, ..., count-1, count-1]
            let rawK0 = rect.minI == 0 ? 0 : (rect.minI / stride) + 1
            let rawK1 = rect.maxI >= hf.columns - 1 ? nx - 1 : ((rect.maxI + stride - 1) / stride) + 1
            let rawL0 = rect.minJ == 0 ? 0 : (rect.minJ / stride) + 1
            let rawL1 = rect.maxJ >= hf.rows - 1 ? ny - 1 : ((rect.maxJ + stride - 1) / stride) + 1
            let k0 = max(0, rawK0 - 1)
            let k1 = min(nx - 1, rawK1 + 1)
            let l0 = max(0, rawL0 - 1)
            let l1 = min(ny - 1, rawL1 + 1)
            let touchesEdge = (k0 == 0 || k1 == nx - 1 || l0 == 0 || l1 == ny - 1)
            updateRegion(heightfield: hf, thickness: thickness, k0: k0, k1: k1, l0: l0, l1: l1,
                         updateWalls: touchesEdge, updateBottomColor: false)
            return true
        }
    }

    private mutating func buildFull(heightfield hf: Heightfield, thickness: Double, maxVertices: Int,
                                    appearance: StockAppearance, unitsPerInch: Double) {
        let stride = Self.stride(columns: hf.columns, rows: hf.rows, maxVertices: maxVertices)
        let xs = Self.samples(count: hf.columns, stride: stride)
        let ys = Self.samples(count: hf.rows, stride: stride)
        let nx = xs.count, ny = ys.count
        let cs = Float(hf.cellSize)
        let thick = Float(max(thickness, 1e-6))
        let width = Float(hf.columns) * cs, height = Float(hf.rows) * cs

        func coord(_ idx: Int, cell: Int, last: Int, extent: Float) -> Float {
            if idx == 0 { return 0 }
            if idx == last { return extent }
            return (Float(cell) + 0.5) * cs
        }
        var gx = [Float](repeating: 0, count: nx), gy = [Float](repeating: 0, count: ny)
        for k in 0..<nx { gx[k] = coord(k, cell: xs[k], last: nx - 1, extent: width) }
        for l in 0..<ny { gy[l] = coord(l, cell: ys[l], last: ny - 1, extent: height) }

        var invDx = [Float](repeating: 0, count: nx), invDy = [Float](repeating: 0, count: ny)
        for k in 0..<nx {
            let kl = max(0, k - 1), kr = min(nx - 1, k + 1)
            invDx[k] = 1.0 / max(gx[kr] - gx[kl], 1e-9)
        }
        for l in 0..<ny {
            let lb = max(0, l - 1), lt = min(ny - 1, l + 1)
            invDy[l] = 1.0 / max(gy[lt] - gy[lb], 1e-9)
        }

        self.cachedColumns = hf.columns
        self.cachedRows = hf.rows
        self.cachedCellSize = hf.cellSize
        self.cachedMaxVertices = maxVertices
        self.cachedThickness = thickness
        self.cachedAppearance = appearance
        self.cachedUnitsPerInch = unitsPerInch
        self.cachedReliefMode = false
        self.xs = xs; self.ys = ys
        self.gx = gx; self.gy = gy
        self.invDx = invDx; self.invDy = invDy
        let tables = StockAppearance.GrainGridTables(appearance: appearance, gx: gx, gy: gy,
                                                     unitsPerInch: unitsPerInch)
        self.grainTables = tables

        let topVerts = nx * ny
        let wallVerts = 4 * (nx + ny)
        let totalVerts = topVerts + wallVerts + 4
        let topQuads = (nx - 1) * (ny - 1)
        let wallQuads = 2 * ((nx - 1) + (ny - 1))
        let totalIndices = (topQuads + wallQuads + 1) * 6

        // Pre-allocate exact flat buffers once (zero temporary array literals or growth reallocs).
        positions = [Float](unsafeUninitializedCapacity: totalVerts * 3) { _, count in count = totalVerts * 3 }
        normals = [Float](unsafeUninitializedCapacity: totalVerts * 3) { _, count in count = totalVerts * 3 }
        colors = [Float](unsafeUninitializedCapacity: totalVerts * 3) { _, count in count = totalVerts * 3 }
        indices = [UInt32](unsafeUninitializedCapacity: totalIndices) { _, count in count = totalIndices }

        // Static X/Y positions of top surface + static indices in parallel across row bands.
        let bandCount = ny >= 32 ? min(16, max(1, ny / 16)) : 1
        let rowsPerBand = (ny + bandCount - 1) / bandCount
        let localGX = gx, localGY = gy
        positions.withUnsafeMutableBufferPointer { posBuf in
            indices.withUnsafeMutableBufferPointer { idxBuf in
                let posPtr = SendableMutablePointer(posBuf.baseAddress!)
                let idxPtr = SendableMutablePointer(idxBuf.baseAddress!)
                parallelFor(bandCount) { band in
                    let lStart = band * rowsPerBand
                    let lEnd = min(ny, lStart + rowsPerBand)
                    for l in lStart..<lEnd {
                        let y = localGY[l]
                        let rowVert = l * nx
                        for k in 0..<nx {
                            let o = (rowVert + k) * 3
                            posPtr[o] = localGX[k]
                            posPtr[o + 1] = y
                        }
                        if l < ny - 1 {
                            let idxRowBase = l * (nx - 1) * 6
                            for k in 0..<(nx - 1) {
                                let a = UInt32(rowVert + k), b = a + 1, c = a + UInt32(nx), d = c + 1
                                let io = idxRowBase + k * 6
                                idxPtr[io] = a; idxPtr[io + 1] = b; idxPtr[io + 2] = d
                                idxPtr[io + 3] = a; idxPtr[io + 4] = d; idxPtr[io + 5] = c
                            }
                        }
                    }
                }
            }
        }

        // Static wall and bottom topology (normals, X/Y/bottom Z, indices).
        var vCursor = topVerts
        var iCursor = topQuads * 6
        func initWall(count: Int, normal: (Float, Float, Float), flip: Bool,
                      xy: (Int) -> (Float, Float)) {
            let base = UInt32(vCursor)
            for q in 0..<count {
                let (x, y) = xy(q)
                let o0 = vCursor * 3
                positions[o0] = x; positions[o0 + 1] = y; positions[o0 + 2] = 0
                normals[o0] = normal.0; normals[o0 + 1] = normal.1; normals[o0 + 2] = normal.2
                let o1 = (vCursor + 1) * 3
                positions[o1] = x; positions[o1 + 1] = y; positions[o1 + 2] = -thick
                normals[o1] = normal.0; normals[o1 + 1] = normal.1; normals[o1 + 2] = normal.2
                vCursor += 2
            }
            for q in 0..<(count - 1) {
                let t0 = base + UInt32(2 * q), b0 = t0 + 1, t1 = t0 + 2, b1 = t0 + 3
                if flip {
                    indices[iCursor] = t0; indices[iCursor + 1] = t1; indices[iCursor + 2] = b0
                    indices[iCursor + 3] = t1; indices[iCursor + 4] = b1; indices[iCursor + 5] = b0
                } else {
                    indices[iCursor] = t0; indices[iCursor + 1] = b0; indices[iCursor + 2] = t1
                    indices[iCursor + 3] = t1; indices[iCursor + 4] = b0; indices[iCursor + 5] = b1
                }
                iCursor += 6
            }
        }
        initWall(count: nx, normal: (0, -1, 0), flip: false) { (gx[$0], 0) }
        initWall(count: nx, normal: (0, 1, 0), flip: true) { (gx[$0], height) }
        initWall(count: ny, normal: (-1, 0, 0), flip: true) { (0, gy[$0]) }
        initWall(count: ny, normal: (1, 0, 0), flip: false) { (width, gy[$0]) }

        let botBase = UInt32(vCursor)
        let botCorners: [(Float, Float)] = [(0, 0), (width, 0), (width, height), (0, height)]
        for (x, y) in botCorners {
            let o = vCursor * 3
            positions[o] = x; positions[o + 1] = y; positions[o + 2] = -thick
            normals[o] = 0; normals[o + 1] = 0; normals[o + 2] = -1
            vCursor += 1
        }
        indices[iCursor] = botBase; indices[iCursor + 1] = botBase + 2; indices[iCursor + 2] = botBase + 1
        indices[iCursor + 3] = botBase; indices[iCursor + 4] = botBase + 3; indices[iCursor + 5] = botBase + 2

        // Fill all carved Zs, normals, colors, walls and bottom color.
        updateRegion(heightfield: hf, thickness: thickness, k0: 0, k1: nx - 1, l0: 0, l1: ny - 1,
                     updateWalls: true, updateBottomColor: true)
    }

    private mutating func updateRegion(heightfield hf: Heightfield, thickness: Double,
                                       k0: Int, k1: Int, l0: Int, l1: Int,
                                       updateWalls: Bool, updateBottomColor: Bool) {
        let nx = gx.count, ny = gy.count
        let cols = hf.columns
        let thick = Float(max(thickness, 1e-6))
        let invThick = 1.0 / max(thick, 1e-9)
        let appearance = cachedAppearance ?? .default
        let unitsPerInch = cachedUnitsPerInch
        let tables = grainTables ?? StockAppearance.GrainGridTables(appearance: appearance, gx: gx, gy: gy,
                                                                    unitsPerInch: unitsPerInch)
        let localXS = xs, localYS = ys
        let localInvDx = invDx, localInvDy = invDy
        let uncutTol = Float(StockAppearance.uncutTolerance)
        let surface = appearance.surface
        let cutShallow = appearance.cutShallow
        let cutDeep = appearance.cutDeep
        let paint = appearance.paint
        let machinedOverride = appearance.machinedOverride
        let hasGrain = tables.enabled
        let rowCount = l1 - l0 + 1
        let vertCount = rowCount * (k1 - k0 + 1)

        // Parallelise when the dirty region is large enough to amortise dispatch overhead.
        let bandCount = (vertCount >= 8_192 && rowCount >= 16) ? min(16, max(1, rowCount / 16)) : 1
        let rowsPerBand = (rowCount + bandCount - 1) / bandCount

        hf.depths.withUnsafeBufferPointer { depthBuf in
            positions.withUnsafeMutableBufferPointer { posBuf in
                normals.withUnsafeMutableBufferPointer { normBuf in
                    colors.withUnsafeMutableBufferPointer { colBuf in
                        let dPtr = SendablePointer(depthBuf.baseAddress!)
                        let pPtr = SendableMutablePointer(posBuf.baseAddress!)
                        let nPtr = SendableMutablePointer(normBuf.baseAddress!)
                        let cPtr = SendableMutablePointer(colBuf.baseAddress!)

                        parallelFor(bandCount) { band in
                            let rStart = l0 + band * rowsPerBand
                            let rEnd = min(l1, rStart + rowsPerBand - 1)
                            guard rStart <= rEnd else { return }

                            for l in rStart...rEnd {
                                let yRow = localYS[l] * cols
                                let yRowB = localYS[max(0, l - 1)] * cols
                                let yRowT = localYS[min(ny - 1, l + 1)] * cols
                                let iDy = localInvDy[l]
                                let vertRow = l * nx

                                for k in k0...k1 {
                                    let xCell = localXS[k]
                                    let d = dPtr[yRow + xCell]
                                    let o = (vertRow + k) * 3
                                    pPtr[o + 2] = -d

                                    let dl = dPtr[yRow + localXS[max(0, k - 1)]]
                                    let dr = dPtr[yRow + localXS[min(nx - 1, k + 1)]]
                                    let db = dPtr[yRowB + xCell]
                                    let dt = dPtr[yRowT + xCell]
                                    // Central-difference normal of z(x,y) = -depth.
                                    let nxVal = (dr - dl) * localInvDx[k]
                                    let nyVal = (dt - db) * iDy
                                    let invLen = 1.0 / (nxVal * nxVal + nyVal * nyVal + 1.0).squareRoot()
                                    nPtr[o] = nxVal * invLen
                                    nPtr[o + 1] = nyVal * invLen
                                    nPtr[o + 2] = invLen

                                    let c: RGBColor
                                    if d <= uncutTol {
                                        if let paint {
                                            c = paint
                                        } else if hasGrain {
                                            let f = tables.factor(k: k, l: l, depth: 0)
                                            c = RGBColor(surface.r * f, surface.g * f, surface.b * f)
                                        } else {
                                            c = surface
                                        }
                                    } else if let machinedOverride {
                                        c = machinedOverride
                                    } else {
                                        let t = min(max(d * invThick, 0), 1)
                                        let base = t < 0.15
                                            ? surface.mixed(with: cutShallow, min(1, t / 0.15 + 0.5))
                                            : cutShallow.mixed(with: cutDeep, (t - 0.15) / 0.85)
                                        if hasGrain {
                                            let f = tables.factor(k: k, l: l, depth: d)
                                            c = RGBColor(base.r * f, base.g * f, base.b * f)
                                        } else {
                                            c = base
                                        }
                                    }
                                    cPtr[o] = c.r
                                    cPtr[o + 1] = c.g
                                    cPtr[o + 2] = c.b
                                }
                            }
                        }
                    }
                }
            }
        }

        if updateWalls {
            let cs = Float(hf.cellSize)
            let width = Float(hf.columns) * cs, height = Float(hf.rows) * cs
            var vCursor = nx * ny
            @inline(__always)
            func setWallVertex(_ v: Int, x: Float, y: Float, z: Float) {
                let o = v * 3
                positions[o + 2] = z
                let c = appearance.sideColor(x: Double(x), y: Double(y), z: Double(z), unitsPerInch: unitsPerInch)
                colors[o] = c.r; colors[o + 1] = c.g; colors[o + 2] = c.b
            }
            // Bottom edge (y = 0)
            for k in 0..<nx {
                let d = hf[xs[k], ys[0]]
                setWallVertex(vCursor, x: gx[k], y: 0, z: -d)
                setWallVertex(vCursor + 1, x: gx[k], y: 0, z: -thick)
                vCursor += 2
            }
            // Top edge (y = height)
            for k in 0..<nx {
                let d = hf[xs[k], ys[ny - 1]]
                setWallVertex(vCursor, x: gx[k], y: height, z: -d)
                setWallVertex(vCursor + 1, x: gx[k], y: height, z: -thick)
                vCursor += 2
            }
            // Left edge (x = 0)
            for l in 0..<ny {
                let d = hf[xs[0], ys[l]]
                setWallVertex(vCursor, x: 0, y: gy[l], z: -d)
                setWallVertex(vCursor + 1, x: 0, y: gy[l], z: -thick)
                vCursor += 2
            }
            // Right edge (x = width)
            for l in 0..<ny {
                let d = hf[xs[nx - 1], ys[l]]
                setWallVertex(vCursor, x: width, y: gy[l], z: -d)
                setWallVertex(vCursor + 1, x: width, y: gy[l], z: -thick)
                vCursor += 2
            }
        }

        if updateBottomColor {
            let botStart = nx * ny + 4 * (nx + ny)
            let c = appearance.side
            for q in 0..<4 {
                let o = (botStart + q) * 3
                colors[o] = c.r; colors[o + 1] = c.g; colors[o + 2] = c.b
            }
        }
    }

    static func stride(columns: Int, rows: Int, maxVertices: Int) -> Int {
        var s = 1
        while ((columns + s - 1) / s + 1) * ((rows + s - 1) / s + 1) > max(maxVertices, 16) { s += 1 }
        return s
    }

    /// Cell indices sampled along one axis; first and last always included, so the outer
    /// ring hugs the stock edge (index list may repeat the end cell for the edge vertex).
    static func samples(count: Int, stride: Int) -> [Int] {
        var out = Array(Swift.stride(from: 0, to: count, by: stride))
        if out.last != count - 1 { out.append(count - 1) }
        // Leading edge vertex (x = 0) reuses cell 0, trailing edge vertex reuses the last cell.
        return [0] + out + [count - 1]
    }

    static func normalize(_ x: Float, _ y: Float, _ z: Float) -> (Float, Float, Float) {
        let l = (x * x + y * y + z * z).squareRoot()
        return l > 0 ? (x / l, y / l, z / l) : (0, 0, 1)
    }

    // MARK: - ReliefGrid (Z-up, mask-aware) update

    /// Builds or incrementally updates this mesh from a Z-up `ReliefGrid`, mapping masked heights via
    /// `datum.depth(forHeight:)` into the stock coordinate frame (`top = 0`, `bottom = -thickness`).
    /// Supports partial `dirty` cell rect updates for Spec 2 interactive sculpting.
    @discardableResult
    public mutating func update(from grid: ReliefGrid, thickness: Double, zPlacement: ReliefZPlacement,
                                datum: ReliefDatum, dirty: Heightfield.CellRect? = nil,
                                maxVertices: Int = 250_000, appearance: StockAppearance = .default,
                                unitsPerInch: Double = 1) -> Bool {
        _ = zPlacement
        let layoutMatches = !positions.isEmpty
            && cachedReliefMode
            && cachedColumns == grid.columns
            && cachedRows == grid.rows
            && cachedCellSize == grid.cellSize
            && cachedMaxVertices == maxVertices
            && cachedThickness == thickness

        if !layoutMatches {
            buildFullRelief(grid: grid, thickness: thickness, datum: datum, maxVertices: maxVertices,
                            appearance: appearance, unitsPerInch: unitsPerInch)
            return true
        }

        let appearanceChanged = cachedAppearance != appearance || cachedUnitsPerInch != unitsPerInch
        if appearanceChanged {
            cachedAppearance = appearance
            cachedUnitsPerInch = unitsPerInch
            grainTables = StockAppearance.GrainGridTables(appearance: appearance, gx: gx, gy: gy,
                                                          unitsPerInch: unitsPerInch)
            updateReliefRegion(grid: grid, thickness: thickness, datum: datum,
                               k0: 0, k1: gx.count - 1, l0: 0, l1: gy.count - 1,
                               updateWalls: true, updateBottomColor: true)
            return true
        }

        if let rect = dirty {
            let nx = gx.count, ny = gy.count
            let stride = Self.stride(columns: grid.columns, rows: grid.rows, maxVertices: maxVertices)
            let rawK0 = rect.minI == 0 ? 0 : (rect.minI / stride) + 1
            let rawK1 = rect.maxI >= grid.columns - 1 ? nx - 1 : ((rect.maxI + stride - 1) / stride) + 1
            let rawL0 = rect.minJ == 0 ? 0 : (rect.minJ / stride) + 1
            let rawL1 = rect.maxJ >= grid.rows - 1 ? ny - 1 : ((rect.maxJ + stride - 1) / stride) + 1
            let k0 = max(0, rawK0 - 1)
            let k1 = min(nx - 1, rawK1 + 1)
            let l0 = max(0, rawL0 - 1)
            let l1 = min(ny - 1, rawL1 + 1)
            let touchesEdge = (k0 == 0 || k1 == nx - 1 || l0 == 0 || l1 == ny - 1)
            updateReliefRegion(grid: grid, thickness: thickness, datum: datum,
                               k0: k0, k1: k1, l0: l0, l1: l1,
                               updateWalls: touchesEdge, updateBottomColor: false)
            return true
        } else {
            updateReliefRegion(grid: grid, thickness: thickness, datum: datum,
                               k0: 0, k1: gx.count - 1, l0: 0, l1: gy.count - 1,
                               updateWalls: true, updateBottomColor: false)
            return true
        }
    }

    private mutating func buildFullRelief(grid: ReliefGrid, thickness: Double, datum: ReliefDatum,
                                          maxVertices: Int, appearance: StockAppearance, unitsPerInch: Double) {
        let stride = Self.stride(columns: grid.columns, rows: grid.rows, maxVertices: maxVertices)
        let xs = Self.samples(count: grid.columns, stride: stride)
        let ys = Self.samples(count: grid.rows, stride: stride)
        let nx = xs.count, ny = ys.count
        let thick = Float(max(thickness, 1e-6))
        let width = Float(grid.bounds.width), height = Float(grid.bounds.height)
        let minX = Float(grid.bounds.min.x), minY = Float(grid.bounds.min.y)

        var gx = [Float](repeating: 0, count: nx), gy = [Float](repeating: 0, count: ny)
        for k in 0..<nx {
            if k == 0 { gx[k] = 0 }
            else if k == nx - 1 { gx[k] = width }
            else { gx[k] = max(0, min(width, Float(grid.spec.surfaceX(at: xs[k])) - minX)) }
        }
        for l in 0..<ny {
            if l == 0 { gy[l] = 0 }
            else if l == ny - 1 { gy[l] = height }
            else { gy[l] = max(0, min(height, Float(grid.spec.surfaceY(at: ys[l])) - minY)) }
        }

        var invDx = [Float](repeating: 0, count: nx), invDy = [Float](repeating: 0, count: ny)
        for k in 0..<nx {
            let kl = max(0, k - 1), kr = min(nx - 1, k + 1)
            invDx[k] = 1.0 / max(gx[kr] - gx[kl], 1e-9)
        }
        for l in 0..<ny {
            let lb = max(0, l - 1), lt = min(ny - 1, l + 1)
            invDy[l] = 1.0 / max(gy[lt] - gy[lb], 1e-9)
        }

        self.cachedColumns = grid.columns
        self.cachedRows = grid.rows
        self.cachedCellSize = grid.cellSize
        self.cachedMaxVertices = maxVertices
        self.cachedThickness = thickness
        self.cachedAppearance = appearance
        self.cachedUnitsPerInch = unitsPerInch
        self.cachedReliefMode = true
        self.xs = xs; self.ys = ys
        self.gx = gx; self.gy = gy
        self.invDx = invDx; self.invDy = invDy
        self.grainTables = StockAppearance.GrainGridTables(appearance: appearance, gx: gx, gy: gy,
                                                           unitsPerInch: unitsPerInch)

        let topVerts = nx * ny
        let wallVerts = 4 * (nx + ny)
        let totalVerts = topVerts + wallVerts + 4
        let topQuads = (nx - 1) * (ny - 1)
        let wallQuads = 2 * ((nx - 1) + (ny - 1))
        let totalIndices = (topQuads + wallQuads + 1) * 6

        positions = [Float](unsafeUninitializedCapacity: totalVerts * 3) { _, count in count = totalVerts * 3 }
        normals = [Float](unsafeUninitializedCapacity: totalVerts * 3) { _, count in count = totalVerts * 3 }
        colors = [Float](unsafeUninitializedCapacity: totalVerts * 3) { _, count in count = totalVerts * 3 }
        indices = [UInt32](unsafeUninitializedCapacity: totalIndices) { _, count in count = totalIndices }

        let bandCount = ny >= 32 ? min(16, max(1, ny / 16)) : 1
        let rowsPerBand = (ny + bandCount - 1) / bandCount
        let localGX = gx, localGY = gy
        positions.withUnsafeMutableBufferPointer { posBuf in
            indices.withUnsafeMutableBufferPointer { idxBuf in
                let posPtr = SendableMutablePointer(posBuf.baseAddress!)
                let idxPtr = SendableMutablePointer(idxBuf.baseAddress!)
                parallelFor(bandCount) { band in
                    let lStart = band * rowsPerBand
                    let lEnd = min(ny, lStart + rowsPerBand)
                    for l in lStart..<lEnd {
                        let y = localGY[l]
                        let rowVert = l * nx
                        for k in 0..<nx {
                            let o = (rowVert + k) * 3
                            posPtr[o] = localGX[k]
                            posPtr[o + 1] = y
                        }
                        if l < ny - 1 {
                            let idxRowBase = l * (nx - 1) * 6
                            for k in 0..<(nx - 1) {
                                let a = UInt32(rowVert + k), b = a + 1, c = a + UInt32(nx), d = c + 1
                                let io = idxRowBase + k * 6
                                idxPtr[io] = a; idxPtr[io + 1] = b; idxPtr[io + 2] = d
                                idxPtr[io + 3] = a; idxPtr[io + 4] = d; idxPtr[io + 5] = c
                            }
                        }
                    }
                }
            }
        }

        var vCursor = topVerts
        var iCursor = topQuads * 6
        func initWall(count: Int, normal: (Float, Float, Float), flip: Bool,
                      xy: (Int) -> (Float, Float)) {
            let base = UInt32(vCursor)
            for q in 0..<count {
                let (x, y) = xy(q)
                let o0 = vCursor * 3
                positions[o0] = x; positions[o0 + 1] = y; positions[o0 + 2] = 0
                normals[o0] = normal.0; normals[o0 + 1] = normal.1; normals[o0 + 2] = normal.2
                let o1 = (vCursor + 1) * 3
                positions[o1] = x; positions[o1 + 1] = y; positions[o1 + 2] = -thick
                normals[o1] = normal.0; normals[o1 + 1] = normal.1; normals[o1 + 2] = normal.2
                vCursor += 2
            }
            for q in 0..<(count - 1) {
                let t0 = base + UInt32(2 * q), b0 = t0 + 1, t1 = t0 + 2, b1 = t0 + 3
                if flip {
                    indices[iCursor] = t0; indices[iCursor + 1] = t1; indices[iCursor + 2] = b0
                    indices[iCursor + 3] = t1; indices[iCursor + 4] = b1; indices[iCursor + 5] = b0
                } else {
                    indices[iCursor] = t0; indices[iCursor + 1] = b0; indices[iCursor + 2] = t1
                    indices[iCursor + 3] = t1; indices[iCursor + 4] = b0; indices[iCursor + 5] = b1
                }
                iCursor += 6
            }
        }
        initWall(count: nx, normal: (0, -1, 0), flip: false) { (gx[$0], 0) }
        initWall(count: nx, normal: (0, 1, 0), flip: true) { (gx[$0], height) }
        initWall(count: ny, normal: (-1, 0, 0), flip: true) { (0, gy[$0]) }
        initWall(count: ny, normal: (1, 0, 0), flip: false) { (width, gy[$0]) }

        let botBase = UInt32(vCursor)
        let botCorners: [(Float, Float)] = [(0, 0), (width, 0), (width, height), (0, height)]
        for (x, y) in botCorners {
            let o = vCursor * 3
            positions[o] = x; positions[o + 1] = y; positions[o + 2] = -thick
            normals[o] = 0; normals[o + 1] = 0; normals[o + 2] = -1
            vCursor += 1
        }
        indices[iCursor] = botBase; indices[iCursor + 1] = botBase + 2; indices[iCursor + 2] = botBase + 1
        indices[iCursor + 3] = botBase; indices[iCursor + 4] = botBase + 3; indices[iCursor + 5] = botBase + 2

        updateReliefRegion(grid: grid, thickness: thickness, datum: datum,
                           k0: 0, k1: nx - 1, l0: 0, l1: ny - 1,
                           updateWalls: true, updateBottomColor: true)
    }

    private mutating func updateReliefRegion(grid: ReliefGrid, thickness: Double, datum: ReliefDatum,
                                             k0: Int, k1: Int, l0: Int, l1: Int,
                                             updateWalls: Bool, updateBottomColor: Bool) {
        let nx = gx.count, ny = gy.count
        let cols = grid.columns
        let thick = Float(max(thickness, 1e-6))
        let invThick = 1.0 / max(thick, 1e-9)
        let appearance = cachedAppearance ?? .default
        let unitsPerInch = cachedUnitsPerInch
        let tables = grainTables ?? StockAppearance.GrainGridTables(appearance: appearance, gx: gx, gy: gy,
                                                                    unitsPerInch: unitsPerInch)
        let localXS = xs, localYS = ys
        let localInvDx = invDx, localInvDy = invDy
        let surface = appearance.surface
        let cutShallow = appearance.cutShallow
        let cutDeep = appearance.cutDeep
        let hasGrain = tables.enabled
        let rowCount = l1 - l0 + 1
        let vertCount = rowCount * (k1 - k0 + 1)
        let bandCount = (vertCount >= 8_192 && rowCount >= 16) ? min(16, max(1, rowCount / 16)) : 1
        let rowsPerBand = (rowCount + bandCount - 1) / bandCount

        grid.heights.withUnsafeBufferPointer { hBuf in
            grid.mask.withUnsafeBufferPointer { mBuf in
                positions.withUnsafeMutableBufferPointer { posBuf in
                    normals.withUnsafeMutableBufferPointer { normBuf in
                        colors.withUnsafeMutableBufferPointer { colBuf in
                            let hPtr = SendablePointer(hBuf.baseAddress!)
                            let mPtr = SendablePointer(mBuf.baseAddress!)
                            let pPtr = SendableMutablePointer(posBuf.baseAddress!)
                            let nPtr = SendableMutablePointer(normBuf.baseAddress!)
                            let cPtr = SendableMutablePointer(colBuf.baseAddress!)

                            @inline(__always)
                            let sampleDepth: @Sendable (Int) -> Float = { idx in
                                let h = mPtr[idx] != 0 ? Double(hPtr[idx]) : 0.0
                                return Float(datum.depth(forHeight: h))
                            }

                            parallelFor(bandCount) { band in
                                let rStart = l0 + band * rowsPerBand
                                let rEnd = min(l1, rStart + rowsPerBand - 1)
                                guard rStart <= rEnd else { return }

                                for l in rStart...rEnd {
                                    let yRow = localYS[l] * cols
                                    let yRowB = localYS[max(0, l - 1)] * cols
                                    let yRowT = localYS[min(ny - 1, l + 1)] * cols
                                    let iDy = localInvDy[l]
                                    let vertRow = l * nx

                                    for k in k0...k1 {
                                        let xCell = localXS[k]
                                        let cellIdx = yRow + xCell
                                        let d = sampleDepth(cellIdx)
                                        let o = (vertRow + k) * 3
                                        pPtr[o + 2] = -d

                                        let dl = sampleDepth(yRow + localXS[max(0, k - 1)])
                                        let dr = sampleDepth(yRow + localXS[min(nx - 1, k + 1)])
                                        let db = sampleDepth(yRowB + xCell)
                                        let dt = sampleDepth(yRowT + xCell)
                                        let nxVal = (dr - dl) * localInvDx[k]
                                        let nyVal = (dt - db) * iDy
                                        let invLen = 1.0 / (nxVal * nxVal + nyVal * nyVal + 1.0).squareRoot()
                                        nPtr[o] = nxVal * invLen
                                        nPtr[o + 1] = nyVal * invLen
                                        nPtr[o + 2] = invLen

                                        let t = min(max(d * invThick, 0), 1)
                                        let base: RGBColor
                                        if mPtr[cellIdx] == 0 {
                                            base = surface.mixed(with: cutDeep, 0.35)
                                        } else {
                                            base = surface.mixed(with: cutShallow, min(1, t * 0.85))
                                        }
                                        let c = hasGrain
                                            ? RGBColor(base.r * tables.factor(k: k, l: l, depth: d),
                                                       base.g * tables.factor(k: k, l: l, depth: d),
                                                       base.b * tables.factor(k: k, l: l, depth: d))
                                            : base
                                        cPtr[o] = c.r; cPtr[o + 1] = c.g; cPtr[o + 2] = c.b
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        if updateWalls {
            let width = Float(grid.bounds.width), height = Float(grid.bounds.height)
            var vCursor = nx * ny
            @inline(__always)
            func cellDepth(_ xIdx: Int, _ yIdx: Int) -> Float {
                let k = yIdx * cols + xIdx
                let h = grid.mask[k] != 0 ? Double(grid.heights[k]) : 0.0
                return Float(datum.depth(forHeight: h))
            }
            @inline(__always)
            func setWallVertex(_ v: Int, x: Float, y: Float, z: Float) {
                let o = v * 3
                positions[o + 2] = z
                let c = appearance.sideColor(x: Double(x), y: Double(y), z: Double(z), unitsPerInch: unitsPerInch)
                colors[o] = c.r; colors[o + 1] = c.g; colors[o + 2] = c.b
            }
            for k in 0..<nx {
                let d = cellDepth(xs[k], ys[0])
                setWallVertex(vCursor, x: gx[k], y: 0, z: -d)
                setWallVertex(vCursor + 1, x: gx[k], y: 0, z: -thick)
                vCursor += 2
            }
            for k in 0..<nx {
                let d = cellDepth(xs[k], ys[ny - 1])
                setWallVertex(vCursor, x: gx[k], y: height, z: -d)
                setWallVertex(vCursor + 1, x: gx[k], y: height, z: -thick)
                vCursor += 2
            }
            for l in 0..<ny {
                let d = cellDepth(xs[0], ys[l])
                setWallVertex(vCursor, x: 0, y: gy[l], z: -d)
                setWallVertex(vCursor + 1, x: 0, y: gy[l], z: -thick)
                vCursor += 2
            }
            for l in 0..<ny {
                let d = cellDepth(xs[nx - 1], ys[l])
                setWallVertex(vCursor, x: width, y: gy[l], z: -d)
                setWallVertex(vCursor + 1, x: width, y: gy[l], z: -thick)
                vCursor += 2
            }
        }

        if updateBottomColor {
            let botStart = nx * ny + 4 * (nx + ny)
            let c = appearance.side
            for q in 0..<4 {
                let o = (botStart + q) * 3
                colors[o] = c.r; colors[o + 1] = c.g; colors[o + 2] = c.b
            }
        }
    }
}
