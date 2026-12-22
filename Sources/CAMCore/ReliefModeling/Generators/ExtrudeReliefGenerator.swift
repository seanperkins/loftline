import CADCore
import Foundation

/// Single-rail profile extrusion relief generator with bounded streaming quad rasterization and mitered corners.
enum ExtrudeReliefGenerator {
    static let maxNU = 16_384
    static let maxNV = 4_096
    static let maxQuads = 16_000_000

    static func generate(source: ExtrudeRelief, componentID: UUID, componentName: String,
                         document: Document, spec: ReliefGridSpec,
                         strictForCAM: Bool) throws -> (grid: ReliefGrid, diagnostics: [ReliefDiagnostic]) {
        var diagnostics: [ReliefDiagnostic] = []
        var grid = ReliefGrid(spec: spec)

        let flatTol = min(Path.defaultTolerance, spec.cellSize * 0.25)

        guard let railShape = try ReliefGeneratorSupport.resolveShape(
            id: source.driveRailID, in: document, componentID: componentID, componentName: componentName,
            role: "drive rail", strictForCAM: strictForCAM, diagnostics: &diagnostics
        ),
        let csShape = try ReliefGeneratorSupport.resolveShape(
            id: source.crossSectionID, in: document, componentID: componentID, componentName: componentName,
            role: "cross-section", strictForCAM: strictForCAM, diagnostics: &diagnostics
        ) else {
            return (grid, diagnostics)
        }

        guard let railPath = railShape.paths.first,
              let sampled = ReliefGeneratorSupport.SampledRail(path: railPath, tolerance: flatTol) else {
            try ReliefGeneratorSupport.failOrDiagnose(
                "Component \"\(componentName)\" has an empty or degenerate drive rail.",
                componentID: componentID, componentName: componentName,
                strictForCAM: strictForCAM, diagnostics: &diagnostics
            )
            return (grid, diagnostics)
        }

        guard let prof = ReliefGeneratorSupport.CrossSectionProfile(
            shape: csShape, reverse: source.reverseCrossSection, tolerance: flatTol
        ) else {
            try ReliefGeneratorSupport.failOrDiagnose(
                "Component \"\(componentName)\" has a zero-width or empty cross-section.",
                componentID: componentID, componentName: componentName,
                strictForCAM: strictForCAM, diagnostics: &diagnostics
            )
            return (grid, diagnostics)
        }

        let width = source.stretchToWidth ?? prof.naturalWidth
        guard width > 1e-9 else {
            try ReliefGeneratorSupport.failOrDiagnose(
                "Component \"\(componentName)\" extrusion width must be > 0.",
                componentID: componentID, componentName: componentName,
                strictForCAM: strictForCAM, diagnostics: &diagnostics
            )
            return (grid, diagnostics)
        }
        let halfW = width * 0.5
        let cs = spec.cellSize

        // Build densely subdivided stations along the drive rail while preserving sharp corners for mitering.
        var stations: [(pos: Vec2, leftVec: Vec2)] = []
        let pts = sampled.points
        let segCount = pts.count - 1

        // Compute desired total U subdivisions with budget cap.
        var nuTarget = min(maxNU, max(segCount, Int(ceil(sampled.totalLength / (0.75 * cs)))))
        var nv = min(maxNV, max(2, Int(ceil(max(width, cs) / (0.75 * cs)))))
        if nuTarget * nv > maxQuads {
            let scale = (Double(maxQuads) / Double(nuTarget * nv)).squareRoot()
            nuTarget = max(2, Int(floor(Double(nuTarget) * scale)))
            nv = max(2, Int(floor(Double(nv) * scale)))
        }

        let stepU = sampled.totalLength / Double(nuTarget)
        let stepV = width / Double(nv)
        if stepU > 2.0 * cs || stepV > 2.0 * cs {
            try ReliefGeneratorSupport.failOrDiagnose(
                "Extrude rail exceeds sampling budget for accurate relief; simplify or split the rail.",
                componentID: componentID, componentName: componentName,
                strictForCAM: strictForCAM, diagnostics: &diagnostics
            )
            if strictForCAM { return (grid, diagnostics) }
        }

        // Compute unit normals per segment.
        var segNormals: [Vec2] = []
        segNormals.reserveCapacity(segCount)
        for i in 0..<segCount {
            let d = pts[i + 1] - pts[i]
            let len = d.length
            let t = len > 1e-12 ? Vec2(d.x / len, d.y / len) : Vec2(1, 0)
            segNormals.append(Vec2(-t.y, t.x))
        }

        func miterVector(nPrev: Vec2, nNext: Vec2) -> Vec2 {
            let dot = min(1.0, max(-1.0, nPrev.x * nNext.x + nPrev.y * nNext.y))
            let angleDeg = acos(dot) * 180.0 / .pi
            if angleDeg <= 5.0 {
                let sum = nPrev + nNext
                let l = sum.length
                return l > 1e-12 ? Vec2(sum.x / l, sum.y / l) : nNext
            }
            let sum = nPrev + nNext
            let l = sum.length
            guard l > 1e-9 else { return nNext }
            let bisector = Vec2(sum.x / l, sum.y / l)
            let denom = max(1.0 / 3.0, bisector.x * nPrev.x + bisector.y * nPrev.y)
            let scale = min(3.0, 1.0 / denom)
            return Vec2(bisector.x * scale, bisector.y * scale)
        }

        let maxStepLen = max(stepU, 1e-6)
        for i in 0..<segCount {
            let p0 = pts[i], p1 = pts[i + 1]
            let segLen = p0.distance(to: p1)
            guard segLen > 1e-12 else { continue }
            let nCurr = segNormals[i]
            let nStart: Vec2
            if i == 0 {
                nStart = (sampled.isClosed && source.miterCorners)
                    ? miterVector(nPrev: segNormals[segCount - 1], nNext: nCurr)
                    : nCurr
            } else if source.miterCorners {
                nStart = miterVector(nPrev: segNormals[i - 1], nNext: nCurr)
            } else {
                nStart = nCurr
            }

            let nEnd: Vec2
            if i == segCount - 1 {
                nEnd = (sampled.isClosed && source.miterCorners)
                    ? miterVector(nPrev: nCurr, nNext: segNormals[0])
                    : nCurr
            } else if source.miterCorners {
                nEnd = miterVector(nPrev: nCurr, nNext: segNormals[i + 1])
            } else {
                nEnd = nCurr
            }

            let sub = max(1, Int(ceil(segLen / maxStepLen)))
            if stations.isEmpty {
                stations.append((pos: p0, leftVec: nStart))
            } else if !source.miterCorners {
                // Insert radial fan between previous segment's normal and this segment's normal at corner p0.
                let prevN = stations[stations.count - 1].leftVec
                let a0 = atan2(prevN.y, prevN.x)
                var a1 = atan2(nCurr.y, nCurr.x)
                var diff = a1 - a0
                while diff > .pi { diff -= 2 * .pi }
                while diff < -.pi { diff += 2 * .pi }
                a1 = a0 + diff
                let fanSteps = max(1, Int(ceil(abs(diff) / (.pi / 12.0))))
                for f in 1...fanSteps {
                    let ang = a0 + diff * (Double(f) / Double(fanSteps))
                    stations.append((pos: p0, leftVec: Vec2(cos(ang), sin(ang))))
                }
            }
            for s in 1...sub {
                let t = Double(s) / Double(sub)
                let pos = p0.lerp(to: p1, t)
                let left = nStart.lerp(to: nEnd, t)
                stations.append((pos: pos, leftVec: left))
            }
        }

        guard stations.count >= 2 else { return (grid, diagnostics) }

        // Precompute cross-section heights across V.
        var profileZ = [Double](repeating: 0, count: nv + 1)
        let invNV = 1.0 / Double(nv)
        for j in 0...nv { profileZ[j] = prof.eval(v: Double(j) * invNV) }

        let cols = spec.columns, rows = spec.rows
        let ox = spec.origin.x, oy = spec.origin.y
        let invCS = 1.0 / cs
        var prevRow = [Vec3](repeating: .zero, count: nv + 1)
        var currRow = [Vec3](repeating: .zero, count: nv + 1)

        func fillRow(_ row: inout [Vec3], station: (pos: Vec2, leftVec: Vec2)) {
            let p = station.pos
            let n = station.leftVec
            for j in 0...nv {
                let offset = (Double(j) * invNV - 0.5) * 2.0 * halfW
                row[j] = Vec3(p.x + n.x * offset, p.y + n.y * offset, profileZ[j])
            }
        }

        fillRow(&prevRow, station: stations[0])
        grid.heights.withUnsafeMutableBufferPointer { hBuf in
            grid.mask.withUnsafeMutableBufferPointer { mBuf in
                let hPtr = hBuf.baseAddress!
                let mPtr = mBuf.baseAddress!
                for k in 1..<stations.count {
                    if Task.isCancelled { return }
                    fillRow(&currRow, station: stations[k])
                    for j in 0..<nv {
                        let a = prevRow[j]
                        let b = currRow[j]
                        let c = prevRow[j + 1]
                        let d = currRow[j + 1]
                        if let t1 = TriangleRasterizer.PreparedTriangle(
                            a: a, b: b, c: d, origin: spec.origin, invCS: invCS, cols: cols, rows: rows
                        ) {
                            t1.rasterizeMaxHeight(into: hPtr, mask: mPtr, originX: ox, originY: oy, cellSize: cs, cols: cols)
                        }
                        if let t2 = TriangleRasterizer.PreparedTriangle(
                            a: a, b: d, c: c, origin: spec.origin, invCS: invCS, cols: cols, rows: rows
                        ) {
                            t2.rasterizeMaxHeight(into: hPtr, mask: mPtr, originX: ox, originY: oy, cellSize: cs, cols: cols)
                        }
                    }
                    swap(&prevRow, &currRow)
                }
            }
        }
        if Task.isCancelled { throw CancellationError() }

        return (grid, diagnostics)
    }
}
