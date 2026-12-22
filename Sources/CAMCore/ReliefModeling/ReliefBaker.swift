import CADCore
import Foundation

/// Converts between `ReliefGrid` and canonical 16-bit lossless RG8+A8 PNG `BakedRelief`.
public enum ReliefBaker {
    public static func bake(_ grid: ReliefGrid) throws -> BakedRelief {
        let cols = grid.columns, rows = grid.rows
        let count = cols * rows
        let mm = grid.minMaxMaskedHeight() ?? (0.0, 0.0)
        let minH = mm.min
        let maxH = mm.max
        let span = maxH - minH
        let invSpan = span > 1e-12 ? (65_535.0 / span) : 0.0

        var rgba = [UInt8](repeating: 0, count: count * 4)
        for k in 0..<count {
            guard grid.mask[k] != 0 else { continue }
            let h = Double(grid.heights[k])
            let q: UInt16
            if invSpan > 0 {
                let scaled = ((h - minH) * invSpan).rounded()
                q = UInt16(max(0.0, min(65_535.0, scaled)))
            } else {
                q = 0
            }
            let o = k * 4
            rgba[o] = UInt8(q >> 8)
            rgba[o + 1] = UInt8(q & 0xFF)
            rgba[o + 2] = 0
            rgba[o + 3] = 255
        }
        guard let pngData = RasterCodec.encodeRGBA8PNG(width: cols, height: rows, rgba: rgba) else {
            throw CAMError.invalidParameter("Failed to encode baked relief PNG.")
        }
        let baked = BakedRelief(
            bounds: grid.bounds,
            columns: cols,
            rows: rows,
            minHeight: minH,
            maxHeight: maxH,
            png: RasterBlob(data: pngData)
        )
        try baked.validate()
        return baked
    }

    public static func decode(_ baked: BakedRelief) throws -> ReliefGrid {
        try baked.validate()
        guard let decoded = RasterCodec.decodeRGBA8PNG(from: baked.png.data, maxPixels: ReliefModel.maxBakedPixels),
              decoded.width == baked.columns, decoded.height == baked.rows else {
            throw CAMError.invalidParameter("Baked relief PNG could not be decoded.")
        }
        let cellSize = max(baked.bounds.width / Double(baked.columns), baked.bounds.height / Double(baked.rows))
        let spec = try ReliefGridSpec(bounds: baked.bounds, cellSize: cellSize,
                                      columns: baked.columns, rows: baked.rows)
        let count = baked.columns * baked.rows
        var heights = [Float](repeating: 0, count: count)
        var mask = [UInt8](repeating: 0, count: count)
        let span = baked.maxHeight - baked.minHeight
        let rgba = decoded.rgba
        for k in 0..<count {
            let o = k * 4
            if rgba[o + 3] >= 128 {
                let q = (UInt16(rgba[o]) << 8) | UInt16(rgba[o + 1])
                heights[k] = Float(baked.minHeight + (Double(q) / 65_535.0) * span)
                mask[k] = 1
            }
        }
        return ReliefGrid(spec: spec, heights: heights, mask: mask)
    }
}
