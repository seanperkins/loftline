import CADCore
import CAMCore
import Foundation
import PostCore
import Testing
@testable import LoftLineKit

@Suite struct ReliefKitTests {
    private func makeDoc(width: Double = 8, height: Double = 8, thickness: Double = 0.75,
                         zZero: ZZeroMode = .materialTop) -> Document {
        Document(name: "KitRelief", units: .inch,
                 job: JobSetup(width: width, height: height, thickness: thickness, zZero: zZero))
    }

    @Test func reliefCommandsCRUDCopyBakeAndDiagnostics() throws {
        var doc = makeDoc()
        let circle = Shape(name: "C1", layerID: doc.defaultLayerID,
                           paths: [ShapeFactory.circle(center: Vec2(4, 4), radius: 1.5)])
        doc.add(circle)

        // Add component via ReliefCommands
        let comp = ReliefComponent(name: "Dome",
                                   source: .shape(ShapeRelief(shapeIDs: [circle.id], profile: .curved(angleDegrees: 45))),
                                   baseHeight: 0.1)
        try ReliefCommands.addComponent(comp, in: &doc)
        #expect(doc.reliefModel?.hasComponents == true)
        #expect(ReliefCommands.diagnostics(for: doc).isEmpty)

        // Duplicate, add second level, move, reorder
        let copy = try ReliefCommands.duplicateComponent(id: comp.id, in: &doc)
        let lvl2 = try ReliefCommands.addLevel(named: "Recess", combineMode: .subtract, in: &doc)
        try ReliefCommands.moveComponent(id: copy.id, toLevel: lvl2.id, in: &doc)
        #expect(doc.reliefModel?.levels[1].components.count == 1)
        let lvl1ID = doc.reliefModel!.levels[0].id
        try ReliefCommands.reorderLevels(orderedIDs: [lvl2.id, lvl1ID], in: &doc)
        #expect(doc.reliefModel?.levels[0].id == lvl2.id)

        // Bake single component in place
        let baked = try ReliefCommands.bakeComponent(id: comp.id, in: &doc)
        if case .baked = baked.source { } else { Issue.record("expected baked source") }

        // Bake visible composite
        let bakedAll = try ReliefCommands.bakeVisible(named: "Merged", replaceVisible: true, in: &doc)
        #expect(doc.reliefModel?.levels.count == 1)
        #expect(doc.reliefModel?.levels[0].components.first?.id == bakedAll.id)

        // Copy standalone PlacedModel into relief (without mutating doc.models)
        let mesh = Mesh3D(vertices: [Vec3(0, 0, 0), Vec3(2, 0, 0), Vec3(0, 2, 0.4)], indices: [0, 1, 2])
        let placed = PlacedModel(name: "Imported", mesh: mesh, depth: 0.5, zTop: 0.12)
        doc.models = [placed]
        doc.reliefModel = nil // empty reliefModel should inherit placed.zTop
        let copied = try ReliefCommands.copyPlacedModelIntoRelief(id: placed.id, in: &doc)
        #expect(doc.models.count == 1 && doc.models[0].id == placed.id)
        #expect(copied.id != placed.id)
        #expect(abs((doc.reliefModel?.zPlacement.gapAboveModel ?? -1) - 0.12) < 1e-6)

        // Diagnostics detect missing, keep-out, and secondary-sheet vectors
        var keepOutLayer = Layer(name: "Clamps")
        keepOutLayer.keepOut = LayerKeepOut(height: 0.5)
        doc.layers.append(keepOutLayer)
        let clampShape = Shape(name: "Clamp", layerID: keepOutLayer.id,
                               paths: [ShapeFactory.rectangle(Rect2(x: 0.5, y: 0.5, width: 1, height: 1))])
        doc.add(clampShape)
        let badComp = ReliefComponent(name: "Bad",
                                      source: .shape(ShapeRelief(shapeIDs: [clampShape.id, UUID()], profile: .flat)))
        try ReliefCommands.addComponent(badComp, in: &doc)
        let diags = ReliefCommands.diagnostics(for: doc)
        #expect(diags.count == 2)
    }

    @Test func operationFactoryDefaultsToCompositeReliefWhenModelsEmpty() throws {
        var doc = makeDoc()
        let c = Shape(name: "Circle", layerID: doc.defaultLayerID,
                      paths: [ShapeFactory.circle(center: Vec2(4, 4), radius: 1.5)])
        doc.add(c)
        try ReliefCommands.addComponent(
            ReliefComponent(name: "Dome", source: .shape(ShapeRelief(shapeIDs: [c.id], profile: .curved(angleDegrees: 45)))),
            in: &doc
        )
        #expect(doc.models.isEmpty)
        let proj = LoftLineProject(document: doc)
        let op = try #require(OperationFactory.make(kind: .relief3D, project: proj, library: ToolLibrary.seeded, shapeIDs: []))
        guard case .relief3D(let r) = op else { Issue.record("expected relief3D"); return }
        #expect(r.params.effectiveTarget == .compositeRelief)
        #expect(r.params.modelID == ReliefModel.compositeSentinelID)
    }

    @Test func unitScalingRoundTripsFullReliefModel() throws {
        var doc = makeDoc(width: 10, height: 10, thickness: 1.0)
        let png = try #require(RasterCodec.encodeRGBA8PNG(width: 2, height: 2, rgba: [UInt8](repeating: 255, count: 16)))
        let blob = RasterBlob(data: png)
        let mesh = Mesh3D(vertices: [Vec3(0, 0, 0), Vec3(2, 0, 0), Vec3(0, 2, 0.5)], indices: [0, 1, 2])
        let comps: [ReliefComponent] = [
            ReliefComponent(name: "S", source: .shape(ShapeRelief(shapeIDs: [], profile: .curved(angleDegrees: 45), heightLimit: .limit(0.4))),
                            shapeHeight: 0.5, baseHeight: 0.1,
                            tilt: ReliefTilt(localAnchor: Vec2(0, 0), localDirectionPoint: Vec2(1, 0), angleDegrees: 10),
                            fade: ReliefFade(localAnchor: Vec2(0, 0), localDirectionPoint: Vec2(0, 1), percent: 40),
                            smoothStrength: 0.3),
            ReliefComponent(name: "DM", source: .depthMap(DepthMapRelief(png: blob, pixelWidth: 2, pixelHeight: 2,
                                                                         rect: Rect2(x: 1, y: 2, width: 3, height: 4), zHeight: 0.5)),
                            transform: ReliefTransform(offset: Vec2(0.5, 0.25), scaleX: 1.5, scaleY: 1.5, rotationDegrees: 30)),
            ReliefComponent(name: "M", source: .mesh(MeshRelief(mesh: mesh, baseRect: Rect2(x: 1, y: 1, width: 2, height: 2), baseHeightZ: 0.5))),
            ReliefComponent(name: "B", source: .baked(BakedRelief(bounds: Rect2(x: 0, y: 0, width: 10, height: 10),
                                                                  columns: 2, rows: 2, minHeight: 0, maxHeight: 0.5, png: blob))),
        ]
        doc.reliefModel = ReliefModel(levels: [ReliefLevel(name: "L1", components: comps)],
                                      zPlacement: ReliefZPlacement(gapAboveModel: 0.1, targetThickness: 0.6, zeroPlane: true))

        let mm = doc.converted(to: .millimeter)
        let rm = try #require(mm.reliefModel)
        #expect(abs(rm.zPlacement.gapAboveModel - 2.54) < 1e-6)
        #expect(abs((rm.zPlacement.targetThickness ?? 0) - 15.24) < 1e-6)
        #expect(abs(rm.levels[0].components[0].baseHeight - 2.54) < 1e-6)
        #expect(abs((rm.levels[0].components[0].tilt?.angleDegrees ?? 0) - 10.0) < 1e-9)
        #expect(abs((rm.levels[0].components[0].fade?.percent ?? 0) - 40.0) < 1e-9)
        #expect(abs(rm.levels[0].components[0].smoothStrength - 0.3) < 1e-9)
        #expect(abs(rm.levels[0].components[1].transform.offset.x - 12.7) < 1e-6)
        #expect(abs(rm.levels[0].components[1].transform.scaleX - 1.5) < 1e-9)

        let back = mm.converted(to: .inch)
        let rb = try #require(back.reliefModel)
        #expect(abs(rb.zPlacement.gapAboveModel - 0.1) < 1e-6)
        #expect(abs(rb.levels[0].components[0].baseHeight - 0.1) < 1e-6)
        #expect(abs(rb.levels[0].components[1].transform.offset.x - 0.5) < 1e-6)
    }

    @Test func projectPostRejectsDuplicateIDsAcrossModelsAndReliefAndSentinelID() throws {
        let sharedID = UUID()
        var doc = makeDoc()
        let mesh = Mesh3D(vertices: [Vec3(0, 0, 0), Vec3(1, 0, 0), Vec3(0, 1, 0.2)], indices: [0, 1, 2])
        doc.models = [PlacedModel(id: sharedID, name: "M1", mesh: mesh, depth: 0.3, zTop: 0)]
        doc.reliefModel = ReliefModel(levels: [
            ReliefLevel(name: "L1", components: [
                ReliefComponent(id: sharedID, name: "C1", source: .shape(ShapeRelief(shapeIDs: [], profile: .flat)))
            ])
        ])
        #expect(throws: LoftLineIOError.self) {
            try ProjectPost.rejectDuplicateIDs(in: LoftLineProject(document: doc))
        }

        // Sentinel ID on PlacedModel also rejected
        var doc2 = makeDoc()
        doc2.models = [PlacedModel(id: ReliefModel.compositeSentinelID, name: "Bad", mesh: mesh, depth: 0.3, zTop: 0)]
        #expect(throws: LoftLineIOError.self) {
            try ProjectPost.rejectDuplicateIDs(in: LoftLineProject(document: doc2))
        }
    }

    @Test func preflightChecksModelsDeeperThanPrimarySheetEvenWhenSecondarySheetActive() throws {
        for zZero in [ZZeroMode.materialTop, ZZeroMode.spoilboard] {
            var doc = makeDoc(width: 6, height: 6, thickness: 0.5, zZero: zZero) // primary is 0.5" thick
            let s = Shape(name: "Slab", layerID: doc.defaultLayerID,
                          paths: [ShapeFactory.rectangle(Rect2(x: 1, y: 1, width: 4, height: 4))])
            doc.add(s)
            try ReliefCommands.addComponent(
                ReliefComponent(name: "Deep", source: .shape(ShapeRelief(shapeIDs: [s.id], profile: .flat)), baseHeight: 0.8),
                in: &doc
            )
            // Switch active sheet to a thick secondary sheet (2.0" thick) — preflight must still check primary (0.5")!
            let secID = UUID()
            let primaryJob = doc.job
            doc.activeSheetID = secID
            doc.activeSheetName = "Sheet 2"
            doc.job = JobSetup(width: 6, height: 6, thickness: 2.0, zZero: zZero)
            doc.otherSheets = [MaterialSheet(id: MaterialSheet.primaryID, name: "Sheet 1", job: primaryJob)]

            let issues = PreflightChecks.modelsDeeperThanStock(doc)
            #expect(issues.contains { $0.message.contains("Composite 3D relief") && $0.message.contains("primary sheet") })
        }
    }

    @Test func sheetScopedTwoSidedSupportAndCompositeRestrictions() throws {
        for (topZ, bottomZ) in [(ZZeroMode.materialTop, ZZeroMode.spoilboard),
                                (ZZeroMode.spoilboard, ZZeroMode.materialTop)] {
            // Primary sheet is two-sided; secondary sheet is single-sided and currently active.
            var twoJob = JobSetup(width: 8, height: 8, thickness: 1.0, zZero: topZ)
            twoJob.twoSided = TwoSidedSetup(flip: .leftRight, bottomZZero: bottomZ)

            var doc = Document(name: "TwoSheet", units: .inch, job: JobSetup(width: 8, height: 8, thickness: 0.75, zZero: .materialTop))
            let secID = UUID()
            doc.activeSheetID = secID
            doc.activeSheetName = "Single"
            doc.otherSheets = [MaterialSheet(id: MaterialSheet.primaryID, name: "PrimaryTwo", job: twoJob)]

            // Bottom-side legacy 3D relief op on primary two-sided sheet (via boundary shape on primary sheet's bottom layer)
            var bottomLayer = Layer(name: "Bottom"); bottomLayer.side = .bottom; bottomLayer.sheetID = MaterialSheet.primaryID
            var topLayer = Layer(name: "Top"); topLayer.side = .top; topLayer.sheetID = MaterialSheet.primaryID
            var secLayer = Layer(name: "Sec"); secLayer.side = .top; secLayer.sheetID = secID
            doc.layers = [topLayer, bottomLayer, secLayer]

            let topShape = Shape(name: "TopS", layerID: topLayer.id,
                                 paths: [ShapeFactory.rectangle(Rect2(x: 1, y: 1, width: 2, height: 2))])
            let botShape = Shape(name: "BotS", layerID: bottomLayer.id,
                                 paths: [ShapeFactory.rectangle(Rect2(x: 1, y: 1, width: 2, height: 2))])
            let secShape = Shape(name: "SecS", layerID: secLayer.id,
                                 paths: [ShapeFactory.rectangle(Rect2(x: 1, y: 1, width: 2, height: 2))])
            doc.shapes = [topShape, botShape, secShape]

            let mesh = Mesh3D(vertices: [Vec3(0, 0, 0), Vec3(2, 0, 0), Vec3(0, 2, 0.4)], indices: [0, 1, 2])
            var placed = PlacedModel(name: "M", mesh: mesh, depth: 0.6, zTop: 0.1)
            placed.reliefSplit = ReliefSplit(flip: .leftRight, splitDepth: 0.35, web: 0.04)
            doc.models = [placed]

            var botReliefParams = Relief3DParameters(modelID: placed.id)
            botReliefParams.twoSided = TwoSidedSettings(side: .bottom)
            let botReliefOp = AnyOperation.relief3D(Relief3DOperation(
                setup: OperationSetup(name: "BotRelief", toolID: ToolLibrary.seeded.tools[0].id),
                params: botReliefParams
            ))
            let mixedOp = AnyOperation.profile(ProfileOperation(
                setup: OperationSetup(name: "Mixed", toolID: ToolLibrary.seeded.tools[0].id, shapeIDs: [topShape.id, botShape.id]),
                params: ProfileParameters()
            ))

            let project = LoftLineProject(document: doc, operations: [botReliefOp, mixedOp])
            // Bottom-side relief on primary sheet MUST get bottomZZero even while single-sided secID is active!
            let resolvedJob = try project.machiningJob(for: botReliefOp).get()
            #expect(resolvedJob.zZero == bottomZ)

            // Mixed-side 2D vectors MUST still fail with .sides
            if case .failure(let err) = project.machiningJob(for: mixedOp) {
                #expect(err == .sides)
            } else {
                Issue.record("expected .sides failure for mixed-side 2D vectors")
            }

            // Bottom-side composite projection must fail via ToolpathCalculator
            var docWithRelief = doc
            docWithRelief.reliefModel = ReliefModel(levels: [
                ReliefLevel(name: "L1", components: [
                    ReliefComponent(name: "D", source: .shape(ShapeRelief(shapeIDs: [topShape.id], profile: .flat)), baseHeight: 0.2)
                ])
            ])
            var botProjSetup = OperationSetup(name: "BotProj", toolID: ToolLibrary.seeded.tools[0].id, shapeIDs: [botShape.id])
            botProjSetup.projectOntoModelID = ReliefModel.compositeSentinelID
            let botProjOp = AnyOperation.profile(ProfileOperation(setup: botProjSetup, params: ProfileParameters()))
            let botRes = ToolpathCalculator.calculate(botProjOp, project: LoftLineProject(document: docWithRelief),
                                                      library: ToolLibrary.seeded, designRevision: 1, rapidRate: 300)
            #expect(botRes.error != nil)

            // Secondary-sheet composite projection must fail via ToolpathCalculator
            var secProjSetup = OperationSetup(name: "SecProj", toolID: ToolLibrary.seeded.tools[0].id, shapeIDs: [secShape.id])
            secProjSetup.projectOntoModelID = ReliefModel.compositeSentinelID
            let secProjOp = AnyOperation.profile(ProfileOperation(setup: secProjSetup, params: ProfileParameters()))
            let secRes = ToolpathCalculator.calculate(secProjOp, project: LoftLineProject(document: docWithRelief),
                                                      library: ToolLibrary.seeded, designRevision: 1, rapidRate: 300)
            #expect(secRes.error != nil)

            // Valid primary-sheet top-side composite relief & composite projection MUST succeed while Sheet 2 is active!
            do {
                let projSecActive = LoftLineProject(document: docWithRelief)
                var topReliefParams = Relief3DParameters(modelID: ReliefModel.compositeSentinelID, target: .compositeRelief, resolution: 0.05)
                topReliefParams.roughing.isEnabled = false
                topReliefParams.finishing.stepover = 0.1
                let topReliefOp = AnyOperation.relief3D(Relief3DOperation(
                    setup: OperationSetup(name: "PrimaryComp", toolID: ToolLibrary.seeded.tools[3].id),
                    params: topReliefParams
                ))
                let topReliefRes = ToolpathCalculator.calculate(topReliefOp, project: projSecActive,
                                                                library: ToolLibrary.seeded, designRevision: 1, rapidRate: 300)
                #expect(topReliefRes.error == nil && !topReliefRes.toolpaths.isEmpty,
                        "Expected primary composite relief to succeed while secondary sheet is active, got: \(topReliefRes.error ?? "empty")")

                var topProjSetup = OperationSetup(name: "TopProj", toolID: ToolLibrary.seeded.tools[0].id, shapeIDs: [topShape.id])
                topProjSetup.projectOntoModelID = ReliefModel.compositeSentinelID
                let topProjOp = AnyOperation.profile(ProfileOperation(setup: topProjSetup, params: ProfileParameters()))
                let topProjRes = ToolpathCalculator.calculate(topProjOp, project: projSecActive,
                                                              library: ToolLibrary.seeded, designRevision: 1, rapidRate: 300)
                #expect(topProjRes.error == nil && !topProjRes.toolpaths.isEmpty,
                        "Expected primary composite projection to succeed while secondary sheet is active, got: \(topProjRes.error ?? "empty")")
            }

            // Merged operations: pair each projected profile with an unprojected fresh-ID copy on the SAME vector so
            // machiningJob(for:) succeeds on the unprojected pair and only the composite guard rejects!
            for (shapeID, projectedOp) in [(botShape.id, botProjOp), (secShape.id, secProjOp)] {
                let plainA = AnyOperation.profile(ProfileOperation(
                    setup: OperationSetup(name: "PlainA", toolID: ToolLibrary.seeded.tools[0].id, shapeIDs: [shapeID]),
                    params: ProfileParameters()
                ))
                let plainB = AnyOperation.profile(ProfileOperation(
                    setup: OperationSetup(name: "PlainB", toolID: ToolLibrary.seeded.tools[0].id, shapeIDs: [shapeID]),
                    params: ProfileParameters()
                ))
                // Unprojected pair on the same bottom/secondary vector MUST succeed
                let unprojMerge = AnyOperation.merge(try #require(MergeOperation.merging([plainA, plainB], name: "UnprojMerge")))
                let unprojRes = ToolpathCalculator.calculate(unprojMerge, project: LoftLineProject(document: docWithRelief),
                                                             library: ToolLibrary.seeded, designRevision: 1, rapidRate: 300)
                #expect(unprojRes.error == nil, "Expected unprojected merge on same vector to succeed, got: \(unprojRes.error ?? "")")

                // Projected child paired with unprojected same-vector sibling MUST fail with composite-specific error
                let projMerge = AnyOperation.merge(try #require(MergeOperation.merging([plainA, projectedOp], name: "ProjMerge")))
                let projRes = ToolpathCalculator.calculate(projMerge, project: LoftLineProject(document: docWithRelief),
                                                           library: ToolLibrary.seeded, designRevision: 1, rapidRate: 300)
                #expect(projRes.error?.contains("Composite 3D relief") == true, "Expected composite error, got: \(projRes.error ?? "nil")")

                // Outer .merge holding projectOntoModelID = compositeSentinelID with empty shapeIDs
                var outerProjMerge = try #require(MergeOperation.merging([plainA], name: "OuterMergeProj"))
                outerProjMerge.setup.shapeIDs = []
                outerProjMerge.setup.projectOntoModelID = ReliefModel.compositeSentinelID
                let outerRes = ToolpathCalculator.calculate(.merge(outerProjMerge), project: LoftLineProject(document: docWithRelief),
                                                            library: ToolLibrary.seeded, designRevision: 1, rapidRate: 300)
                #expect(outerRes.error?.contains("Composite 3D relief") == true, "Expected composite error for outer merge, got: \(outerRes.error ?? "nil")")

                // Outer .merge with empty shapeIDs mixing a .compositeRelief child and an unprojected denied sibling
                var cParams = Relief3DParameters(modelID: ReliefModel.compositeSentinelID, target: .compositeRelief, resolution: 0.05)
                cParams.roughing.isEnabled = false
                let compChild = AnyOperation.relief3D(Relief3DOperation(
                    setup: OperationSetup(name: "CompChild", toolID: ToolLibrary.seeded.tools[3].id), params: cParams
                ))
                var mixedMerge = try #require(MergeOperation.merging([compChild, plainA], name: "MixedMerge"))
                mixedMerge.setup.shapeIDs = []
                let mixedRes = ToolpathCalculator.calculate(.merge(mixedMerge), project: LoftLineProject(document: docWithRelief),
                                                            library: ToolLibrary.seeded, designRevision: 1, rapidRate: 300)
                #expect(mixedRes.error?.contains("Composite 3D relief") == true, "Expected composite error for mixed merge, got: \(mixedRes.error ?? "nil")")
            }

            // Composite relief op with bottom-side or secondary-sheet boundaryShapeIDs fails via ToolpathCalculator
            for badBoundID in [botShape.id, secShape.id] {
                var rParams = Relief3DParameters(modelID: ReliefModel.compositeSentinelID, target: .compositeRelief)
                rParams.boundaryShapeIDs = [badBoundID]
                let rOp = AnyOperation.relief3D(Relief3DOperation(
                    setup: OperationSetup(name: "BadBound", toolID: ToolLibrary.seeded.tools[3].id),
                    params: rParams
                ))
                let rRes = ToolpathCalculator.calculate(rOp, project: LoftLineProject(document: docWithRelief),
                                                        library: ToolLibrary.seeded, designRevision: 1, rapidRate: 300)
                #expect(rRes.error != nil)
            }

            // ReliefCommands.diagnostics flags bottom-side vectors on a two-sided primary sheet
            var docBotDiag = docWithRelief
            docBotDiag.reliefModel = ReliefModel(levels: [
                ReliefLevel(name: "L1", components: [
                    ReliefComponent(name: "BotComp", source: .shape(ShapeRelief(shapeIDs: [botShape.id], profile: .flat)))
                ])
            ])
            let botDiags = ReliefCommands.diagnostics(for: docBotDiag)
            #expect(botDiags.contains { $0.message.contains("bottom side") })
        }
    }

    @Test func gcodeValidatorPassesCompositeReliefAcrossAllCombineModesAndBothZZeroModes() throws {
        let lib = ToolLibrary.seeded
        let ball = try #require(lib.tools.first { $0.kind == .ballNose })
        let post = BuiltInPosts.avidMach4Inch

        for zZero in [ZZeroMode.materialTop, ZZeroMode.spoilboard] {
            for mode in ReliefCombineMode.allCases {
                var doc = makeDoc(width: 6, height: 6, thickness: 0.75, zZero: zZero)
                let rect = Shape(name: "R", layerID: doc.defaultLayerID,
                                 paths: [ShapeFactory.rectangle(Rect2(x: 2, y: 2, width: 2, height: 2))])
                doc.add(rect)
                let comp = ReliefComponent(name: "C", combineMode: mode,
                                           source: .shape(ShapeRelief(shapeIDs: [rect.id], profile: .flat)),
                                           baseHeight: 0.25)
                doc.reliefModel = ReliefModel(levels: [ReliefLevel(name: "L1", components: [comp])],
                                              resolution: .standard)

                var params = Relief3DParameters(modelID: ReliefModel.compositeSentinelID, target: .compositeRelief, resolution: 0.05)
                params.roughing.isEnabled = false
                params.finishing.isEnabled = true
                params.finishing.stepover = 0.1
                let op = AnyOperation.relief3D(Relief3DOperation(setup: OperationSetup(name: "Finish", toolID: ball.id), params: params))
                let proj = LoftLineProject(document: doc, operations: [op], tools: [ball])
                let calc = ToolpathCalculator.calculate(op, project: proj, library: lib, designRevision: 1, rapidRate: 300)
                #expect(calc.error == nil, "mode=\(mode) zZero=\(zZero): \(calc.error ?? "")")
                #expect(!calc.toolpaths.isEmpty)

                let exported = GCodeExporter.export(
                    project: proj, toolpaths: calc.toolpaths, profile: post,
                    jobName: "relief-\(mode)",
                    expected: .operations([op], results: [op.id: calc])
                )
                #expect(exported.text != nil, "mode=\(mode) zZero=\(zZero): \(exported.errorMessage ?? "")")
                let errors = exported.issues.filter { $0.severity == .error }
                #expect(errors.isEmpty, "Validator errors for mode=\(mode) zZero=\(zZero): \(errors)")
            }
        }
    }
}
