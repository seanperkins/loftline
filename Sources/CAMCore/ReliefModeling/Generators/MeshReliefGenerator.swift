import CADCore
import Foundation

/// Imported 3D mesh relief generator mapping full vertex Z bounds `[zMin, zMax]` onto `[0, baseHeightZ]`
/// before rasterization.
enum MeshReliefGenerator {
    static func generate(source: MeshRelief, componentID: UUID, componentName: String,
                         spec: ReliefGridSpec,
                         strictForCAM: Bool) throws -> (grid: ReliefGrid, diagnostics: [ReliefDiagnostic]) {
        var diagnostics: [ReliefDiagnostic] = []
        var grid = ReliefGrid(spec: spec)

        guard source.mesh.triangleCount > 0, let b = source.mesh.bounds else {
            try ReliefGeneratorSupport.failOrDiagnose(
                "Component \"\(componentName)\" has an empty 3D mesh.",
                componentID: componentID, componentName: componentName,
                strictForCAM: strictForCAM, diagnostics: &diagnostics
            )
            return (grid, diagnostics)
        }

        let xSpan = b.max.x - b.min.x
        let ySpan = b.max.y - b.min.y
        let zSpan = b.max.z - b.min.z
        let rect = source.baseRect
        let baseH = source.baseHeightZ

        let mappedVerts: [Vec3] = source.mesh.vertices.map { v in
            let mx = rect.min.x + (xSpan > 1e-12 ? (v.x - b.min.x) / xSpan : 0.5) * rect.width
            let my = rect.min.y + (ySpan > 1e-12 ? (v.y - b.min.y) / ySpan : 0.5) * rect.height
            let mz = zSpan > 1e-12 ? ((v.z - b.min.z) / zSpan) * baseH : baseH
            return Vec3(mx, my, mz)
        }

        let cols = spec.columns, rows = spec.rows
        let cs = spec.cellSize, invCS = 1.0 / cs
        let ox = spec.origin.x, oy = spec.origin.y
        let idx = source.mesh.indices

        var tris: [TriangleRasterizer.PreparedTriangle] = []
        tris.reserveCapacity(source.mesh.triangleCount)
        var t = 0
        while t + 2 < idx.count {
            if let tri = TriangleRasterizer.PreparedTriangle(
                a: mappedVerts[Int(idx[t])],
                b: mappedVerts[Int(idx[t + 1])],
                c: mappedVerts[Int(idx[t + 2])],
                origin: spec.origin, invCS: invCS, cols: cols, rows: rows
            ) {
                tris.append(tri)
            }
            t += 3
        }
        guard !tris.isEmpty else { return (grid, diagnostics) }

        let bandCount = (rows >= 64 && tris.count >= 64) ? min(16, max(1, rows / 32)) : 1
        if bandCount == 1 {
            grid.heights.withUnsafeMutableBufferPointer { hBuf in
                grid.mask.withUnsafeMutableBufferPointer { mBuf in
                    let hPtr = hBuf.baseAddress!
                    let mPtr = mBuf.baseAddress!
                    for tri in tris {
                        tri.rasterizeMaxHeight(into: hPtr, mask: mPtr, originX: ox, originY: oy, cellSize: cs, cols: cols)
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
            let eps = max(1e-9, cs * 1e-6)
            grid.heights.withUnsafeMutableBufferPointer { hBuf in
                grid.mask.withUnsafeMutableBufferPointer { mBuf in
                    let hPtr = SendableMutablePointer(hBuf.baseAddress!)
                    let mPtr = SendableMutablePointer(mBuf.baseAddress!)
                    parallelFor(bandCount) { band in
                        let jStart = band * rowsPerBand
                        let jEnd = min(rows - 1, jStart + rowsPerBand - 1)
                        guard jStart <= jEnd else { return }
                        for ti in immutableBins[band] {
                            let tri = immutableTris[ti]
                            guard tri.isPlanar else { continue }
                            let r0 = max(jStart, tri.j0)
                            let r1 = min(jEnd, tri.j1)
                            for j in r0...r1 {
                                let cy = oy + Double(j) * cs
                                let rowBase = j * cols
                                for i in tri.i0...tri.i1 {
                                    let cx = ox + Double(i) * cs
                                    if let h = tri.heightAtPoint(cx, cy, eps: eps) {
                                        let k = rowBase + i
                                        let hf = Float(h)
                                        if mPtr[k] == 0 || hf > hPtr[k] {
                                            hPtr[k] = hf
                                            mPtr[k] = 1
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        return (grid, diagnostics)
    }
}
