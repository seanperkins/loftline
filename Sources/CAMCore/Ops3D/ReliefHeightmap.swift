import CADCore
import Foundation

/// Regular grid of model surface depths (below the material top, positive = deeper).
///
/// Cell (i, j) is the square of side `cellSize` centred on `position(i, j)` and stores the
/// SHALLOWEST model depth anywhere inside that square (not just at its centre), so a cutter
/// that clears every cell square it overlaps can never gouge the model — whatever the
/// resolution. Cells the model does not cover hold `baseDepth` (the model's bottom plane).
public struct ReliefHeightmap: Sendable {
    /// Material-frame position of the centre of cell (0, 0).
    public var origin: Vec2
    public var cellSize: Double
    public var columns: Int
    public var rows: Int
    public var baseDepth: Double
    /// Row-major depths, `columns * rows`.
    public var depths: [Double]

    /// Hard cap on grid size so a silly resolution cannot exhaust memory.
    public static let maxCells = 30_000_000

    public init(origin: Vec2, cellSize: Double, columns: Int, rows: Int, baseDepth: Double,
                initialDepth: Double? = nil) {
        self.origin = origin; self.cellSize = cellSize; self.columns = columns; self.rows = rows
        self.baseDepth = baseDepth
        depths = Array(repeating: initialDepth ?? baseDepth, count: columns * rows)
    }

    public subscript(i: Int, j: Int) -> Double {
        get { depths[j * columns + i] }
        set { depths[j * columns + i] = newValue }
    }

    public func position(_ i: Int, _ j: Int) -> Vec2 {
        Vec2(origin.x + Double(i) * cellSize, origin.y + Double(j) * cellSize)
    }

    /// Shallowest model point (min depth).
    public var minDepth: Double { depths.min() ?? baseDepth }
    /// Deepest model point (max depth).
    public var maxDepth: Double { depths.max() ?? baseDepth }

    /// Rasterises `model` over `area` (material frame) at `cellSize`.
    public static func rasterize(_ model: PlacedModel, over area: Rect2, cellSize: Double) throws -> ReliefHeightmap {
        try rasterize([model], over: area, cellSize: cellSize)
    }

    /// Composite heightmap of several models: each cell keeps the shallowest point of any model
    /// (a union of the solids). Cells no model covers hold the deepest model bottom plane.
    public static func rasterize(_ models: [PlacedModel], over area: Rect2, cellSize: Double) throws -> ReliefHeightmap {
        guard cellSize > 0, cellSize.isFinite else { throw CAMError.invalidParameter("Heightmap resolution must be > 0") }
        guard !area.isEmpty, !models.isEmpty else { throw CAMError.noGeometry }
        let cols = Int(ceil(area.width / cellSize)) + 1
        let rows = Int(ceil(area.height / cellSize)) + 1
        guard cols * rows <= maxCells else {
            throw CAMError.invalidParameter("Heightmap resolution too fine (\(cols)x\(rows) cells)")
        }
        var map = ReliefHeightmap(origin: area.min, cellSize: cellSize, columns: cols, rows: rows,
                                  baseDepth: models.map(\.depth).max()!)

        let invCS = 1.0 / cellSize
        var totalTris = 0
        for m in models { totalTris += m.mesh.indices.count / 3 }
        var tris: [TriangleRasterizer.PreparedTriangle] = []
        tris.reserveCapacity(totalTris)

        for model in models {
            let depthOf = model.depthMapper()
            let verts = model.mesh.vertices.map { v in Vec3(model.materialXY(v), z: depthOf(v.z)) }
            let idx = model.mesh.indices
            var t = 0
            while t + 2 < idx.count {
                if let tri = TriangleRasterizer.PreparedTriangle(
                    a: verts[Int(idx[t])],
                    b: verts[Int(idx[t + 1])],
                    c: verts[Int(idx[t + 2])],
                    origin: area.min, invCS: invCS, cols: cols, rows: rows
                ) {
                    tris.append(tri)
                }
                t += 3
            }
        }
        guard !tris.isEmpty else { return map }

        let originX = area.min.x
        let originY = area.min.y
        let half = cellSize * 0.5

        // Parallelise across horizontal row bands when the grid and triangle count justify it.
        let bandCount = (rows >= 64 && tris.count >= 64) ? min(16, max(1, rows / 32)) : 1
        if bandCount == 1 {
            map.depths.withUnsafeMutableBufferPointer { buf in
                let base = buf.baseAddress!
                for tri in tris {
                    for j in tri.j0...tri.j1 {
                        let cy = originY + Double(j) * cellSize
                        let by0 = cy - half, by1 = cy + half
                        let rowBase = j * cols
                        for i in tri.i0...tri.i1 {
                            let k = rowBase + i
                            if base[k] <= tri.triMin { continue }
                            let cx = originX + Double(i) * cellSize
                            if let d = tri.minDepthInBox(cx - half, cx + half, by0, by1), d < base[k] {
                                base[k] = d
                            }
                        }
                    }
                }
            }
        } else {
            let rowsPerBand = (rows + bandCount - 1) / bandCount
            var bins = [[Int]](repeating: [], count: bandCount)
            for ti in tris.indices {
                let tri = tris[ti]
                let b0 = tri.j0 / rowsPerBand
                let b1 = min(bandCount - 1, tri.j1 / rowsPerBand)
                for b in b0...b1 { bins[b].append(ti) }
            }
            let immutableTris = tris
            let immutableBins = bins
            map.depths.withUnsafeMutableBufferPointer { buf in
                let ptr = SendableMutablePointer(buf.baseAddress!)
                parallelFor(bandCount) { band in
                    let jStart = band * rowsPerBand
                    let jEnd = min(rows - 1, jStart + rowsPerBand - 1)
                    guard jStart <= jEnd else { return }
                    let bin = immutableBins[band]
                    for ti in bin {
                        let tri = immutableTris[ti]
                        let r0 = max(jStart, tri.j0)
                        let r1 = min(jEnd, tri.j1)
                        for j in r0...r1 {
                            let cy = originY + Double(j) * cellSize
                            let by0 = cy - half, by1 = cy + half
                            let rowBase = j * cols
                            for i in tri.i0...tri.i1 {
                                let k = rowBase + i
                                if ptr[k] <= tri.triMin { continue }
                                let cx = originX + Double(i) * cellSize
                                if let d = tri.minDepthInBox(cx - half, cx + half, by0, by1), d < ptr[k] {
                                    ptr[k] = d
                                }
                            }
                        }
                    }
                }
            }
        }
        return map
    }
}
