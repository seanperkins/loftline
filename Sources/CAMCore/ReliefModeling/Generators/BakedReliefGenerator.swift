import CADCore
import Foundation

/// Decodes and (when grid spec differs) mask-renormalized bilinearly resamples a `BakedRelief`.
enum BakedReliefGenerator {
    static func generate(source: BakedRelief, componentID: UUID, componentName: String,
                         spec: ReliefGridSpec,
                         strictForCAM: Bool) throws -> (grid: ReliefGrid, diagnostics: [ReliefDiagnostic]) {
        var diagnostics: [ReliefDiagnostic] = []
        let decoded: ReliefGrid
        do {
            decoded = try ReliefBaker.decode(source)
        } catch {
            try ReliefGeneratorSupport.failOrDiagnose(
                "Component \"\(componentName)\" has an undecodable baked relief PNG.",
                componentID: componentID, componentName: componentName,
                strictForCAM: strictForCAM, diagnostics: &diagnostics
            )
            return (ReliefGrid(spec: spec), diagnostics)
        }

        if decoded.spec == spec {
            return (decoded, diagnostics)
        }

        var out = ReliefGrid(spec: spec)
        let cols = spec.columns, rows = spec.rows
        let ox = spec.origin.x, oy = spec.origin.y
        let cs = spec.cellSize, invCS = 1.0 / cs
        let rect = source.bounds
        let fi0 = (rect.min.x - ox) * invCS
        let fi1 = (rect.max.x - ox) * invCS
        let fj0 = (rect.min.y - oy) * invCS
        let fj1 = (rect.max.y - oy) * invCS
        if fi1 < 0 || fi0 > Double(cols - 1) || fj1 < 0 || fj0 > Double(rows - 1) { return (out, diagnostics) }
        let i0 = SafeInt.clampedFloor(fi0, min: 0, max: cols - 1)
        let i1 = SafeInt.clampedCeil(fi1, min: 0, max: cols - 1)
        let j0 = SafeInt.clampedFloor(fj0, min: 0, max: rows - 1)
        let j1 = SafeInt.clampedCeil(fj1, min: 0, max: rows - 1)
        guard i0 <= i1, j0 <= j1 else { return (out, diagnostics) }

        let rowCount = j1 - j0 + 1
        let bandCount = rowCount >= 64 ? min(16, max(1, rowCount / 32)) : 1
        let rowsPerBand = (rowCount + bandCount - 1) / bandCount
        out.heights.withUnsafeMutableBufferPointer { hBuf in
            out.mask.withUnsafeMutableBufferPointer { mBuf in
                let hPtr = SendableMutablePointer(hBuf.baseAddress!)
                let mPtr = SendableMutablePointer(mBuf.baseAddress!)
                parallelFor(bandCount) { band in
                    let rStart = j0 + band * rowsPerBand
                    let rEnd = min(j1, rStart + rowsPerBand - 1)
                    guard rStart <= rEnd else { return }
                    for j in rStart...rEnd {
                        let cy = oy + Double(j) * cs
                        let rowBase = j * cols
                        for i in i0...i1 {
                            let cx = ox + Double(i) * cs
                            let s = decoded.sampleBilinear(x: cx, y: cy)
                            if s.valid {
                                let k = rowBase + i
                                hPtr[k] = Float(s.height)
                                mPtr[k] = 1
                            }
                        }
                    }
                }
            }
        }
        return (out, diagnostics)
    }
}
