import CADCore
import CAMCore
import Foundation

/// Shared, validated command layer for all `Document.reliefModel` mutations, used by `LoftLineApp`,
/// `LoftLineMCP`, and `CoreService`. Every mutating command validates via `reliefModel.validate()`.
public enum ReliefCommands {
    @discardableResult
    public static func ensureReliefModel(in doc: inout Document) -> ReliefModel {
        if let existing = doc.reliefModel {
            if existing.levels.isEmpty {
                var updated = existing
                updated.levels = [ReliefLevel(name: "Level 1")]
                doc.reliefModel = updated
                return updated
            }
            return existing
        }
        let created = ReliefModel(levels: [ReliefLevel(name: "Level 1")])
        doc.reliefModel = created
        return created
    }

    /// Copies a standalone `PlacedModel` into `doc.reliefModel` as a `.mesh` component with a fresh UUID,
    /// leaving `doc.models` untouched.
    @discardableResult
    public static func copyPlacedModelIntoRelief(id modelID: UUID, intoLevel levelID: UUID? = nil,
                                                 in doc: inout Document) throws -> ReliefComponent {
        guard let placed = doc.model(id: modelID) else {
            throw CAMError.missingModel(modelID)
        }
        let wasEmpty = !(doc.reliefModel?.hasComponents ?? false)
        var model = ensureReliefModel(in: &doc)
        let targetIndex = levelIndex(levelID, in: model)
        let comp = ReliefComponent(
            id: UUID(),
            name: placed.name,
            isVisible: true,
            combineMode: .mergeHigh,
            source: .mesh(MeshRelief(
                mesh: placed.mesh,
                baseRect: placed.footprint,
                baseHeightZ: max(placed.depth - placed.zTop, 0)
            ))
        )
        model.levels[targetIndex].components.append(comp)
        if wasEmpty {
            model.zPlacement.gapAboveModel = max(0, placed.zTop)
        }
        try model.validate()
        doc.reliefModel = model
        return comp
    }

    // MARK: Levels

    @discardableResult
    public static func addLevel(named name: String, combineMode: ReliefCombineMode = .add,
                                in doc: inout Document) throws -> ReliefLevel {
        var model = ensureReliefModel(in: &doc)
        let level = ReliefLevel(id: UUID(), name: name, isVisible: true, combineMode: combineMode, components: [])
        model.levels.append(level)
        try model.validate()
        doc.reliefModel = model
        return level
    }

    public static func updateLevel(id: UUID, name: String? = nil, isVisible: Bool? = nil,
                                   combineMode: ReliefCombineMode? = nil, in doc: inout Document) throws {
        guard var model = doc.reliefModel,
              let idx = model.levels.firstIndex(where: { $0.id == id }) else {
            throw CAMError.invalidParameter("Relief level not found.")
        }
        if let name { model.levels[idx].name = name }
        if let isVisible { model.levels[idx].isVisible = isVisible }
        if let combineMode { model.levels[idx].combineMode = combineMode }
        try model.validate()
        doc.reliefModel = model
    }

    public static func removeLevel(id: UUID, in doc: inout Document) throws {
        guard var model = doc.reliefModel,
              let idx = model.levels.firstIndex(where: { $0.id == id }) else {
            throw CAMError.invalidParameter("Relief level not found.")
        }
        model.levels.remove(at: idx)
        if model.levels.isEmpty {
            model.levels = [ReliefLevel(name: "Level 1")]
        }
        try model.validate()
        doc.reliefModel = model
    }

    public static func reorderLevels(orderedIDs: [UUID], in doc: inout Document) throws {
        guard var model = doc.reliefModel else { return }
        let byID = Dictionary(uniqueKeysWithValues: model.levels.map { ($0.id, $0) })
        guard orderedIDs.count == model.levels.count, Set(orderedIDs).count == orderedIDs.count else {
            throw CAMError.invalidParameter("Level reorder list must include every level ID exactly once.")
        }
        let reordered = try orderedIDs.map { id -> ReliefLevel in
            guard let l = byID[id] else { throw CAMError.invalidParameter("Unknown level ID \(id.uuidString).") }
            return l
        }
        model.levels = reordered
        try model.validate()
        doc.reliefModel = model
    }

    // MARK: Components

    @discardableResult
    public static func addComponent(_ component: ReliefComponent, toLevel levelID: UUID? = nil,
                                    in doc: inout Document) throws -> ReliefComponent {
        var model = ensureReliefModel(in: &doc)
        let idx = levelIndex(levelID, in: model)
        model.levels[idx].components.append(component)
        try model.validate()
        doc.reliefModel = model
        return component
    }

    public static func updateComponent(_ component: ReliefComponent, in doc: inout Document) throws {
        guard var model = doc.reliefModel else {
            throw CAMError.invalidParameter("Document has no relief model.")
        }
        var found = false
        for li in model.levels.indices {
            if let ci = model.levels[li].components.firstIndex(where: { $0.id == component.id }) {
                model.levels[li].components[ci] = component
                found = true
                break
            }
        }
        guard found else { throw CAMError.invalidParameter("Relief component not found.") }
        try model.validate()
        doc.reliefModel = model
    }

    public static func removeComponent(id: UUID, in doc: inout Document) throws {
        guard var model = doc.reliefModel else { return }
        var removed = false
        for li in model.levels.indices {
            if let ci = model.levels[li].components.firstIndex(where: { $0.id == id }) {
                model.levels[li].components.remove(at: ci)
                removed = true
                break
            }
        }
        guard removed else { throw CAMError.invalidParameter("Relief component not found.") }
        try model.validate()
        doc.reliefModel = model
    }

    @discardableResult
    public static func duplicateComponent(id: UUID, in doc: inout Document) throws -> ReliefComponent {
        guard var model = doc.reliefModel else {
            throw CAMError.invalidParameter("Document has no relief model.")
        }
        for li in model.levels.indices {
            if let ci = model.levels[li].components.firstIndex(where: { $0.id == id }) {
                var copy = model.levels[li].components[ci]
                copy.id = UUID()
                copy.name = "\(copy.name) Copy"
                model.levels[li].components.insert(copy, at: ci + 1)
                try model.validate()
                doc.reliefModel = model
                return copy
            }
        }
        throw CAMError.invalidParameter("Relief component not found.")
    }

    public static func moveComponent(id: UUID, toLevel targetLevelID: UUID, atIndex index: Int? = nil,
                                     in doc: inout Document) throws {
        guard var model = doc.reliefModel else {
            throw CAMError.invalidParameter("Document has no relief model.")
        }
        var extracted: ReliefComponent?
        for li in model.levels.indices {
            if let ci = model.levels[li].components.firstIndex(where: { $0.id == id }) {
                extracted = model.levels[li].components.remove(at: ci)
                break
            }
        }
        guard let comp = extracted,
              let targetLi = model.levels.firstIndex(where: { $0.id == targetLevelID }) else {
            throw CAMError.invalidParameter("Component or destination level not found.")
        }
        let clamped = index.map { max(0, min($0, model.levels[targetLi].components.count)) }
            ?? model.levels[targetLi].components.count
        model.levels[targetLi].components.insert(comp, at: clamped)
        try model.validate()
        doc.reliefModel = model
    }

    // MARK: Z Placement & Resolution

    public static func updateZPlacement(_ zPlacement: ReliefZPlacement, in doc: inout Document) throws {
        var model = ensureReliefModel(in: &doc)
        model.zPlacement = zPlacement
        try model.validate()
        doc.reliefModel = model
    }

    public static func updateResolution(_ resolution: ReliefModelingResolution, in doc: inout Document) throws {
        var model = ensureReliefModel(in: &doc)
        model.resolution = resolution
        try model.validate()
        doc.reliefModel = model
    }

    // MARK: Baking

    /// Bakes one component (its evaluated post-modifier heightfield) into a `.baked` component in place,
    /// resetting its modifiers to neutral defaults so the baked heights are not double-applied.
    @discardableResult
    public static func bakeComponent(id: UUID, in doc: inout Document) throws -> ReliefComponent {
        guard var model = doc.reliefModel else {
            throw CAMError.invalidParameter("Document has no relief model.")
        }
        let primaryJob = doc.job(ofSheet: MaterialSheet.primaryID) ?? doc.job
        let spec = try ReliefGridSpec(bounds: primaryJob.materialBounds, resolution: model.resolution)
        for li in model.levels.indices {
            if let ci = model.levels[li].components.firstIndex(where: { $0.id == id }) {
                let comp = model.levels[li].components[ci]
                let (grid, _) = try ReliefCompositor.evaluateComponent(
                    comp, document: doc, spec: spec, cache: nil, strictForCAM: true
                )
                let baked = try ReliefBaker.bake(grid)
                let replacement = ReliefComponent(
                    id: comp.id,
                    name: comp.name,
                    isVisible: comp.isVisible,
                    combineMode: comp.combineMode,
                    source: .baked(baked)
                )
                model.levels[li].components[ci] = replacement
                try model.validate()
                doc.reliefModel = model
                return replacement
            }
        }
        throw CAMError.invalidParameter("Relief component not found.")
    }

    /// Bakes the entire visible composite relief into a single `.baked` component on a fresh level
    /// (replacing visible levels when `replaceVisible` is true, or appending a baked level).
    @discardableResult
    public static func bakeVisible(named name: String = "Baked Relief", replaceVisible: Bool = true,
                                   in doc: inout Document) throws -> ReliefComponent {
        guard var model = doc.reliefModel, model.hasComponents else {
            throw CAMError.noGeometry
        }
        let composite = try ReliefCompositor.evaluate(model: model, document: doc, cache: nil, strictForCAM: true)
        let baked = try ReliefBaker.bake(composite.grid)
        let comp = ReliefComponent(id: UUID(), name: name, isVisible: true, combineMode: .add, source: .baked(baked))
        if replaceVisible {
            let hidden = model.levels.filter { !$0.isVisible }
            model.levels = [ReliefLevel(id: UUID(), name: name, isVisible: true, combineMode: .add, components: [comp])] + hidden
        } else {
            let idx = levelIndex(nil, in: model)
            model.levels[idx].components.append(comp)
        }
        try model.validate()
        doc.reliefModel = model
        return comp
    }

    // MARK: Diagnostics

    /// Returns static vector/layer/sheet diagnostics for every component in `doc.reliefModel`.
    public static func diagnostics(for doc: Document) -> [ReliefDiagnostic] {
        guard let model = doc.reliefModel else { return [] }
        let parked = NestSheets.parkedLayerIDs(in: doc)
        let keepOut = Fixtures.keepOutLayerIDs(in: doc)
        let primaryJob = doc.job(ofSheet: MaterialSheet.primaryID) ?? doc.job
        var out: [ReliefDiagnostic] = []
        for level in model.levels {
            for comp in level.components {
                for sid in comp.source.referencedShapeIDs {
                    guard let shape = doc.shape(id: sid) else {
                        out.append(ReliefDiagnostic(componentID: comp.id, componentName: comp.name,
                                                    message: "References a missing vector (\(sid.uuidString))."))
                        continue
                    }
                    if parked.contains(shape.layerID) {
                        out.append(ReliefDiagnostic(componentID: comp.id, componentName: comp.name,
                                                    message: "References vector \"\(shape.name)\" on a parked nest sheet."))
                    }
                    if keepOut.contains(shape.layerID) {
                        out.append(ReliefDiagnostic(componentID: comp.id, componentName: comp.name,
                                                    message: "References vector \"\(shape.name)\" on a clamp / keep-out layer."))
                    }
                    if let layer = doc.layer(id: shape.layerID) {
                        if let sheetID = layer.sheetID, sheetID != MaterialSheet.primaryID {
                            out.append(ReliefDiagnostic(componentID: comp.id, componentName: comp.name,
                                                        message: "References vector \"\(shape.name)\" on a secondary material sheet."))
                        }
                        if primaryJob.isTwoSided && layer.side == .bottom {
                            out.append(ReliefDiagnostic(componentID: comp.id, componentName: comp.name,
                                                        message: "References vector \"\(shape.name)\" on the bottom side (composite reliefs are top-side only)."))
                        }
                    }
                }
            }
        }
        return out
    }

    private static func levelIndex(_ levelID: UUID?, in model: ReliefModel) -> Int {
        if let levelID, let idx = model.levels.firstIndex(where: { $0.id == levelID }) {
            return idx
        }
        return 0
    }
}
