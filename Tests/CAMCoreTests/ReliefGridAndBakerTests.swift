import CADCore
import Foundation
import Testing
@testable import CAMCore

@Suite struct ReliefGridAndBakerTests {
    @Test func gridSpecTargetsResolutionAndCapsCells() throws {
        let bounds = Rect2(x: 0, y: 0, width: 24, height: 12)
        let std = try ReliefGridSpec(bounds: bounds, resolution: .standard)
        #expect(std.cellCount >= 900_000 && std.cellCount <= 1_150_000)
        #expect(std.cellCount <= ReliefGridSpec.maxCells)

        let vh = try ReliefGridSpec(bounds: bounds, resolution: .veryHigh)
        #expect(vh.cellCount > std.cellCount && vh.cellCount <= ReliefGridSpec.maxCells)
    }

    @Test func bakerRoundTripsHeightfieldAndMaskWithin16BitPrecision() throws {
        let spec = try ReliefGridSpec(bounds: Rect2(x: 0, y: 0, width: 4, height: 4),
                                      cellSize: 0.25, columns: 16, rows: 16)
        var grid = ReliefGrid(spec: spec)
        for j in 0..<16 {
            for i in 0..<16 {
                let k = j * 16 + i
                if i >= 2 && i <= 13 && j >= 3 && j <= 12 {
                    grid.mask[k] = 1
                    grid.heights[k] = Float(-0.2 + Double(i + j) * 0.04)
                }
            }
        }
        let baked = try ReliefBaker.bake(grid)
        #expect(baked.columns == 16 && baked.rows == 16)
        let decoded = try ReliefBaker.decode(baked)
        let tol = (baked.maxHeight - baked.minHeight) / 65_535.0 + 1e-5
        for k in 0..<(16 * 16) {
            #expect(decoded.mask[k] == grid.mask[k])
            if grid.mask[k] == 1 {
                #expect(abs(Double(decoded.heights[k]) - Double(grid.heights[k])) <= tol)
            } else {
                #expect(decoded.heights[k] == 0)
            }
        }
    }

    @Test func bakerHandlesFlatAndEmptyGrids() throws {
        let spec = try ReliefGridSpec(bounds: Rect2(x: 0, y: 0, width: 2, height: 2),
                                      cellSize: 0.5, columns: 4, rows: 4)
        var flat = ReliefGrid(spec: spec)
        flat.mask[5] = 1
        flat.heights[5] = 0.35
        let decodedFlat = try ReliefBaker.decode(try ReliefBaker.bake(flat))
        #expect(decodedFlat.mask[5] == 1 && abs(Double(decodedFlat.heights[5]) - 0.35) < 1e-6)
        #expect(decodedFlat.mask[0] == 0)

        let empty = ReliefGrid(spec: spec)
        let decodedEmpty = try ReliefBaker.decode(try ReliefBaker.bake(empty))
        #expect(decodedEmpty.minMaxMaskedHeight() == nil)
    }

    @Test func extremeBoundsFailClosedWithoutIntConversionTrap() throws {
        // Extreme aspect ratios whose `width / cs` overflows Int.max must throw CAMError instead of trapping.
        let extremeCases: [Rect2] = [
            Rect2(x: 0, y: 0, width: 1e36, height: 1),
            Rect2(x: 0, y: 0, width: 1, height: 1e36),
            Rect2(x: 0, y: 0, width: 1e200, height: 1e200),
            Rect2(x: 0, y: 0, width: .infinity, height: 1),
            Rect2(x: 0, y: 0, width: .nan, height: 1),
            Rect2(x: 0, y: 0, width: 0, height: 1),
        ]
        for bounds in extremeCases {
            #expect(throws: CAMError.self) {
                _ = try ReliefGridSpec(bounds: bounds, resolution: .standard)
            }
        }
    }

    @Test func triangleRasterizerPreservesUpperRightBoundaryCells() throws {
        // A triangle whose minX falls inside the last cell's box (e.g. fi0 = 2.25 for cols = 3) must
        // rasterize into cell index cols-1 (and symmetrically rows-1 when X/Y are swapped).
        let meshX = Mesh3D(
            vertices: [Vec3(1.75, 0.8, 1), Vec3(2, 1, 1), Vec3(1.75, 1.2, 1)],
            indices: [0, 1, 2]
        )
        let modelX = PlacedModel(name: "EdgeX", mesh: meshX, depth: 0.5, zTop: 0)
        let mapX = try ReliefHeightmap.rasterize(modelX, over: Rect2(x: 0, y: 0, width: 2, height: 2), cellSize: 1.0)
        #expect(abs(mapX[2, 1] - 0.0) < 1e-6)

        let meshY = Mesh3D(
            vertices: [Vec3(0.8, 1.75, 1), Vec3(1, 2, 1), Vec3(1.2, 1.75, 1)],
            indices: [0, 1, 2]
        )
        let modelY = PlacedModel(name: "EdgeY", mesh: meshY, depth: 0.5, zTop: 0)
        let mapY = try ReliefHeightmap.rasterize(modelY, over: Rect2(x: 0, y: 0, width: 2, height: 2), cellSize: 1.0)
        #expect(abs(mapY[1, 2] - 0.0) < 1e-6)
    }
}
