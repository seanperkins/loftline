import AppKit
import CADCore
import CAMCore
import Foundation
import UniformTypeIdentifiers
import LoftLineKit

extension LoftLineDocument {
    /// Active relief model for display/preview: transient `liveReliefEdit` while dragging a slider
    /// or previewing a creation sheet, otherwise the committed `document.reliefModel`.
    var effectiveReliefModel: ReliefModel? {
        liveReliefEdit ?? document.reliefModel
    }

    /// Starts or updates a transient live preview draft (no undo snapshot, no `perform`, no `VariableLinks.reconcile`).
    func beginOrUpdateLiveReliefEdit(_ mutate: (inout ReliefModel) -> Void) {
        var model = liveReliefEdit ?? document.reliefModel ?? ReliefModel()
        mutate(&model)
        liveReliefEdit = model
    }

    /// Commits the current `liveReliefEdit` as a single undoable step and clears the transient draft.
    func commitLiveReliefEdit(actionName: String = "Edit 3D Relief") {
        guard let draft = liveReliefEdit else { return }
        liveReliefEdit = nil
        do {
            try draft.validate()
        } catch {
            report(AlertMessage(title: "Invalid 3D Relief", message: ToolpathCalculator.describe(error)))
            return
        }
        guard draft != document.reliefModel else { return }
        perform(actionName) { project in
            project.document.reliefModel = draft
        }
    }

    /// Discards any in-flight transient live preview draft without touching undo history.
    func cancelLiveReliefEdit() {
        liveReliefEdit = nil
    }

    /// Rebuilds the transient preview draft from the committed relief model with a single
    /// preview component appended so repeated sheet slider updates replace instead of stacking.
    func setLiveReliefPreviewComponent(_ component: ReliefComponent) {
        var draft = document.reliefModel ?? ReliefModel()
        if draft.levels.isEmpty { draft.levels = [ReliefLevel(name: "Level 1")] }
        draft.levels[0].components.append(component)
        liveReliefEdit = draft
    }

    /// Runs a validated `ReliefCommands` mutation as one undoable step, reporting any error in `alert`.
    func performRelief(_ actionName: String, _ mutation: (inout Document) throws -> Void) {
        let hadComponents = document.reliefModel?.hasComponents ?? false
        var copy = document
        do {
            try mutation(&copy)
        } catch {
            report(AlertMessage(title: actionName, message: ToolpathCalculator.describe(error)))
            return
        }
        liveReliefEdit = nil
        perform(actionName) { project in
            project.document = copy
        }
        if !hadComponents, copy.reliefModel?.hasComponents == true {
            preview3DMode = .model
        }
    }

    /// Exports the composite 3D relief as a watertight millimeter binary STL via `NSSavePanel`.
    func exportCompositeSTL() {
        guard let relief = document.reliefModel, relief.hasComponents else { return }
        let mesh: Mesh3D
        do {
            mesh = try ReliefCompositor.exportMesh(for: relief, document: document)
        } catch {
            report(AlertMessage(title: "Export 3D Model (STL)", message: ToolpathCalculator.describe(error)))
            return
        }
        let stlData = STLExporter.binarySTL(from: mesh, units: document.units)
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "stl") ?? .data]
        panel.nameFieldStringValue = "\(document.name).stl"
        panel.title = "Export 3D Model (STL)"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try stlData.write(to: url, options: .atomic)
        } catch {
            report(AlertMessage(title: "Export 3D Model (STL)", message: error.localizedDescription))
        }
    }

    /// Imports an STL/OBJ/DAE mesh directly into `document.reliefModel` as a `.mesh` component.
    func importReliefMeshPanel() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = ["stl", "obj", "dae"].compactMap { UTType(filenameExtension: $0) }
        panel.allowsMultipleSelection = false
        panel.title = "Import 3D Model into Relief"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data = try Data(contentsOf: url)
            let ext = url.pathExtension.lowercased()
            let mesh: Mesh3D
            switch ext {
            case "obj": mesh = try OBJImporter().importMesh(from: data, targetUnits: document.units)
            case "dae": mesh = try DAEImporter().importMesh(from: data, targetUnits: document.units)
            default: mesh = try STLImporter().importMesh(from: data, targetUnits: document.units)
            }
            guard let b = mesh.bounds else {
                report(AlertMessage(title: "Import 3D Model", message: "The selected mesh contains no triangles."))
                return
            }
            let job = document.job(ofSheet: MaterialSheet.primaryID) ?? document.job
            let w = max(b.max.x - b.min.x, 1e-3)
            let h = max(b.max.y - b.min.y, 1e-3)
            let scale = min(1.0, min((job.width * 0.8) / w, (job.height * 0.8) / h))
            let rectW = w * scale, rectH = h * scale
            let rect = Rect2(x: (job.width - rectW) * 0.5, y: (job.height - rectH) * 0.5, width: rectW, height: rectH)
            let baseZ = min(max(b.max.z - b.min.z, 0.05) * scale, job.thickness * 0.75)
            let comp = ReliefComponent(
                name: url.deletingPathExtension().lastPathComponent,
                combineMode: .mergeHigh,
                source: .mesh(MeshRelief(mesh: mesh, baseRect: rect, baseHeightZ: baseZ))
            )
            performRelief("Import 3D Model to Relief") { doc in
                try ReliefCommands.addComponent(comp, in: &doc)
                self.selectedReliefComponentID = comp.id
            }
        } catch {
            report(AlertMessage(title: "Import 3D Model", message: error.localizedDescription))
        }
    }
}
