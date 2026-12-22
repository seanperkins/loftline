import CADCore
import Foundation
import Testing
@testable import CAMCore

@Suite struct ReliefCompositeCAMTests {
    private func makeTools() -> (lib: ToolLibrary, ball: Tool, smallBall: Tool, endMill: Tool) {
        let endMill = Tool(name: "1/4 End Mill", kind: .endMill, units: .inch, number: 1,
                           diameter: 0.25, fluteLength: 1.0, stepdown: 0.2, stepover: 0.1,
                           spindleRPM: 18_000, feedRate: 80, plungeRate: 30)
        let ball = Tool(name: "1/4 Ball", kind: .ballNose, units: .inch, number: 2,
                        diameter: 0.25, fluteLength: 1.0, stepdown: 0.15, stepover: 0.05,
                        spindleRPM: 18_000, feedRate: 80, plungeRate: 30)
        let smallBall = Tool(name: "1/8 Ball", kind: .ballNose, units: .inch, number: 3,
                             diameter: 0.125, fluteLength: 1.0, stepdown: 0.1, stepover: 0.03,
                             spindleRPM: 18_000, feedRate: 60, plungeRate: 25)
        return (ToolLibrary(tools: [endMill, ball, smallBall]), ball, smallBall, endMill)
    }

    @Test func subtractDishToolpathReachesTrueFloorInBothZZeroModes() throws {
        let (lib, ball, _, endMill) = makeTools()
        for zZero in [ZZeroMode.materialTop, ZZeroMode.spoilboard] {
            var doc = Document(name: "Dish", units: .inch,
                               job: JobSetup(width: 6, height: 6, thickness: 0.75, zZero: zZero))
            let dishShape = Shape(name: "Dish", layerID: doc.defaultLayerID,
                                  paths: [ShapeFactory.rectangle(Rect2(x: 2, y: 2, width: 2, height: 2))])
            doc.add(dishShape)
            let dish = ReliefComponent(name: "Dish", combineMode: .subtract,
                                       source: .shape(ShapeRelief(shapeIDs: [dishShape.id], profile: .flat)),
                                       baseHeight: 0.25)
            doc.reliefModel = ReliefModel(levels: [ReliefLevel(name: "L1", components: [dish])],
                                          resolution: .standard,
                                          zPlacement: ReliefZPlacement(gapAboveModel: 0, zeroPlane: false))

            var params = Relief3DParameters(modelID: ReliefModel.compositeSentinelID, target: .compositeRelief, resolution: 0.04)
            params.roughing.isEnabled = false
            params.finishing.isEnabled = true
            params.finishing.stepover = 0.08
            // Machine slightly wider than the dish so we see both outside (depth = 0) and floor (depth = 0.25)
            let regionShape = Shape(name: "Bound", layerID: doc.defaultLayerID,
                                    paths: [ShapeFactory.rectangle(Rect2(x: 1, y: 1, width: 4, height: 4))])
            doc.add(regionShape)
            params.boundaryShapeIDs = [regionShape.id]

            let op = Relief3DOperation(setup: OperationSetup(name: "Finish", toolID: ball.id), params: params)
            let ctx = CAMContext(document: doc, tools: lib)
            let tps = try op.generate(in: ctx)
            #expect(tps.count == 1)
            let coords = ctx.coords

            var minDepthSeen = Double.infinity
            var maxDepthSeen = -Double.infinity
            var prevMat: (xy: Vec2, depth: Double)?
            for move in tps[0].moves {
                switch move {
                case .rapid(let to):
                    prevMat = coords.material(fromMachine: to)
                case .linear(let to, _):
                    let mat = coords.material(fromMachine: to)
                    if let prev = prevMat, prev.xy.distance(to: mat.xy) > 1e-6 {
                        let mid = (xy: prev.xy.lerp(to: mat.xy, 0.5), depth: 0.5 * (prev.depth + mat.depth))
                        for p in [prev, mid, mat] {
                            if p.xy.x > 2.2 && p.xy.x < 3.8 && p.xy.y > 2.2 && p.xy.y < 3.8 {
                                maxDepthSeen = max(maxDepthSeen, p.depth)
                            }
                            if p.xy.x < 1.5 && p.xy.y < 1.5 {
                                minDepthSeen = min(minDepthSeen, p.depth)
                            }
                        }
                    }
                    prevMat = mat
                default:
                    break
                }
            }
            // Dish floor MUST reach 0.25" and outside MUST be at 0.0" in BOTH Z-zero modes!
            #expect(abs(maxDepthSeen - 0.25) < 0.01)
            #expect(abs(minDepthSeen - 0.0) < 0.01)

            // Verify roughing also succeeds cleanly
            params.roughing.isEnabled = true
            params.roughing.toolID = endMill.id
            let opBoth = Relief3DOperation(setup: OperationSetup(name: "Both", toolID: ball.id), params: params)
            let tpsBoth = try opBoth.generate(in: ctx)
            #expect(tpsBoth.count == 2)
        }
    }

    @Test func deletingVectorFailsClosedAndLegacyModelGCodeUnchanged() throws {
        let (lib, ball, _, _) = makeTools()
        var doc = Document(name: "Isolation", units: .inch,
                           job: JobSetup(width: 6, height: 6, thickness: 0.75))
        let domeShape = Shape(name: "Dome", layerID: doc.defaultLayerID,
                              paths: [ShapeFactory.circle(center: Vec2(3, 3), radius: 1.5)])
        doc.add(domeShape)

        // Standalone PlacedModel A
        let boxMesh = Mesh3D(
            vertices: [Vec3(0, 0, 0), Vec3(2, 0, 0), Vec3(2, 2, 0), Vec3(0, 2, 0),
                       Vec3(0, 0, 0.4), Vec3(2, 0, 0.4), Vec3(2, 2, 0.4), Vec3(0, 2, 0.4)],
            indices: [4, 5, 6, 4, 6, 7]
        )
        let modelA = PlacedModel(name: "ModelA", mesh: boxMesh, depth: 0.5, zTop: 0.1)
        doc.models = [modelA]

        var legacyParams = Relief3DParameters(modelID: modelA.id, resolution: 0.05)
        legacyParams.roughing.isEnabled = false
        legacyParams.finishing.stepover = 0.1
        let legacyOp = Relief3DOperation(setup: OperationSetup(name: "Legacy", toolID: ball.id), params: legacyParams)
        let baselineMoves = try legacyOp.generate(in: CAMContext(document: doc, tools: lib))[0].moves

        // Add composite relief model -> legacy modelA toolpath must remain bit-for-bit identical!
        let comp = ReliefComponent(name: "Dome",
                                   source: .shape(ShapeRelief(shapeIDs: [domeShape.id], profile: .curved(angleDegrees: 45))))
        doc.reliefModel = ReliefModel(levels: [ReliefLevel(name: "L1", components: [comp])])
        let afterAddMoves = try legacyOp.generate(in: CAMContext(document: doc, tools: lib))[0].moves
        #expect(afterAddMoves == baselineMoves)

        // Composite op works, then deleting domeShape fails closed!
        var compParams = Relief3DParameters(modelID: ReliefModel.compositeSentinelID, target: .compositeRelief, resolution: 0.05)
        compParams.roughing.isEnabled = false
        compParams.finishing.stepover = 0.1
        let compOp = Relief3DOperation(setup: OperationSetup(name: "Comp", toolID: ball.id), params: compParams)
        let compTPs = try compOp.generate(in: CAMContext(document: doc, tools: lib))
        #expect(compTPs.count == 1)

        doc.removeShapes(ids: [domeShape.id])
        #expect(throws: CAMError.self) {
            _ = try compOp.generate(in: CAMContext(document: doc, tools: lib))
        }
    }

    @Test func compositeRestTargetCheckTwoSidedRejectProjectionAndTemplateV3() throws {
        let (lib, ball, smallBall, _) = makeTools()
        var doc = Document(name: "Extra", units: .inch, job: JobSetup(width: 6, height: 6, thickness: 0.75))
        let s = Shape(name: "Circle", layerID: doc.defaultLayerID,
                      paths: [ShapeFactory.circle(center: Vec2(3, 3), radius: 1.5)])
        let line = Shape(name: "Line", layerID: doc.defaultLayerID,
                         paths: [Path(start: Vec2(2, 3), segments: [.line(to: Vec2(4, 3))])])
        doc.add(s); doc.add(line)
        let comp = ReliefComponent(name: "Dome",
                                   source: .shape(ShapeRelief(shapeIDs: [s.id], profile: .curved(angleDegrees: 45))),
                                   shapeHeight: 0.3)
        doc.reliefModel = ReliefModel(levels: [ReliefLevel(name: "L1", components: [comp])])

        // Composite two-sided is rejected
        var badTwoSided = Relief3DParameters(modelID: ReliefModel.compositeSentinelID, target: .compositeRelief)
        badTwoSided.twoSided = TwoSidedSettings(side: .top)
        let badTwoOp = Relief3DOperation(setup: OperationSetup(name: "BadTwo", toolID: ball.id), params: badTwoSided)
        #expect(throws: CAMError.self) {
            _ = try badTwoOp.generate(in: CAMContext(document: doc, tools: lib))
        }

        // Composite rest pass rejects single-model finish source
        let singleModelID = UUID()
        let singleFinish = Relief3DOperation(setup: OperationSetup(name: "SingleFinish", toolID: ball.id),
                                             params: Relief3DParameters(modelID: singleModelID))
        var restParams = Relief3DParameters(modelID: ReliefModel.compositeSentinelID, target: .compositeRelief)
        restParams.roughing.isEnabled = false
        restParams.finishing.rest = .operation(singleFinish.setup.id)
        let restOp = Relief3DOperation(setup: OperationSetup(name: "Rest", toolID: smallBall.id), params: restParams)
        var ctx = CAMContext(document: doc, tools: lib)
        ctx.operations = [.relief3D(singleFinish), .relief3D(restOp)]
        #expect(throws: CAMError.self) {
            _ = try restOp.generate(in: ctx)
        }

        // ReliefProjection onto composite relief succeeds and tags metadata
        var profSetup = OperationSetup(name: "Engrave", toolID: ball.id, shapeIDs: [line.id])
        profSetup.projectOntoModelID = ReliefModel.compositeSentinelID
        let prof = AnyOperation.profile(ProfileOperation(setup: profSetup,
                                                         params: ProfileParameters(depth: DepthSettings(cutDepth: 0.05), side: .on)))
        let projected = try prof.generate(in: ctx)
        #expect(projected.count == 1)
        #expect(projected[0].metadata["projected"] == "Composite Relief")

        // ToolpathTemplate v3 preserves .compositeRelief and upgrades v2 templates
        var compOp = Relief3DOperation(setup: OperationSetup(name: "CompFinish", toolID: ball.id),
                                       params: Relief3DParameters(modelID: ReliefModel.compositeSentinelID, target: .compositeRelief))
        compOp.params.roughing.isEnabled = false
        let project = LoftLineProject(document: doc, operations: [.relief3D(compOp)], tools: lib.tools)
        let template = ToolpathTemplate.make(from: project, library: lib)
        #expect(template.formatVersion == 3)
        let encoded = try template.encoded()
        let decoded = try ToolpathTemplate.decode(from: encoded)
        let resolved = decoded.resolve(in: doc)
        #expect(resolved.count == 1)
        if case .relief3D(let r) = resolved[0].operation {
            #expect(r.params.effectiveTarget == .compositeRelief)
            #expect(r.params.modelID == ReliefModel.compositeSentinelID)
        } else {
            Issue.record("expected relief3D operation")
        }
        // Empty doc without reliefModel skips composite template entry
        #expect(decoded.resolve(in: Document()).isEmpty)

        // v2 template upgrades cleanly to v3
        var obj = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        obj["formatVersion"] = 2
        let v2Data = try JSONSerialization.data(withJSONObject: obj)
        let upgraded = try ToolpathTemplate.decode(from: v2Data)
        #expect(upgraded.formatVersion == 3)
    }

    @Test func compositeBoundaryShapeIDsFailClosedNeverFallingBackToFullBoard() throws {
        let (lib, ball, _, _) = makeTools()
        var job = JobSetup(width: 6, height: 6, thickness: 0.75)
        job.twoSided = TwoSidedSetup(flip: .leftRight, bottomZZero: .spoilboard)
        var doc = Document(name: "BoundFailClosed", units: .inch, job: job)

        var keepOutLayer = Layer(name: "Clamps"); keepOutLayer.keepOut = LayerKeepOut(height: 0.5)
        var bottomLayer = Layer(name: "Bottom"); bottomLayer.side = .bottom; bottomLayer.sheetID = MaterialSheet.primaryID
        let secSheetID = UUID()
        var secLayer = Layer(name: "Sec"); secLayer.sheetID = secSheetID
        var parkedLayer = Layer(name: "ParkedSheet"); parkedLayer.sheet = SheetSlot(number: 2, offset: Vec2(7, 0))
        doc.layers.append(contentsOf: [keepOutLayer, bottomLayer, secLayer, parkedLayer])
        doc.otherSheets = [MaterialSheet(id: secSheetID, name: "Sheet 2", job: JobSetup(width: 6, height: 6, thickness: 0.75))]

        let domeShape = Shape(name: "Dome", layerID: doc.defaultLayerID,
                              paths: [ShapeFactory.circle(center: Vec2(3, 3), radius: 1.5)])
        let keepOutShape = Shape(name: "Clamp", layerID: keepOutLayer.id,
                                 paths: [ShapeFactory.rectangle(Rect2(x: 1, y: 1, width: 2, height: 2))])
        let botShape = Shape(name: "Bot", layerID: bottomLayer.id,
                             paths: [ShapeFactory.rectangle(Rect2(x: 1, y: 1, width: 2, height: 2))])
        let secShape = Shape(name: "Sec", layerID: secLayer.id,
                             paths: [ShapeFactory.rectangle(Rect2(x: 1, y: 1, width: 2, height: 2))])
        let openShape = Shape(name: "Open", layerID: doc.defaultLayerID,
                              paths: [Path(start: Vec2(1, 1), segments: [.line(to: Vec2(4, 1))])])
        let parkedShape = Shape(name: "Parked", layerID: parkedLayer.id,
                                paths: [ShapeFactory.rectangle(Rect2(x: 8, y: 1, width: 2, height: 2))])
        doc.shapes.append(contentsOf: [domeShape, keepOutShape, botShape, secShape, openShape, parkedShape])

        let comp = ReliefComponent(name: "Dome",
                                   source: .shape(ShapeRelief(shapeIDs: [domeShape.id], profile: .curved(angleDegrees: 45))))
        doc.reliefModel = ReliefModel(levels: [ReliefLevel(name: "L1", components: [comp])])

        let badBoundaryIDs: [UUID] = [UUID(), keepOutShape.id, botShape.id, secShape.id, openShape.id, parkedShape.id]
        for badID in badBoundaryIDs {
            var params = Relief3DParameters(modelID: ReliefModel.compositeSentinelID, target: .compositeRelief, resolution: 0.05)
            params.roughing.isEnabled = false
            params.finishing.stepover = 0.1
            params.boundaryShapeIDs = [badID]
            let op = Relief3DOperation(setup: OperationSetup(name: "BadBound", toolID: ball.id), params: params)
            #expect(throws: CAMError.self) {
                _ = try op.generate(in: CAMContext(document: doc, tools: lib))
            }
        }

        // Mixed valid closed outer boundary + nearly-closed open inner contour must ALSO fail closed (never silently dropped)!
        let outerClosed = Shape(name: "OuterClosed", layerID: doc.defaultLayerID,
                                paths: [ShapeFactory.rectangle(Rect2(x: 1, y: 1, width: 4, height: 4))])
        let almostClosed = Shape(name: "AlmostClosed", layerID: doc.defaultLayerID,
                                 paths: [Path(start: Vec2(2, 2), segments: [
                                    .line(to: Vec2(4, 2)), .line(to: Vec2(4, 4)),
                                    .line(to: Vec2(2, 4)), .line(to: Vec2(2, 2.001)),
                                 ])])
        doc.shapes.append(contentsOf: [outerClosed, almostClosed])
        do {
            var params = Relief3DParameters(modelID: ReliefModel.compositeSentinelID, target: .compositeRelief, resolution: 0.05)
            params.roughing.isEnabled = false
            params.finishing.stepover = 0.1
            params.boundaryShapeIDs = [outerClosed.id, almostClosed.id]
            let op = Relief3DOperation(setup: OperationSetup(name: "MixedOpen", toolID: ball.id), params: params)
            #expect(throws: CAMError.self) {
                _ = try op.generate(in: CAMContext(document: doc, tools: lib))
            }
        }

        // Direct CAMCore AnyOperation.generate rejects secondary-sheet & bottom-side composite projections,
        // outer .merge composite projections with empty shapeIDs, mixed .merge containers, and active secondary sheets!
        for badProjID in [secShape.id, botShape.id] {
            var setup = OperationSetup(name: "BadProj", toolID: ball.id, shapeIDs: [badProjID])
            setup.projectOntoModelID = ReliefModel.compositeSentinelID
            let op = AnyOperation.profile(ProfileOperation(setup: setup, params: ProfileParameters()))
            #expect(throws: CAMError.self) {
                _ = try op.generate(in: CAMContext(document: doc, tools: lib))
            }

            // Outer .merge holding projectOntoModelID = compositeSentinelID with empty shapeIDs
            let plainChild = AnyOperation.profile(ProfileOperation(
                setup: OperationSetup(name: "PlainChild", toolID: ball.id, shapeIDs: [badProjID]),
                params: ProfileParameters()
            ))
            var outerMerge = try #require(MergeOperation.merging([plainChild], name: "OuterMergeProj"))
            outerMerge.setup.shapeIDs = []
            outerMerge.setup.projectOntoModelID = ReliefModel.compositeSentinelID
            #expect(throws: CAMError.self) {
                _ = try AnyOperation.merge(outerMerge).generate(in: CAMContext(document: doc, tools: lib))
            }

            // .merge with empty shapeIDs mixing a .compositeRelief child and a non-composite denied child
            var compParams = Relief3DParameters(modelID: ReliefModel.compositeSentinelID, target: .compositeRelief, resolution: 0.05)
            compParams.roughing.isEnabled = false
            let compChild = AnyOperation.relief3D(Relief3DOperation(setup: OperationSetup(name: "CompChild", toolID: ball.id), params: compParams))
            var mixedMerge = try #require(MergeOperation.merging([compChild, plainChild], name: "MixedMerge"))
            mixedMerge.setup.shapeIDs = []
            #expect(throws: CAMError.self) {
                _ = try AnyOperation.merge(mixedMerge).generate(in: CAMContext(document: doc, tools: lib))
            }
        }

        // .merge pairing a valid bottom-side standalone .relief3D (empty shapeIDs) with a valid composite relief child
        // must fail specifically with the top-side error via BOTH AnyOperation.merge AND direct MergeOperation.generate!
        do {
            var twoSidedDoc = Document(name: "TwoSideMerge", units: .inch,
                                       job: JobSetup(width: 4, height: 4, thickness: 1.25))
            twoSidedDoc.job.twoSided = TwoSidedSetup(flip: .leftRight, bottomZZero: .spoilboard)
            let compRect = Shape(name: "Rect", layerID: twoSidedDoc.defaultLayerID,
                                 paths: [ShapeFactory.rectangle(Rect2(x: 1, y: 1, width: 2, height: 2))])
            twoSidedDoc.add(compRect)
            twoSidedDoc.reliefModel = ReliefModel(levels: [ReliefLevel(name: "L1", components: [
                ReliefComponent(name: "Flat", source: .shape(ShapeRelief(shapeIDs: [compRect.id], profile: .flat)), baseHeight: 0.2)
            ])])
            // Real 3D block model with valid reliefSplit so the bottom-side op succeeds on its own
            let slab = Mesh3D(
                vertices: [Vec3(1, 1, 0), Vec3(3, 1, 0), Vec3(3, 3, 0), Vec3(1, 3, 0),
                           Vec3(1, 1, 1.1), Vec3(3, 1, 1.1), Vec3(3, 3, 1.1), Vec3(1, 3, 1.1)],
                indices: [0, 2, 1, 0, 3, 2, 4, 5, 6, 4, 6, 7]
            )
            var standalone = PlacedModel(name: "Slab", mesh: slab, depth: 1.1, zTop: 0.1)
            standalone.reliefSplit = ReliefSplit(flip: .leftRight, splitDepth: 0.6, web: 0.04)
            twoSidedDoc.models = [standalone]

            var compParams = Relief3DParameters(modelID: ReliefModel.compositeSentinelID, target: .compositeRelief, resolution: 0.05)
            compParams.roughing.isEnabled = false
            compParams.finishing.stepover = 0.1
            let compChild = AnyOperation.relief3D(Relief3DOperation(setup: OperationSetup(name: "CompChild", toolID: ball.id), params: compParams))

            var botParams = Relief3DParameters(modelID: standalone.id, resolution: 0.05)
            botParams.roughing.isEnabled = false
            botParams.finishing.stepover = 0.1
            botParams.twoSided = TwoSidedSettings(side: .bottom)
            let botChild = AnyOperation.relief3D(Relief3DOperation(setup: OperationSetup(name: "Bot3D", toolID: ball.id), params: botParams))

            let ctx = CAMContext(document: twoSidedDoc, tools: lib)
            // Prove BOTH children succeed independently first!
            #expect((try compChild.generate(in: ctx)).count == 1)
            #expect((try botChild.generate(in: ctx)).count == 1)

            var botMixed = try #require(MergeOperation.merging([compChild, botChild], name: "Bot3DMerge"))
            botMixed.setup.shapeIDs = []

            for call in [
                { try AnyOperation.merge(botMixed).generate(in: ctx) },
                { try botMixed.generate(in: ctx) },
            ] {
                do {
                    _ = try call()
                    Issue.record("expected top-side composite rejection")
                } catch CAMError.invalidParameter(let msg) {
                    #expect(msg.contains("top side"), "Expected top-side error, got: \(msg)")
                }
            }
        }

        // Direct CAMCore execution when a secondary sheet is active in context.document
        var secActiveDoc = doc
        let primJob = doc.job
        secActiveDoc.activeSheetID = secSheetID
        secActiveDoc.activeSheetName = "Sheet 2"
        secActiveDoc.job = JobSetup(width: 6, height: 6, thickness: 1.5)
        secActiveDoc.otherSheets = [MaterialSheet(id: MaterialSheet.primaryID, name: "Sheet 1", job: primJob)]
        var secReliefParams = Relief3DParameters(modelID: ReliefModel.compositeSentinelID, target: .compositeRelief, resolution: 0.05)
        secReliefParams.roughing.isEnabled = false
        let secReliefOp = Relief3DOperation(setup: OperationSetup(name: "SecActiveRelief", toolID: ball.id), params: secReliefParams)
        #expect(throws: CAMError.self) {
            _ = try secReliefOp.generate(in: CAMContext(document: secActiveDoc, tools: lib))
        }
        var facingSetup = OperationSetup(name: "SecActiveFacing", toolID: ball.id, shapeIDs: [])
        facingSetup.projectOntoModelID = ReliefModel.compositeSentinelID
        let secFacingOp = AnyOperation.facing(FacingOperation(setup: facingSetup, params: FacingParameters()))
        #expect(throws: CAMError.self) {
            _ = try secFacingOp.generate(in: CAMContext(document: secActiveDoc, tools: lib))
        }
    }
}
