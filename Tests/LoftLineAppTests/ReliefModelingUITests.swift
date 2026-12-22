import CADCore
import CAMCore
import Foundation
import Testing
@testable import LoftLineApp
@testable import LoftLineKit

@Suite @MainActor struct ReliefModelingUITests {
    @Test func liveReliefEditCoalescesSliderUpdatesIntoOneUndoStep() throws {
        var docModel = Document(name: "UI", units: .inch, job: JobSetup(width: 8, height: 8, thickness: 0.75))
        let circle = Shape(name: "Circle", layerID: docModel.defaultLayerID,
                           paths: [ShapeFactory.circle(center: Vec2(4, 4), radius: 1.5)])
        docModel.add(circle)
        let comp = ReliefComponent(name: "Dome",
                                   source: .shape(ShapeRelief(shapeIDs: [circle.id], profile: .curved(angleDegrees: 45))),
                                   smoothStrength: 0.0)
        try ReliefCommands.addComponent(comp, in: &docModel)

        let doc = LoftLineDocument(project: LoftLineProject(document: docModel), toolLibrary: AppTestSupport.library())
        let undo = UndoManager()
        undo.groupsByEvent = false
        doc.undoManager = undo

        // Simulate 20 transient 60 Hz slider drag updates -> 0 undo steps recorded!
        for step in 1...20 {
            let val = Double(step) / 20.0
            doc.beginOrUpdateLiveReliefEdit { model in
                model.levels[0].components[0].smoothStrength = val
            }
        }
        #expect(!undo.canUndo)
        #expect(abs((doc.effectiveReliefModel?.levels[0].components[0].smoothStrength ?? 0) - 1.0) < 1e-6)
        #expect(doc.document.reliefModel?.levels[0].components[0].smoothStrength == 0.0)

        // Commit produces exactly ONE undo step!
        undo.beginUndoGrouping()
        doc.commitLiveReliefEdit(actionName: "Smooth Relief")
        undo.endUndoGrouping()
        #expect(doc.liveReliefEdit == nil)
        #expect(undo.canUndo)
        #expect(abs((doc.document.reliefModel?.levels[0].components[0].smoothStrength ?? 0) - 1.0) < 1e-6)

        // Single undo reverts all 20 slider ticks cleanly back to 0.0!
        undo.undo()
        #expect(abs((doc.document.reliefModel?.levels[0].components[0].smoothStrength ?? -1) - 0.0) < 1e-6)
    }

    @Test func reliefPreviewModelGeneratesUnderlayAndMatchesCompositeRestCandidates() throws {
        var docModel = Document(name: "Prev", units: .inch, job: JobSetup(width: 6, height: 6, thickness: 0.75))
        let circle = Shape(name: "C", layerID: docModel.defaultLayerID,
                           paths: [ShapeFactory.circle(center: Vec2(3, 3), radius: 1.5)])
        docModel.add(circle)
        let comp = ReliefComponent(name: "Dome",
                                   source: .shape(ShapeRelief(shapeIDs: [circle.id], profile: .curved(angleDegrees: 45))))
        try ReliefCommands.addComponent(comp, in: &docModel)

        let evaluated = try ReliefCompositor.evaluate(model: docModel.reliefModel!, document: docModel, strictForCAM: false)
        let img = ReliefPreviewModel.makeUnderlayImage(from: evaluated.grid, maxSide: 128)
        #expect(img != nil && (img?.width ?? 0) >= 64)

        // OperationEditor.restCandidates matches composite target and excludes single-model finish
        let ballID = AppTestSupport.library().library.tools[0].id
        let singleOp = AnyOperation.relief3D(Relief3DOperation(
            setup: OperationSetup(name: "Single", toolID: ballID),
            params: Relief3DParameters(modelID: UUID())
        ))
        let compOp1 = AnyOperation.relief3D(Relief3DOperation(
            setup: OperationSetup(name: "Comp1", toolID: ballID),
            params: Relief3DParameters(modelID: ReliefModel.compositeSentinelID, target: .compositeRelief)
        ))
        let compOp2 = AnyOperation.relief3D(Relief3DOperation(
            setup: OperationSetup(name: "Comp2", toolID: ballID),
            params: Relief3DParameters(modelID: ReliefModel.compositeSentinelID, target: .compositeRelief)
        ))
        let project = LoftLineProject(document: docModel, operations: [singleOp, compOp1, compOp2])
        let candidates = OperationEditor.restCandidates(before: compOp2.id, target: .compositeRelief, in: project)
        #expect(candidates.map(\.id) == [compOp1.id])
    }

    @Test func liveReliefPreviewComponentReplacesInsteadOfStacking() throws {
        var docModel = Document(name: "SheetPrev", units: .inch, job: JobSetup(width: 8, height: 8, thickness: 0.75))
        let circle = Shape(name: "C", layerID: docModel.defaultLayerID,
                           paths: [ShapeFactory.circle(center: Vec2(4, 4), radius: 1.5)])
        docModel.add(circle)
        let existing = ReliefComponent(name: "Existing",
                                       source: .shape(ShapeRelief(shapeIDs: [circle.id], profile: .flat)),
                                       baseHeight: 0.1)
        try ReliefCommands.addComponent(existing, in: &docModel)

        let doc = LoftLineDocument(project: LoftLineProject(document: docModel), toolLibrary: AppTestSupport.library())
        let previewID = UUID()
        for deg in [20.0, 40.0, 60.0, 80.0] {
            let previewComp = ReliefComponent(
                id: previewID,
                name: "Draft",
                source: .shape(ShapeRelief(shapeIDs: [circle.id], profile: .curved(angleDegrees: deg)))
            )
            doc.setLiveReliefPreviewComponent(previewComp)
        }
        // Repeated preview updates must keep exactly 2 components (1 committed + 1 draft), never 5!
        #expect(doc.effectiveReliefModel?.levels[0].components.count == 2)
        #expect(doc.effectiveReliefModel?.levels[0].components.last?.id == previewID)
        #expect(doc.document.reliefModel?.levels[0].components.count == 1)

        doc.cancelLiveReliefEdit()
        #expect(doc.liveReliefEdit == nil)
        #expect(doc.effectiveReliefModel?.levels[0].components.count == 1)
    }
}
