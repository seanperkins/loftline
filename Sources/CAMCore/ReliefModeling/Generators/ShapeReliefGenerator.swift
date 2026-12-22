import CADCore
import Foundation

/// Parametric "Create Shape" relief generator from closed 2D vectors (curved dome, angular pyramid, flat).
enum ShapeReliefGenerator {
    static func generate(source: ShapeRelief, componentID: UUID, componentName: String,
                         document: Document, spec: ReliefGridSpec,
                         strictForCAM: Bool) throws -> (grid: ReliefGrid, diagnostics: [ReliefDiagnostic]) {
        var diagnostics: [ReliefDiagnostic] = []
        var grid = ReliefGrid(spec: spec)

        guard !source.shapeIDs.isEmpty else {
            try ReliefGeneratorSupport.failOrDiagnose(
                "Component \"\(componentName)\" has no vectors selected.",
                componentID: componentID, componentName: componentName,
                strictForCAM: strictForCAM, diagnostics: &diagnostics
            )
            return (grid, diagnostics)
        }

        let flatTol = min(Path.defaultTolerance, spec.cellSize * 0.25)
        var rawLoops: [[Vec2]] = []
        for id in source.shapeIDs {
            guard let shape = try ReliefGeneratorSupport.resolveShape(
                id: id, in: document, componentID: componentID, componentName: componentName,
                role: "shape", strictForCAM: strictForCAM, diagnostics: &diagnostics
            ) else { continue }
            let closedPaths = shape.paths.filter(\.isClosed)
            if closedPaths.isEmpty {
                try ReliefGeneratorSupport.failOrDiagnose(
                    "Component \"\(componentName)\" requires closed vectors, but \"\(shape.name)\" is open.",
                    componentID: componentID, componentName: componentName,
                    strictForCAM: strictForCAM, diagnostics: &diagnostics
                )
                continue
            }
            for p in closedPaths {
                let pts = p.flattened(tolerance: flatTol)
                if pts.count >= 3 { rawLoops.append(pts) }
            }
        }

        guard !rawLoops.isEmpty else {
            if diagnostics.isEmpty {
                try ReliefGeneratorSupport.failOrDiagnose(
                    "Component \"\(componentName)\" has no valid closed loops.",
                    componentID: componentID, componentName: componentName,
                    strictForCAM: strictForCAM, diagnostics: &diagnostics
                )
            }
            return (grid, diagnostics)
        }

        // Normalize overlapping/nested loops using even-odd fill rule via Clipper2.
        let cleaned = GeomKernel.boolean(.union, subject: rawLoops, clip: [], fillRule: .evenOdd)
        let loops = cleaned.isEmpty ? rawLoops : cleaned

        let filled = ReliefGeneratorSupport.scanlineFillEvenOdd(loops: loops, into: &grid)
        guard filled > 0 else {
            try ReliefGeneratorSupport.failOrDiagnose(
                "Component \"\(componentName)\" covers zero cells at the current modeling resolution; increase modeling resolution.",
                componentID: componentID, componentName: componentName,
                strictForCAM: strictForCAM, diagnostics: &diagnostics
            )
            return (grid, diagnostics)
        }

        if case .flat = source.profile {
            // Flat profile has natural height 0; slab thickness comes from component.baseHeight.
            return (grid, diagnostics)
        }

        let distances = ExactPolygonEDT.computeDistances(loops: loops, spec: spec, mask: grid.mask)
        var dMax = 0.0
        for k in grid.mask.indices where grid.mask[k] != 0 {
            if distances[k] > dMax { dMax = distances[k] }
        }
        guard dMax > 1e-12 else { return (grid, diagnostics) }

        var hMax = 0.0
        switch source.profile {
        case .flat:
            break
        case .angular(let angleDegrees):
            let slope = tan(angleDegrees * .pi / 180.0)
            for k in grid.mask.indices where grid.mask[k] != 0 {
                let h = distances[k] * slope
                grid.heights[k] = Float(h)
                if h > hMax { hMax = h }
            }
        case .curved(let angleDegrees):
            let rad = angleDegrees * .pi / 180.0
            let sinA = sin(rad)
            let cosA = cos(rad)
            let R = dMax / sinA
            let rSq = R * R
            let rCos = R * cosA
            for k in grid.mask.indices where grid.mask[k] != 0 {
                let delta = dMax - distances[k]
                let h = max(0.0, max(0.0, rSq - delta * delta).squareRoot() - rCos)
                grid.heights[k] = Float(h)
                if h > hMax { hMax = h }
            }
        }

        switch source.heightLimit {
        case .none:
            break
        case .limit(let cap):
            let capF = Float(cap)
            for k in grid.mask.indices where grid.mask[k] != 0 {
                if grid.heights[k] > capF { grid.heights[k] = capF }
            }
        case .scaleExact(let target):
            if hMax > 1e-9 {
                let factor = Float(target / hMax)
                for k in grid.mask.indices where grid.mask[k] != 0 {
                    grid.heights[k] *= factor
                }
            }
        }

        return (grid, diagnostics)
    }
}
