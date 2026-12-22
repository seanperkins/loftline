import CADCore
import Foundation

/// Canonical 16-bit RG8+A8 PNG depth-map relief generator.
enum DepthMapReliefGenerator {
    static func generate(source: DepthMapRelief, componentID: UUID, componentName: String,
                         spec: ReliefGridSpec,
                         strictForCAM: Bool) throws -> (grid: ReliefGrid, diagnostics: [ReliefDiagnostic]) {
        var diagnostics: [ReliefDiagnostic] = []
        var grid = ReliefGrid(spec: spec)

        guard let decoded = RasterCodec.decodeRGBA8PNG(from: source.png.data, maxPixels: ReliefModel.maxDepthMapPixels),
              decoded.width == source.pixelWidth, decoded.height == source.pixelHeight else {
            try ReliefGeneratorSupport.failOrDiagnose(
                "Component \"\(componentName)\" has an undecodable or mismatched depth-map PNG.",
                componentID: componentID, componentName: componentName,
                strictForCAM: strictForCAM, diagnostics: &diagnostics
            )
            return (grid, diagnostics)
        }

        let pw = decoded.width, ph = decoded.height
        let rgba = decoded.rgba
        let rect = source.rect
        let cols = spec.columns, rows = spec.rows
        let ox = spec.origin.x, oy = spec.origin.y
        let cs = spec.cellSize, invCS = 1.0 / cs

        let fi0 = (rect.min.x - ox) * invCS
        let fi1 = (rect.max.x - ox) * invCS
        let fj0 = (rect.min.y - oy) * invCS
        let fj1 = (rect.max.y - oy) * invCS
        if fi1 < 0 || fi0 > Double(cols - 1) || fj1 < 0 || fj0 > Double(rows - 1) { return (grid, diagnostics) }
        let i0 = SafeInt.clampedFloor(fi0, min: 0, max: cols - 1)
        let i1 = SafeInt.clampedCeil(fi1, min: 0, max: cols - 1)
        let j0 = SafeInt.clampedFloor(fj0, min: 0, max: rows - 1)
        let j1 = SafeInt.clampedCeil(fj1, min: 0, max: rows - 1)
        guard i0 <= i1, j0 <= j1 else { return (grid, diagnostics) }

        let invRectW = 1.0 / rect.width
        let invRectH = 1.0 / rect.height
        let invert = source.invert
        let zHeight = source.zHeight
        let inv65535 = 1.0 / 65_535.0
        let rowCount = j1 - j0 + 1
        let bandCount = rowCount >= 64 ? min(16, max(1, rowCount / 32)) : 1
        let rowsPerBand = (rowCount + bandCount - 1) / bandCount

        grid.heights.withUnsafeMutableBufferPointer { hBuf in
            grid.mask.withUnsafeMutableBufferPointer { mBuf in
                rgba.withUnsafeBufferPointer { pxBuf in
                    let hPtr = SendableMutablePointer(hBuf.baseAddress!)
                    let mPtr = SendableMutablePointer(mBuf.baseAddress!)
                    let pPtr = SendablePointer(pxBuf.baseAddress!)
                    parallelFor(bandCount) { band in
                        let rStart = j0 + band * rowsPerBand
                        let rEnd = min(j1, rStart + rowsPerBand - 1)
                        guard rStart <= rEnd else { return }
                        for j in rStart...rEnd {
                            let cy = oy + Double(j) * cs
                            if cy < rect.min.y || cy > rect.max.y { continue }
                            // Top of PNG (py = 0) maps to rect.max.y so image is upright in Y-up material frame.
                            let fy = ((rect.max.y - cy) * invRectH) * Double(ph) - 0.5
                            let py0 = Int(floor(fy))
                            let ty = fy - Double(py0)
                            let rowBase = j * cols

                            for i in i0...i1 {
                                let cx = ox + Double(i) * cs
                                if cx < rect.min.x || cx > rect.max.x { continue }
                                let fx = ((cx - rect.min.x) * invRectW) * Double(pw) - 0.5
                                let px0 = Int(floor(fx))
                                let tx = fx - Double(px0)

                                var wSum = 0.0
                                var hSum = 0.0
                                @inline(__always)
                                func sample(_ px: Int, _ py: Int, _ w: Double) {
                                    guard w > 0 else { return }
                                    let cxp = min(pw - 1, max(0, px))
                                    let cyp = min(ph - 1, max(0, py))
                                    let o = (cyp * pw + cxp) * 4
                                    if pPtr[o + 3] < 128 { return }
                                    let q = (UInt16(pPtr[o]) << 8) | UInt16(pPtr[o + 1])
                                    let norm = Double(q) * inv65535
                                    let h = (invert ? (1.0 - norm) : norm) * zHeight
                                    wSum += w
                                    hSum += w * h
                                }
                                sample(px0, py0, (1 - tx) * (1 - ty))
                                sample(px0 + 1, py0, tx * (1 - ty))
                                sample(px0, py0 + 1, (1 - tx) * ty)
                                sample(px0 + 1, py0 + 1, tx * ty)

                                if wSum >= 0.5 - 1e-9 {
                                    let k = rowBase + i
                                    hPtr[k] = Float(hSum / wSum)
                                    mPtr[k] = 1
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
