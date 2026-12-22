import CADCore
import Foundation

/// 3D rest machining: where a smaller finishing tool still has material to cut after a larger
/// tool finished the same surface.
///
/// On the heightmap grid: the larger tool's drop depth at every cell gives the surface it leaves
/// behind (the upper envelope of its tip shape over all grid positions); the smaller tool is then
/// dropped onto both that surface and the model. Cells where it would sit deeper on the model by
/// more than `threshold` need rest machining. The mask is grown by `margin` (so passes overlap the
/// edges), contoured and clipped to the boundary.
///
/// All grid passes use the drop-cutter's rule (each cell square is reached at its point nearest
/// the tool axis), so the same tool dropped onto the surface it left lands exactly where it was.
enum ReliefRest {
    static func region(map: ReliefHeightmap, boundary: [[Vec2]], tool: Tool, previousTool: Tool, margin: Double,
                       threshold: Double, tolerance: Double) -> [[Vec2]] {
        let cols = map.columns, rows = map.rows
        guard cols > 0, rows > 0 else { return [] }
        let bigOffsets = offsets(CutterProfile(tool: previousTool), cellSize: map.cellSize)
        let smallOffsets = offsets(CutterProfile(tool: tool), cellSize: map.cellSize)

        let bigTip = sweep(map.depths, cols: cols, rows: rows, offsets: bigOffsets, deepest: false)
        // Surface left by the larger tool, never deeper than the model.
        var left = sweep(bigTip, cols: cols, rows: rows, offsets: bigOffsets, deepest: true)
        for n in left.indices { left[n] = min(left[n], map.depths[n]) }
        let onModel = sweep(map.depths, cols: cols, rows: rows, offsets: smallOffsets, deepest: false)
        let onLeft = sweep(left, cols: cols, rows: rows, offsets: smallOffsets, deepest: false)

        var mask = ReliefHeightmap(origin: map.origin, cellSize: map.cellSize, columns: cols, rows: rows, baseDepth: 0)
        var any = false
        for n in mask.depths.indices where onModel[n] > onLeft[n] + threshold { mask.depths[n] = -1; any = true }
        guard any else { return [] }
        // Grow the mask: the minimum of -mask within `margin` is -1 near any rest cell.
        var grown = mask.eroded(radius: max(0, margin))
        for n in grown.depths.indices { grown.depths[n] = -grown.depths[n] }
        let rest = Polygon2D.region(fromLoops: MarchingSquares.loops(grown, threshold: 0.5))
        let clip = Polygon2D.region(fromLoops: boundary)
        return GeomKernel.boolean(.intersection, subject: rest, clip: clip, fillRule: .evenOdd)
            .filter { $0.count > 2 && abs(Polygon2D.signedArea($0)) > tolerance * tolerance }
    }

    /// Cell offsets a cutter centred on a cell reaches, with the cutter surface height at each
    /// cell square's nearest point.
    static func offsets(_ cutter: CutterProfile, cellSize cs: Double) -> [(di: Int, dj: Int, h: Double)] {
        let k = Int(ceil((cutter.radius + cs / 2) / cs))
        var out: [(di: Int, dj: Int, h: Double)] = []
        for dj in -k...k {
            for di in -k...k {
                let dx = max(0, Double(abs(di)) * cs - cs / 2), dy = max(0, Double(abs(dj)) * cs - cs / 2)
                let r = (dx * dx + dy * dy).squareRoot()
                if r <= cutter.radius + 1e-12 { out.append((di, dj, cutter.height(at: r))) }
            }
        }
        return out
    }

    private struct OffsetEntry: Sendable {
        let di: Int, dj: Int, h: Double
    }

    /// `deepest == false`: drop depth of the cutter at every cell, min over offsets of
    /// `v[c + o] + h(o)`. `deepest == true`: envelope of tool tips `v`, max over offsets of
    /// `v[c + o] - h(o)`. Cells outside the grid are ignored.
    ///
    /// Cache-blocked across horizontal row bands and parallelised across cores with SIMD2<Double>
    /// so each band's working slice stays hot in L1/L2 cache instead of streaming the full grid
    /// once per offset.
    static func sweep(_ v: [Double], cols: Int, rows: Int, offsets: [(di: Int, dj: Int, h: Double)],
                      deepest: Bool) -> [Double] {
        guard cols > 0, rows > 0, !offsets.isEmpty else {
            return [Double](repeating: deepest ? -.infinity : .infinity, count: v.count)
        }
        let entries = offsets.map { OffsetEntry(di: $0.di, dj: $0.dj, h: $0.h) }
        let out = [Double](unsafeUninitializedCapacity: v.count) { buf, initializedCount in
            let initVal: Double = deepest ? -.infinity : .infinity
            let dstPtr = SendableMutablePointer(buf.baseAddress!)
            v.withUnsafeBufferPointer { srcBuf in
                let srcPtr = SendablePointer(srcBuf.baseAddress!)
                // Choose row block height so each block's destination rows fit comfortably in L1/L2 (~64 KB).
                let blockRows = max(8, min(64, max(1, 8192 / max(cols, 1))))
                let numBlocks = (rows + blockRows - 1) / blockRows
                parallelFor(numBlocks) { block in
                    let jStart = block * blockRows
                    let jEnd = min(rows, jStart + blockRows)
                    // Initialise this block's rows once while hot in cache.
                    let startIdx = jStart * cols
                    let endIdx = jEnd * cols
                    for idx in startIdx..<endIdx { dstPtr[idx] = initVal }

                    if deepest {
                        for o in entries {
                            let i0 = max(0, -o.di), i1 = min(cols, cols - o.di)
                            let r0 = max(jStart, -o.dj), r1 = min(jEnd, rows - o.dj)
                            guard i0 < i1, r0 < r1 else { continue }
                            let shift = o.dj * cols + o.di
                            let h = o.h
                            let hVec = SIMD4<Double>(repeating: h)
                            for j in r0..<r1 {
                                let row = j * cols
                                var c = row + i0
                                let cEnd = row + i1
                                let cVecEnd = cEnd - 3
                                while c < cVecEnd {
                                    let sp = srcPtr.pointer + (c + shift)
                                    let dp = dstPtr.pointer + c
                                    let s = SIMD4<Double>(sp[0], sp[1], sp[2], sp[3]) - hVec
                                    let d = SIMD4<Double>(dp[0], dp[1], dp[2], dp[3])
                                    let m = pointwiseMax(d, s)
                                    dp[0] = m[0]; dp[1] = m[1]; dp[2] = m[2]; dp[3] = m[3]
                                    c += 4
                                }
                                while c < cEnd {
                                    let cand = srcPtr[c + shift] - h
                                    if cand > dstPtr[c] { dstPtr[c] = cand }
                                    c += 1
                                }
                            }
                        }
                    } else {
                        for o in entries {
                            let i0 = max(0, -o.di), i1 = min(cols, cols - o.di)
                            let r0 = max(jStart, -o.dj), r1 = min(jEnd, rows - o.dj)
                            guard i0 < i1, r0 < r1 else { continue }
                            let shift = o.dj * cols + o.di
                            let h = o.h
                            let hVec = SIMD4<Double>(repeating: h)
                            for j in r0..<r1 {
                                let row = j * cols
                                var c = row + i0
                                let cEnd = row + i1
                                let cVecEnd = cEnd - 3
                                while c < cVecEnd {
                                    let sp = srcPtr.pointer + (c + shift)
                                    let dp = dstPtr.pointer + c
                                    let s = SIMD4<Double>(sp[0], sp[1], sp[2], sp[3]) + hVec
                                    let d = SIMD4<Double>(dp[0], dp[1], dp[2], dp[3])
                                    let m = pointwiseMin(d, s)
                                    dp[0] = m[0]; dp[1] = m[1]; dp[2] = m[2]; dp[3] = m[3]
                                    c += 4
                                }
                                while c < cEnd {
                                    let cand = srcPtr[c + shift] + h
                                    if cand < dstPtr[c] { dstPtr[c] = cand }
                                    c += 1
                                }
                            }
                        }
                    }
                }
            }
            initializedCount = v.count
        }
        return out
    }
}
