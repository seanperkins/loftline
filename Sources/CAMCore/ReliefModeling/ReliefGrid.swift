import CADCore
import Foundation

/// Canonical modeling grid specification over the primary sheet's material bounds.
public struct ReliefGridSpec: Hashable, Sendable {
    public static let maxDimension = 16_384
    public static let maxCells = 8_000_000

    public var bounds: Rect2
    public var origin: Vec2
    public var cellSize: Double
    public var columns: Int
    public var rows: Int

    public var cellCount: Int { columns * rows }

    public init(bounds: Rect2, cellSize: Double, columns: Int, rows: Int) throws {
        guard bounds.width > 1e-9, bounds.height > 1e-9,
              bounds.width.isFinite, bounds.height.isFinite,
              cellSize > 0, cellSize.isFinite else {
            throw CAMError.invalidParameter("Relief modeling bounds and cellSize must be positive and finite.")
        }
        guard columns >= 2, rows >= 2, columns <= Self.maxDimension, rows <= Self.maxDimension else {
            throw CAMError.invalidParameter("Relief grid dimensions (\(columns)x\(rows)) out of range.")
        }
        let (total, ov) = columns.multipliedReportingOverflow(by: rows)
        guard !ov, total <= Self.maxCells else {
            throw CAMError.invalidParameter("Relief grid exceeds \(Self.maxCells) cells.")
        }
        self.bounds = bounds
        self.cellSize = cellSize
        self.columns = columns
        self.rows = rows
        self.origin = Vec2(bounds.min.x + 0.5 * cellSize, bounds.min.y + 0.5 * cellSize)
    }

    public init(bounds: Rect2, resolution: ReliefModelingResolution) throws {
        guard bounds.width > 1e-9, bounds.height > 1e-9,
              bounds.width.isFinite, bounds.height.isFinite else {
            throw CAMError.invalidParameter("Primary sheet material bounds must be positive and finite.")
        }
        let target = Double(resolution.targetCells)
        let area = bounds.width * bounds.height
        var cs = max(1e-6, (area / target).squareRoot())
        var cols = max(2, Int(ceil(bounds.width / cs)))
        var rows = max(2, Int(ceil(bounds.height / cs)))

        // Enforce per-axis and total cell caps cleanly.
        if cols > Self.maxDimension || rows > Self.maxDimension {
            let scaleX = Double(cols) / Double(Self.maxDimension)
            let scaleY = Double(rows) / Double(Self.maxDimension)
            cs *= max(scaleX, scaleY)
            cols = max(2, min(Self.maxDimension, Int(ceil(bounds.width / cs))))
            rows = max(2, min(Self.maxDimension, Int(ceil(bounds.height / cs))))
        }
        while cols * rows > Self.maxCells {
            cs *= 1.05
            cols = max(2, min(Self.maxDimension, Int(ceil(bounds.width / cs))))
            rows = max(2, min(Self.maxDimension, Int(ceil(bounds.height / cs))))
        }
        try self.init(bounds: bounds, cellSize: cs, columns: cols, rows: rows)
    }

    @inline(__always)
    public func x(at i: Int) -> Double { origin.x + Double(i) * cellSize }

    @inline(__always)
    public func y(at j: Int) -> Double { origin.y + Double(j) * cellSize }

    /// Surface vertex X for triangulation: extends edge cells to `bounds.min.x` / `bounds.max.x`
    /// so `C_full`'s triangulated surface covers 100% of `primaryJob.materialBounds`.
    @inline(__always)
    public func surfaceX(at i: Int) -> Double {
        if i <= 0 { return bounds.min.x }
        if i >= columns - 1 { return bounds.max.x }
        return min(bounds.max.x, max(bounds.min.x, origin.x + Double(i) * cellSize))
    }

    /// Surface vertex Y for triangulation: extends edge cells to `bounds.min.y` / `bounds.max.y`.
    @inline(__always)
    public func surfaceY(at j: Int) -> Double {
        if j <= 0 { return bounds.min.y }
        if j >= rows - 1 { return bounds.max.y }
        return min(bounds.max.y, max(bounds.min.y, origin.y + Double(j) * cellSize))
    }
}

/// Heightfield + binary mask over a `ReliefGridSpec`. Heights are Z-up in document units.
public struct ReliefGrid: Sendable {
    public var spec: ReliefGridSpec
    public var heights: [Float]
    public var mask: [UInt8]

    public var columns: Int { spec.columns }
    public var rows: Int { spec.rows }
    public var cellSize: Double { spec.cellSize }
    public var bounds: Rect2 { spec.bounds }
    public var estimatedBytes: Int { heights.count * MemoryLayout<Float>.size + mask.count }

    public init(spec: ReliefGridSpec) {
        self.spec = spec
        let n = spec.cellCount
        self.heights = [Float](repeating: 0, count: n)
        self.mask = [UInt8](repeating: 0, count: n)
    }

    public init(spec: ReliefGridSpec, heights: [Float], mask: [UInt8]) {
        precondition(heights.count == spec.cellCount && mask.count == spec.cellCount)
        self.spec = spec
        self.heights = heights
        self.mask = mask
    }

    @inline(__always)
    public func height(at i: Int, _ j: Int) -> Float { heights[j * spec.columns + i] }

    @inline(__always)
    public func isMasked(at i: Int, _ j: Int) -> Bool { mask[j * spec.columns + i] != 0 }

    /// Min and max height over masked cells, or `nil` when no cell is masked.
    public func minMaxMaskedHeight() -> (min: Double, max: Double)? {
        var lo = Float.infinity
        var hi = -Float.infinity
        var any = false
        for k in mask.indices where mask[k] != 0 {
            let h = heights[k]
            if h < lo { lo = h }
            if h > hi { hi = h }
            any = true
        }
        return any ? (Double(lo), Double(hi)) : nil
    }

    /// Bounding rectangle covering all masked cells (expanded by half a cell to cover cell squares), or nil.
    public func activeMaskedBounds() -> Rect2? {
        let cols = spec.columns, rows = spec.rows
        var minI = cols, maxI = -1, minJ = rows, maxJ = -1
        for j in 0..<rows {
            let row = j * cols
            for i in 0..<cols where mask[row + i] != 0 {
                if i < minI { minI = i }
                if i > maxI { maxI = i }
                if j < minJ { minJ = j }
                if j > maxJ { maxJ = j }
            }
        }
        guard minI <= maxI, minJ <= maxJ else { return nil }
        let half = 0.5 * spec.cellSize
        let x0 = max(spec.bounds.min.x, spec.x(at: minI) - half)
        let x1 = min(spec.bounds.max.x, spec.x(at: maxI) + half)
        let y0 = max(spec.bounds.min.y, spec.y(at: minJ) - half)
        let y1 = min(spec.bounds.max.y, spec.y(at: maxJ) + half)
        return Rect2(min: Vec2(x0, y0), max: Vec2(x1, y1))
    }

    /// Mask-renormalized bilinear sample in world coordinates `(x, y)`. Returns `(height, valid)`.
    @inline(__always)
    public func sampleBilinear(x: Double, y: Double) -> (height: Double, valid: Bool) {
        let fx = (x - spec.origin.x) / spec.cellSize
        let fy = (y - spec.origin.y) / spec.cellSize
        let i0 = Int(floor(fx))
        let j0 = Int(floor(fy))
        let tx = fx - Double(i0)
        let ty = fy - Double(j0)
        let cols = spec.columns, rows = spec.rows

        var wSum = 0.0
        var hSum = 0.0
        @inline(__always)
        func accum(_ i: Int, _ j: Int, _ w: Double) {
            guard i >= 0, i < cols, j >= 0, j < rows, w > 0 else { return }
            let k = j * cols + i
            guard mask[k] != 0 else { return }
            wSum += w
            hSum += w * Double(heights[k])
        }
        accum(i0, j0, (1 - tx) * (1 - ty))
        accum(i0 + 1, j0, tx * (1 - ty))
        accum(i0, j0 + 1, (1 - tx) * ty)
        accum(i0 + 1, j0 + 1, tx * ty)
        guard wSum >= 0.5 - 1e-9 else { return (0, false) }
        return (hSum / wSum, true)
    }
}

/// Global vertical datum mapping modeled Z-up relief heights into material depths (positive below material top).
public struct ReliefDatum: Hashable, Sendable {
    public var gapAboveModel: Double
    public var refMax: Double
    public var refMin: Double
    public var naturalSpan: Double
    public var span: Double
    public var scaleZ: Double
    /// Depth of unmasked plane (`z = 0`).
    public var baseDepth: Double
    /// Shallowest depth across the relief (`gapAboveModel` when `refMax == hMax`).
    public var minDepth: Double
    /// Deepest depth across the relief.
    public var maxDepth: Double

    public init(hMin: Double, hMax: Double, zPlacement: ReliefZPlacement) {
        self.gapAboveModel = zPlacement.gapAboveModel
        let rMax = max(hMax, 0)
        let rMin = min(hMin, 0)
        self.refMax = rMax
        self.refMin = rMin
        let nat = rMax - rMin
        self.naturalSpan = nat
        let sp = zPlacement.targetThickness ?? nat
        self.span = sp
        let sz = nat > 1e-9 ? (sp / nat) : 1.0
        self.scaleZ = sz
        self.baseDepth = zPlacement.gapAboveModel + rMax * sz
        self.minDepth = zPlacement.gapAboveModel + (rMax - hMax) * sz
        // Include the z = 0 anchor plane (rMin = min(hMin, 0)) so raised slabs with hMin > 0
        // report their true bottom-plane depth `depth(0) = gap + span` for preflight & STL export.
        self.maxDepth = zPlacement.gapAboveModel + (rMax - rMin) * sz
    }

    @inline(__always)
    public func depth(forHeight h: Double) -> Double {
        gapAboveModel + (refMax - h) * scaleZ
    }
}

/// Non-fatal preview diagnostic surfaced by the Modeling inspector (strict CAM throws instead).
public struct ReliefDiagnostic: Hashable, Sendable {
    public enum Severity: String, Codable, Hashable, Sendable {
        case warning
        case error
    }

    public var componentID: UUID
    public var componentName: String
    public var severity: Severity
    public var message: String

    public init(componentID: UUID, componentName: String, severity: Severity = .error, message: String) {
        self.componentID = componentID
        self.componentName = componentName
        self.severity = severity
        self.message = message
    }
}
