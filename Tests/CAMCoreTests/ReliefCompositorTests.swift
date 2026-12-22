import CADCore
import Foundation
import Testing
@testable import CAMCore

@Suite struct ReliefCompositorTests {
    private func makeDoc(width: Double = 8, height: Double = 8, thickness: Double = 1.0) -> Document {
        Document(name: "CompTest", units: .inch, job: JobSetup(width: width, height: height, thickness: thickness))
    }

    @Test func allFourCombineModesAndLevelSubtractWorkAsSpecified() throws {
        var doc = makeDoc()
        let leftRect = Shape(name: "Left", layerID: doc.defaultLayerID,
                             paths: [ShapeFactory.rectangle(Rect2(x: 1, y: 2, width: 4, height: 4))])
        let rightRect = Shape(name: "Right", layerID: doc.defaultLayerID,
                              paths: [ShapeFactory.rectangle(Rect2(x: 3, y: 2, width: 4, height: 4))])
        doc.add(leftRect); doc.add(rightRect)

        func runMode(_ mode: ReliefCombineMode) throws -> (left: Double, overlap: Double, right: Double) {
            let c1 = ReliefComponent(name: "A", combineMode: .add,
                                     source: .shape(ShapeRelief(shapeIDs: [leftRect.id], profile: .flat)),
                                     baseHeight: 0.4)
            let c2 = ReliefComponent(name: "B", combineMode: mode,
                                     source: .shape(ShapeRelief(shapeIDs: [rightRect.id], profile: .flat)),
                                     baseHeight: 0.25)
            let model = ReliefModel(levels: [ReliefLevel(name: "L1", components: [c1, c2])], resolution: .standard)
            let res = try ReliefCompositor.evaluate(model: model, document: doc, strictForCAM: true)
            let s = res.grid.spec
            let iL = Int((2.0 - s.origin.x) / s.cellSize)
            let iO = Int((4.0 - s.origin.x) / s.cellSize)
            let iR = Int((6.0 - s.origin.x) / s.cellSize)
            let jM = Int((4.0 - s.origin.y) / s.cellSize)
            return (Double(res.grid.height(at: iL, jM)),
                    Double(res.grid.height(at: iO, jM)),
                    Double(res.grid.height(at: iR, jM)))
        }

        let addR = try runMode(.add)
        #expect(abs(addR.left - 0.4) < 1e-4 && abs(addR.overlap - 0.65) < 1e-4 && abs(addR.right - 0.25) < 1e-4)

        let subR = try runMode(.subtract)
        #expect(abs(subR.left - 0.4) < 1e-4 && abs(subR.overlap - 0.15) < 1e-4 && abs(subR.right - (-0.25)) < 1e-4)

        let hiR = try runMode(.mergeHigh)
        #expect(abs(hiR.left - 0.4) < 1e-4 && abs(hiR.overlap - 0.4) < 1e-4 && abs(hiR.right - 0.25) < 1e-4)

        let loR = try runMode(.mergeLow)
        #expect(abs(loR.left - 0.4) < 1e-4 && abs(loR.overlap - 0.25) < 1e-4 && abs(loR.right - 0.25) < 1e-4)

        // Level-level .subtract: level 2 subtracted from level 1
        let c1 = ReliefComponent(name: "Base", combineMode: .add,
                                 source: .shape(ShapeRelief(shapeIDs: [leftRect.id], profile: .flat)), baseHeight: 0.5)
        let c2 = ReliefComponent(name: "Cut", combineMode: .add,
                                 source: .shape(ShapeRelief(shapeIDs: [rightRect.id], profile: .flat)), baseHeight: 0.2)
        let model = ReliefModel(levels: [
            ReliefLevel(name: "L1", combineMode: .add, components: [c1]),
            ReliefLevel(name: "L2", combineMode: .subtract, components: [c2]),
        ])
        let res = try ReliefCompositor.evaluate(model: model, document: doc, strictForCAM: true)
        let s = res.grid.spec
        let iO = Int((4.0 - s.origin.x) / s.cellSize)
        let jM = Int((4.0 - s.origin.y) / s.cellSize)
        #expect(abs(Double(res.grid.height(at: iO, jM)) - 0.3) < 1e-4)
    }

    @Test func subtractOnlyDishReachesTrueFloorInHeightmap() throws {
        var doc = makeDoc(width: 6, height: 6, thickness: 1.0)
        let dishShape = Shape(name: "Dish", layerID: doc.defaultLayerID,
                              paths: [ShapeFactory.rectangle(Rect2(x: 2, y: 2, width: 2, height: 2))])
        doc.add(dishShape)
        let dish = ReliefComponent(name: "Dish", combineMode: .subtract,
                                   source: .shape(ShapeRelief(shapeIDs: [dishShape.id], profile: .flat)),
                                   baseHeight: 0.25)
        let model = ReliefModel(levels: [ReliefLevel(name: "L1", components: [dish])],
                                resolution: .standard,
                                zPlacement: ReliefZPlacement(gapAboveModel: 0, zeroPlane: false))
        let map = try ReliefCompositor.heightmap(for: model, document: doc,
                                                 over: Rect2(x: 0.5, y: 0.5, width: 5, height: 5),
                                                 cellSize: 0.05, strictForCAM: true)
        // Inside dish at (3, 3): depth MUST reach 0.25" (proving +infinity accumulator didn't clamp to baseDepth=0!).
        let iIn = Int(((3.0 - map.origin.x) / map.cellSize).rounded())
        let jIn = Int(((3.0 - map.origin.y) / map.cellSize).rounded())
        #expect(abs(map[iIn, jIn] - 0.25) < 1e-4)
        // Outside dish at (1, 1): depth MUST be 0.0 (baseDepth = depth(0) = gapAboveModel = 0).
        let iOut = Int(((1.0 - map.origin.x) / map.cellSize).rounded())
        let jOut = Int(((1.0 - map.origin.y) / map.cellSize).rounded())
        #expect(abs(map[iOut, jOut] - 0.0) < 1e-4)
    }

    @Test func croppedHeightmapMatchesFullCompositeIdentically() throws {
        var doc = makeDoc(width: 8, height: 8)
        let domeA = Shape(name: "A", layerID: doc.defaultLayerID,
                          paths: [ShapeFactory.circle(center: Vec2(2.5, 4), radius: 1.5)])
        let domeB = Shape(name: "B", layerID: doc.defaultLayerID,
                          paths: [ShapeFactory.circle(center: Vec2(5.5, 4), radius: 1.8)])
        doc.add(domeA); doc.add(domeB)
        let c1 = ReliefComponent(name: "D1", combineMode: .add,
                                 source: .shape(ShapeRelief(shapeIDs: [domeA.id], profile: .curved(angleDegrees: 45))),
                                 shapeHeight: 0.3,
                                 tilt: ReliefTilt(localAnchor: Vec2(0, 0.5), localDirectionPoint: Vec2(1, 0.5), angleDegrees: 5),
                                 fade: ReliefFade(localAnchor: Vec2(0, 0.5), localDirectionPoint: Vec2(1, 0.5), percent: 30),
                                 smoothStrength: 0.25)
        let c2 = ReliefComponent(name: "D2", combineMode: .mergeHigh,
                                 source: .shape(ShapeRelief(shapeIDs: [domeB.id], profile: .curved(angleDegrees: 60))),
                                 shapeHeight: 0.6)
        let model = ReliefModel(levels: [ReliefLevel(name: "L1", components: [c1, c2])], resolution: .standard)

        let fullArea = Rect2(x: 0.5, y: 0.5, width: 7.0, height: 7.0)
        let cropArea = Rect2(x: 1.5, y: 3.0, width: 2.0, height: 2.0) // excludes domeB's peak entirely!
        let cs = 0.05
        let fullMap = try ReliefCompositor.heightmap(for: model, document: doc, over: fullArea, cellSize: cs, strictForCAM: true)
        let cropMap = try ReliefCompositor.heightmap(for: model, document: doc, over: cropArea, cellSize: cs, strictForCAM: true)

        // Every aligned sample inside cropArea must be identical to fullMap!
        for cj in 0..<cropMap.rows {
            let pY = cropMap.origin.y + Double(cj) * cs
            let fj = Int(((pY - fullMap.origin.y) / cs).rounded())
            for ci in 0..<cropMap.columns {
                let pX = cropMap.origin.x + Double(ci) * cs
                let fi = Int(((pX - fullMap.origin.x) / cs).rounded())
                #expect(abs(cropMap[ci, cj] - fullMap[fi, fj]) < 1e-6)
            }
        }
    }

    @Test func subCamCellRaisedRibIsPreservedWithoutGouging() throws {
        var doc = makeDoc(width: 4, height: 4)
        // Narrow raised rib 0.03" wide centered at x = 2.025 (falls strictly between 0.1" CAM cell centers at 2.0 and 2.1!)
        let rib = Shape(name: "Rib", layerID: doc.defaultLayerID,
                        paths: [ShapeFactory.rectangle(Rect2(x: 2.01, y: 1.0, width: 0.03, height: 2.0))])
        doc.add(rib)
        let c = ReliefComponent(name: "Rib", combineMode: .add,
                                source: .shape(ShapeRelief(shapeIDs: [rib.id], profile: .flat)),
                                baseHeight: 0.5)
        let model = ReliefModel(levels: [ReliefLevel(name: "L1", components: [c])],
                                resolution: .standard,
                                zPlacement: ReliefZPlacement(gapAboveModel: 0, zeroPlane: false))
        // Coarse CAM cellSize = 0.1" (rib is narrower than camCS and offset from cell center 2.0!)
        let map = try ReliefCompositor.heightmap(for: model, document: doc,
                                                 over: Rect2(x: 1.5, y: 1.5, width: 1.0, height: 1.0),
                                                 cellSize: 0.1, strictForCAM: true)
        // Cell covering x = 2.0 (box [1.95, 2.05]) overlaps the rib [2.01, 2.04] -> MUST see shallow depth = 0.0 (rib top), NOT 0.5!
        let iRib = Int(((2.0 - map.origin.x) / 0.1).rounded())
        let jMid = Int(((2.0 - map.origin.y) / 0.1).rounded())
        #expect(map[iRib, jMid] < 0.01)
    }

    @Test func cacheIsolatesDiagnosticsAndStrictForCAM() throws {
        let doc = makeDoc(width: 4, height: 4)
        let missingID = UUID()
        let broken = ReliefComponent(name: "Broken",
                                     source: .shape(ShapeRelief(shapeIDs: [missingID], profile: .flat)))
        let model = ReliefModel(levels: [ReliefLevel(name: "L1", components: [broken])])
        let cache = ReliefEvaluationCache()

        // Preview collects diagnostic and NEVER caches it
        let preview = try ReliefCompositor.evaluate(model: model, document: doc, cache: cache, strictForCAM: false)
        #expect(!preview.diagnostics.isEmpty)
        #expect(cache.entryCount == 0)

        // strictForCAM throws even with cache passed
        #expect(throws: CAMError.self) {
            _ = try ReliefCompositor.evaluate(model: model, document: doc, cache: cache, strictForCAM: true)
        }

        // Cache key includes primary sheet's isTwoSided state so enabling two-sided invalidates bottom-layer entries
        var twoDoc = makeDoc(width: 4, height: 4)
        var botLayer = Layer(name: "Bottom"); botLayer.side = .bottom; botLayer.sheetID = MaterialSheet.primaryID
        twoDoc.layers.append(botLayer)
        let botRect = Shape(name: "BotRect", layerID: botLayer.id,
                            paths: [ShapeFactory.rectangle(Rect2(x: 1, y: 1, width: 2, height: 2))])
        twoDoc.add(botRect)
        let botModel = ReliefModel(levels: [ReliefLevel(name: "L1", components: [
            ReliefComponent(name: "BotFlat", source: .shape(ShapeRelief(shapeIDs: [botRect.id], profile: .flat)), baseHeight: 0.2)
        ])], resolution: .standard)
        let singlePreview = try ReliefCompositor.evaluate(model: botModel, document: twoDoc, cache: cache, strictForCAM: false)
        #expect(singlePreview.diagnostics.isEmpty && singlePreview.hasMaskedCells)

        twoDoc.job.twoSided = TwoSidedSetup(flip: .leftRight, bottomZZero: .spoilboard)
        let twoSidedPreview = try ReliefCompositor.evaluate(model: botModel, document: twoDoc, cache: cache, strictForCAM: false)
        #expect(!twoSidedPreview.diagnostics.isEmpty && !twoSidedPreview.hasMaskedCells)
    }

    @Test func heightfieldMeshZUpUpdateAndWatertightExportMesh() throws {
        var doc = makeDoc(width: 6, height: 6, thickness: 1.0)
        let disc = Shape(name: "Disc", layerID: doc.defaultLayerID,
                         paths: [ShapeFactory.circle(center: Vec2(3, 3), radius: 1.5)])
        doc.add(disc)
        let c = ReliefComponent(name: "Dome",
                                source: .shape(ShapeRelief(shapeIDs: [disc.id], profile: .curved(angleDegrees: 45))),
                                baseHeight: 0.1)
        let model = ReliefModel(levels: [ReliefLevel(name: "L1", components: [c])], resolution: .standard)
        let res = try ReliefCompositor.evaluate(model: model, document: doc, strictForCAM: true)

        var mesh = HeightfieldMesh()
        let changed = mesh.update(from: res.grid, thickness: doc.job.thickness,
                                  datum: res.datum, dirty: nil, maxVertices: 40_000)
        #expect(changed)
        #expect(mesh.vertexCount > 100 && mesh.triangleCount > 100)
        let posFinite = mesh.positions.allSatisfy(\.isFinite)
        let normFinite = mesh.normals.allSatisfy(\.isFinite)
        #expect(posFinite && normFinite)

        // Incremental dirty rect update succeeds cleanly
        let dirty = Heightfield.CellRect(minI: 10, maxI: 30, minJ: 10, maxJ: 30)
        let dirtyUpdated = mesh.update(from: res.grid, thickness: doc.job.thickness,
                                       datum: res.datum, dirty: dirty, maxVertices: 40_000)
        #expect(dirtyUpdated)

        // Out-of-range dirty rect is a safe no-op (never traps on reversed range)
        let oobDirty = Heightfield.CellRect(minI: 999_999, maxI: 1_000_010, minJ: 999_999, maxJ: 1_000_010)
        let oobUpdated = mesh.update(from: res.grid, thickness: doc.job.thickness,
                                     datum: res.datum, dirty: oobDirty, maxVertices: 40_000)
        #expect(!oobUpdated)

        // Watertight exportMesh
        let exported = ReliefCompositor.exportMesh(from: res)
        #expect(exported.triangleCount > 100)
        let b = try #require(exported.bounds)
        #expect(abs(b.min.z) < 1e-6 && b.max.z > 0.1)
    }

    @Test func fourComponentOneMillionCellCompositeEvaluatesCleanly() throws {
        var doc = makeDoc(width: 12, height: 12, thickness: 1.0)
        let s1 = Shape(name: "S1", layerID: doc.defaultLayerID,
                       paths: [ShapeFactory.circle(center: Vec2(4, 4), radius: 2.5)])
        let s2 = Shape(name: "S2", layerID: doc.defaultLayerID,
                       paths: [ShapeFactory.circle(center: Vec2(8, 4), radius: 2.0)])
        let s3 = Shape(name: "S3", layerID: doc.defaultLayerID,
                       paths: [ShapeFactory.rectangle(Rect2(x: 2, y: 7, width: 8, height: 3))])
        let s4 = Shape(name: "S4", layerID: doc.defaultLayerID,
                       paths: [ShapeFactory.circle(center: Vec2(6, 8.5), radius: 1.0)])
        doc.add(s1); doc.add(s2); doc.add(s3); doc.add(s4)

        let comps = [
            ReliefComponent(name: "C1", combineMode: .add, source: .shape(ShapeRelief(shapeIDs: [s1.id], profile: .curved(angleDegrees: 45)))),
            ReliefComponent(name: "C2", combineMode: .mergeHigh, source: .shape(ShapeRelief(shapeIDs: [s2.id], profile: .angular(angleDegrees: 30)))),
            ReliefComponent(name: "C3", combineMode: .add, source: .shape(ShapeRelief(shapeIDs: [s3.id], profile: .flat)), baseHeight: 0.2),
            ReliefComponent(name: "C4", combineMode: .subtract, source: .shape(ShapeRelief(shapeIDs: [s4.id], profile: .curved(angleDegrees: 60))), shapeHeight: 0.15),
        ]
        var model = ReliefModel(levels: [ReliefLevel(name: "L1", components: comps)], resolution: .standard)
        let cache = ReliefEvaluationCache()

        let t0 = ContinuousClock.now
        let cold = try ReliefCompositor.evaluate(model: model, document: doc, cache: cache, strictForCAM: false)
        let coldMs = t0.duration(to: .now)
        #expect(cold.grid.spec.cellCount >= 900_000)
        #expect(cache.entryCount == 4)

        // Mutate only component 4 -> 3 components hit cache!
        model.levels[0].components[3].shapeHeight = 0.2
        let t1 = ContinuousClock.now
        let warm = try ReliefCompositor.evaluate(model: model, document: doc, cache: cache, strictForCAM: false)
        let warmMs = t1.duration(to: .now)
        #expect(warm.hasMaskedCells)
        _ = (coldMs, warmMs)
    }
}
