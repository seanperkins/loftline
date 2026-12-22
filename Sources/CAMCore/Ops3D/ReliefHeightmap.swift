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

    public init(origin: Vec2, cellSize: Double, columns: Int, rows: Int, baseDepth: Double) {
        self.origin = origin; self.cellSize = cellSize; self.columns = columns; self.rows = rows
        self.baseDepth = baseDepth
        depths = Array(repeating: baseDepth, count: columns * rows)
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

    /// Precomputed triangle data for zero-allocation exact cell-box rasterisation.
    private struct PreparedTriangle: Sendable {
        let v0: Vec3, v1: Vec3, v2: Vec3
        let minX: Double, maxX: Double, minY: Double, maxY: Double
        let triMin: Double, triMax: Double
        let i0: Int, i1: Int, j0: Int, j1: Int
        let isPlanar: Bool
        // Plane z(x, y) = dzdx * x + dzdy * y + zConst (when isPlanar).
        let dzdx: Double, dzdy: Double, zConst: Double
        // Oriented (CCW) unit-length-normalised edge equations: ea*x + eb*y + ec >= 0 inside.
        let e0a: Double, e0b: Double, e0c: Double
        let e1a: Double, e1b: Double, e1c: Double
        let e2a: Double, e2b: Double, e2c: Double

        @inline(__always)
        init?(a: Vec3, b: Vec3, c: Vec3, origin: Vec2, invCS: Double, cols: Int, rows: Int) {
            let minX = min(a.x, min(b.x, c.x))
            let maxX = max(a.x, max(b.x, c.x))
            let minY = min(a.y, min(b.y, c.y))
            let maxY = max(a.y, max(b.y, c.y))
            let i0 = max(0, Int(floor((minX - origin.x) * invCS + 0.5)))
            let i1 = min(cols - 1, Int(floor((maxX - origin.x) * invCS + 0.5)))
            let j0 = max(0, Int(floor((minY - origin.y) * invCS + 0.5)))
            let j1 = min(rows - 1, Int(floor((maxY - origin.y) * invCS + 0.5)))
            guard i0 <= i1, j0 <= j1 else { return nil }

            let rawArea2 = (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x)
            let p0 = a
            let p1 = rawArea2 < 0 ? c : b
            let p2 = rawArea2 < 0 ? b : c
            let area2 = abs(rawArea2)

            self.v0 = p0; self.v1 = p1; self.v2 = p2
            self.minX = minX; self.maxX = maxX; self.minY = minY; self.maxY = maxY
            self.triMin = min(p0.z, min(p1.z, p2.z))
            self.triMax = max(p0.z, max(p1.z, p2.z))
            self.i0 = i0; self.i1 = i1; self.j0 = j0; self.j1 = j1

            if area2 > 1e-18 {
                self.isPlanar = true
                let invArea = 1.0 / area2
                let e1x = p1.x - p0.x, e1y = p1.y - p0.y, e1z = p1.z - p0.z
                let e2x = p2.x - p0.x, e2y = p2.y - p0.y, e2z = p2.z - p0.z
                let dzdx = (e1z * e2y - e2z * e1y) * invArea
                let dzdy = (e2z * e1x - e1z * e2x) * invArea
                self.dzdx = dzdx
                self.dzdy = dzdy
                self.zConst = p0.z - dzdx * p0.x - dzdy * p0.y

                // Edge p -> q for CCW triangle has inward normal (p.y - q.y, q.x - p.x).
                @inline(__always)
                func edgeEq(_ p: Vec3, _ q: Vec3) -> (Double, Double, Double) {
                    let a = p.y - q.y
                    let b = q.x - p.x
                    let len = (a * a + b * b).squareRoot()
                    let inv = len > 1e-18 ? 1.0 / len : 1.0
                    let na = a * inv, nb = b * inv
                    return (na, nb, -(na * p.x + nb * p.y))
                }
                (self.e0a, self.e0b, self.e0c) = edgeEq(p0, p1)
                (self.e1a, self.e1b, self.e1c) = edgeEq(p1, p2)
                (self.e2a, self.e2b, self.e2c) = edgeEq(p2, p0)
            } else {
                self.isPlanar = false
                self.dzdx = 0; self.dzdy = 0; self.zConst = 0
                self.e0a = 0; self.e0b = 0; self.e0c = 0
                self.e1a = 0; self.e1b = 0; self.e1c = 0
                self.e2a = 0; self.e2b = 0; self.e2c = 0
            }
        }

        /// Exact minimum depth of this triangle clipped to `[bx0, bx1] x [by0, by1]`, or nil if disjoint.
        @inline(__always)
        func minDepthInBox(_ bx0: Double, _ bx1: Double, _ by0: Double, _ by1: Double) -> Double? {
            // Fast path 1: triangle completely inside the cell box.
            if minX >= bx0 && maxX <= bx1 && minY >= by0 && maxY <= by1 {
                return triMin
            }
            if isPlanar {
                let eps = 1e-12
                // Edge 0 min/max over the cell box.
                let e0xMin = e0a >= 0 ? e0a * bx0 : e0a * bx1
                let e0xMax = e0a >= 0 ? e0a * bx1 : e0a * bx0
                let e0yMin = e0b >= 0 ? e0b * by0 : e0b * by1
                let e0yMax = e0b >= 0 ? e0b * by1 : e0b * by0
                if e0xMax + e0yMax + e0c < -eps { return nil }

                let e1xMin = e1a >= 0 ? e1a * bx0 : e1a * bx1
                let e1xMax = e1a >= 0 ? e1a * bx1 : e1a * bx0
                let e1yMin = e1b >= 0 ? e1b * by0 : e1b * by1
                let e1yMax = e1b >= 0 ? e1b * by1 : e1b * by0
                if e1xMax + e1yMax + e1c < -eps { return nil }

                let e2xMin = e2a >= 0 ? e2a * bx0 : e2a * bx1
                let e2xMax = e2a >= 0 ? e2a * bx1 : e2a * bx0
                let e2yMin = e2b >= 0 ? e2b * by0 : e2b * by1
                let e2yMax = e2b >= 0 ? e2b * by1 : e2b * by0
                if e2xMax + e2yMax + e2c < -eps { return nil }

                // Fast path 2: entire cell box is inside the triangle.
                if e0xMin + e0yMin + e0c >= 0 && e1xMin + e1yMin + e1c >= 0 && e2xMin + e2yMin + e2c >= 0 {
                    let x = dzdx >= 0 ? bx0 : bx1
                    let y = dzdy >= 0 ? by0 : by1
                    return min(max(dzdx * x + dzdy * y + zConst, triMin), triMax)
                }

                // Boundary cell: minimum of a linear function over (triangle ∩ box) lies at a
                // vertex of the clipped polygon, which is one of:
                // (a) a triangle vertex inside the box,
                // (b) a box corner inside the triangle, or
                // (c) an intersection of a triangle edge with a box side.
                var best = Double.infinity

                // (a) Triangle vertices inside the box.
                if v0.x >= bx0 && v0.x <= bx1 && v0.y >= by0 && v0.y <= by1 { best = min(best, v0.z) }
                if v1.x >= bx0 && v1.x <= bx1 && v1.y >= by0 && v1.y <= by1 { best = min(best, v1.z) }
                if v2.x >= bx0 && v2.x <= bx1 && v2.y >= by0 && v2.y <= by1 { best = min(best, v2.z) }

                // (b) Box corners inside the triangle.
                @inline(__always)
                func testCorner(_ x: Double, _ y: Double) {
                    if e0a * x + e0b * y + e0c >= -eps &&
                       e1a * x + e1b * y + e1c >= -eps &&
                       e2a * x + e2b * y + e2c >= -eps {
                        let z = min(max(dzdx * x + dzdy * y + zConst, triMin), triMax)
                        if z < best { best = z }
                    }
                }
                testCorner(bx0, by0)
                testCorner(bx1, by0)
                testCorner(bx0, by1)
                testCorner(bx1, by1)

                // (c) Triangle edges clipped to the box (Liang–Barsky).
                if let z = Self.clipEdgeMinZ(v0, v1, bx0, bx1, by0, by1), z < best { best = z }
                if let z = Self.clipEdgeMinZ(v1, v2, bx0, bx1, by0, by1), z < best { best = z }
                if let z = Self.clipEdgeMinZ(v2, v0, bx0, bx1, by0, by1), z < best { best = z }

                return best.isFinite ? best : nil
            } else {
                // Vertical or collinear triangle in XY: its clip against the box is the union of
                // its three edges clipped to the box.
                var best = Double.infinity
                if let z = Self.clipEdgeMinZ(v0, v1, bx0, bx1, by0, by1), z < best { best = z }
                if let z = Self.clipEdgeMinZ(v1, v2, bx0, bx1, by0, by1), z < best { best = z }
                if let z = Self.clipEdgeMinZ(v2, v0, bx0, bx1, by0, by1), z < best { best = z }
                return best.isFinite ? best : nil
            }
        }

        /// Liang–Barsky clip of segment `p -> q` against `[bx0, bx1] x [by0, by1]`; returns the
        /// minimum Z along the clipped segment, or nil if disjoint.
        @inline(__always)
        private static func clipEdgeMinZ(_ p: Vec3, _ q: Vec3, _ bx0: Double, _ bx1: Double,
                                         _ by0: Double, _ by1: Double) -> Double? {
            let dx = q.x - p.x
            let dy = q.y - p.y
            let eps = 1e-12
            var t0 = 0.0
            var t1 = 1.0

            @inline(__always)
            func clipSlab(_ denom: Double, _ numer: Double) -> Bool {
                if denom == 0 {
                    return numer >= -eps
                }
                let t = numer / denom
                if denom < 0 {
                    if t > t1 + eps { return false }
                    if t > t0 { t0 = t }
                } else {
                    if t < t0 - eps { return false }
                    if t < t1 { t1 = t }
                }
                return true
            }

            guard clipSlab(-dx, p.x - bx0),
                  clipSlab(dx, bx1 - p.x),
                  clipSlab(-dy, p.y - by0),
                  clipSlab(dy, by1 - p.y) else { return nil }
            let ct0 = min(max(t0, 0.0), 1.0)
            let ct1 = min(max(t1, 0.0), 1.0)
            let dz = q.z - p.z
            let z0 = p.z + dz * ct0
            let z1 = p.z + dz * ct1
            return z0 < z1 ? z0 : z1
        }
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
        var tris: [PreparedTriangle] = []
        tris.reserveCapacity(totalTris)

        for model in models {
            let depthOf = model.depthMapper()
            let verts = model.mesh.vertices.map { v in Vec3(model.materialXY(v), z: depthOf(v.z)) }
            let idx = model.mesh.indices
            var t = 0
            while t + 2 < idx.count {
                if let tri = PreparedTriangle(a: verts[Int(idx[t])],
                                              b: verts[Int(idx[t + 1])],
                                              c: verts[Int(idx[t + 2])],
                                              origin: area.min, invCS: invCS, cols: cols, rows: rows) {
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
