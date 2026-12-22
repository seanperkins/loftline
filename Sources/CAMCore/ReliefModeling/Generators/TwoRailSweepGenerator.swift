import CADCore
import Foundation

/// Bounded streaming two-rail sweep relief generator with exact span width and post-cap spacing verification.
enum TwoRailSweepGenerator {
    static let maxNU = 16_384
    static let maxNV = 4_096
    static let maxQuads = 16_000_000

    static func generate(source: TwoRailSweepRelief, componentID: UUID, componentName: String,
                         document: Document, spec: ReliefGridSpec,
                         strictForCAM: Bool) throws -> (grid: ReliefGrid, diagnostics: [ReliefDiagnostic]) {
        var diagnostics: [ReliefDiagnostic] = []
        var grid = ReliefGrid(spec: spec)

        let flatTol = min(Path.defaultTolerance, spec.cellSize * 0.25)

        guard let shapeA = try ReliefGeneratorSupport.resolveShape(
            id: source.railAID, in: document, componentID: componentID, componentName: componentName,
            role: "rail A", strictForCAM: strictForCAM, diagnostics: &diagnostics
        ),
        let shapeB = try ReliefGeneratorSupport.resolveShape(
            id: source.railBID, in: document, componentID: componentID, componentName: componentName,
            role: "rail B", strictForCAM: strictForCAM, diagnostics: &diagnostics
        ) else {
            return (grid, diagnostics)
        }

        guard let pathA = shapeA.paths.first, let pathB = shapeB.paths.first,
              let railA = ReliefGeneratorSupport.SampledRail(path: pathA, tolerance: flatTol, reverse: false),
              var railB = ReliefGeneratorSupport.SampledRail(path: pathB, tolerance: flatTol, reverse: source.reverseRailB) else {
            try ReliefGeneratorSupport.failOrDiagnose(
                "Component \"\(componentName)\" has a degenerate or empty sweep rail.",
                componentID: componentID, componentName: componentName,
                strictForCAM: strictForCAM, diagnostics: &diagnostics
            )
            return (grid, diagnostics)
        }

        if railA.isClosed && railB.isClosed && source.alignClosedRails {
            railB = railB.alignedStart(nearestTo: railA.points[0])
        }

        guard !source.crossSections.isEmpty else {
            try ReliefGeneratorSupport.failOrDiagnose(
                "Component \"\(componentName)\" requires at least one cross-section vector.",
                componentID: componentID, componentName: componentName,
                strictForCAM: strictForCAM, diagnostics: &diagnostics
            )
            return (grid, diagnostics)
        }

        var stations: [(u: Double, profile: ReliefGeneratorSupport.CrossSectionProfile)] = []
        let nStations = source.crossSections.count
        for (idx, st) in source.crossSections.enumerated() {
            guard let csShape = try ReliefGeneratorSupport.resolveShape(
                id: st.shapeID, in: document, componentID: componentID, componentName: componentName,
                role: "cross-section", strictForCAM: strictForCAM, diagnostics: &diagnostics
            ) else {
                return (grid, diagnostics)
            }
            guard let prof = ReliefGeneratorSupport.CrossSectionProfile(shape: csShape, reverse: false, tolerance: flatTol) else {
                try ReliefGeneratorSupport.failOrDiagnose(
                    "Component \"\(componentName)\" has a zero-width or empty cross-section \"\(csShape.name)\".",
                    componentID: componentID, componentName: componentName,
                    strictForCAM: strictForCAM, diagnostics: &diagnostics
                )
                return (grid, diagnostics)
            }
            let pos = st.position ?? (nStations > 1 ? Double(idx) / Double(nStations - 1) : 0.0)
            stations.append((u: min(1.0, max(0.0, pos)), profile: prof))
        }
        stations.sort { $0.u < $1.u }

        let maxRailLength = max(railA.totalLength, railB.totalLength)
        let cs = spec.cellSize

        var nu = SafeInt.clampedCeil(maxRailLength / (0.75 * cs), min: 2, max: maxNU)

        // Measure true maximum cross-span width across every generated U row and rail vertex fraction
        // so narrow spikes along long rails are never missed by coarse probing.
        func measureMaxCrossWidth(forNU countU: Int) -> Double {
            var maxW = 0.0
            let inv = 1.0 / Double(countU)
            for k in 0...countU {
                let u = Double(k) * inv
                let d = railA.point(atFraction: u).distance(to: railB.point(atFraction: u))
                if d > maxW { maxW = d }
            }
            if railA.totalLength > 1e-12 {
                let invA = 1.0 / railA.totalLength
                for c in railA.cumulative {
                    let u = c * invA
                    let d = railA.point(atFraction: u).distance(to: railB.point(atFraction: u))
                    if d > maxW { maxW = d }
                }
            }
            if railB.totalLength > 1e-12 {
                let invB = 1.0 / railB.totalLength
                for c in railB.cumulative {
                    let u = c * invB
                    let d = railA.point(atFraction: u).distance(to: railB.point(atFraction: u))
                    if d > maxW { maxW = d }
                }
            }
            return maxW
        }

        var maxCrossWidth = measureMaxCrossWidth(forNU: nu)
        var nv = SafeInt.clampedCeil(max(maxCrossWidth, cs) / (0.75 * cs), min: 2, max: maxNV)
        if nu * nv > maxQuads {
            let scale = (Double(maxQuads) / Double(nu * nv)).squareRoot()
            nu = max(2, SafeInt.clampedFloor(Double(nu) * scale, min: 2, max: maxNU))
            nv = max(2, SafeInt.clampedFloor(Double(nv) * scale, min: 2, max: maxNV))
            maxCrossWidth = measureMaxCrossWidth(forNU: nu)
        }

        // Post-cap spacing check across the actual generated U and V steps.
        let stepU = maxRailLength / Double(nu)
        let stepV = maxCrossWidth / Double(nv)
        if stepU > 2.0 * cs || stepV > 2.0 * cs {
            try ReliefGeneratorSupport.failOrDiagnose(
                "Sweep rail exceeds sampling budget for accurate relief; simplify or split the rail.",
                componentID: componentID, componentName: componentName,
                strictForCAM: strictForCAM, diagnostics: &diagnostics
            )
        }

        @inline(__always)
        func blendedHeightAndBaseWidth(u: Double, v: Double) -> (z: Double, baseWidth: Double) {
            if stations.count == 1 {
                let p = stations[0].profile
                return (p.eval(v: v), p.naturalWidth)
            }
            if u <= stations[0].u {
                let p = stations[0].profile
                return (p.eval(v: v), p.naturalWidth)
            }
            if u >= stations[stations.count - 1].u {
                let p = stations[stations.count - 1].profile
                return (p.eval(v: v), p.naturalWidth)
            }
            for i in 0..<(stations.count - 1) {
                let a = stations[i], b = stations[i + 1]
                if u >= a.u && u <= b.u {
                    let span = b.u - a.u
                    let t = span > 1e-12 ? (u - a.u) / span : 0.0
                    let za = a.profile.eval(v: v)
                    let zb = b.profile.eval(v: v)
                    let wa = a.profile.naturalWidth
                    let wb = b.profile.naturalWidth
                    return (za + (zb - za) * t, wa + (wb - wa) * t)
                }
            }
            let last = stations[stations.count - 1].profile
            return (last.eval(v: v), last.naturalWidth)
        }

        let cols = spec.columns, rows = spec.rows
        let ox = spec.origin.x, oy = spec.origin.y
        let invCS = 1.0 / cs

        var prevRow = [Vec3](repeating: .zero, count: nv + 1)
        var currRow = [Vec3](repeating: .zero, count: nv + 1)

        func fillRow(_ row: inout [Vec3], u: Double) {
            let pA = railA.point(atFraction: u)
            let pB = railB.point(atFraction: u)
            let width = pA.distance(to: pB)
            let invNV = 1.0 / Double(nv)
            for j in 0...nv {
                let v = Double(j) * invNV
                let xy = pA.lerp(to: pB, v)
                let (rawZ, baseW) = blendedHeightAndBaseWidth(u: u, v: v)
                let scale = source.scaleHeightWithWidth && baseW > 1e-9 ? (width / baseW) : 1.0
                row[j] = Vec3(xy.x, xy.y, rawZ * scale)
            }
        }

        fillRow(&prevRow, u: 0.0)
        let invNU = 1.0 / Double(nu)
        grid.heights.withUnsafeMutableBufferPointer { hBuf in
            grid.mask.withUnsafeMutableBufferPointer { mBuf in
                let hPtr = hBuf.baseAddress!
                let mPtr = mBuf.baseAddress!
                for k in 1...nu {
                    if Task.isCancelled { return }
                    let u = Double(k) * invNU
                    fillRow(&currRow, u: u)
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

        if source.fillCenter && railA.isClosed && railB.isClosed {
            let areaA = abs(PathGeometry.area(railA.points))
            let areaB = abs(PathGeometry.area(railB.points))
            let innerRail = areaA <= areaB ? railA.points : railB.points
            let innerV = areaA <= areaB ? 0.0 : 1.0
            let fillZ = Float(stations[0].profile.eval(v: innerV))
            var centerGrid = ReliefGrid(spec: spec)
            ReliefGeneratorSupport.scanlineFillEvenOdd(loops: [innerRail], into: &centerGrid)
            for k in centerGrid.mask.indices where centerGrid.mask[k] != 0 {
                if grid.mask[k] == 0 || fillZ > grid.heights[k] {
                    grid.heights[k] = fillZ
                    grid.mask[k] = 1
                }
            }
        }

        return (grid, diagnostics)
    }
}
