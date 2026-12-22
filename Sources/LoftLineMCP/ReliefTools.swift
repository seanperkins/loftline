import CADCore
import CAMCore
import Foundation
import LoftLineKit

/// 3D Relief Modeling MCP tools: relief_summary, create_relief_shape, create_two_rail_sweep,
/// create_relief_extrude, manage_relief_level, update_relief_component, bake_relief.
enum ReliefTools {
    static func all(service: CoreService) -> [AssistantTool] {
        let session = service.session

        let reliefSummary = AssistantTool(
            name: "relief_summary",
            description: "Describes the project's 3D relief component tree: levels, components, modeling resolution, Z placement, active bounds, thickness, cell size, and any vector diagnostics.",
            inputSchema: Schema.object([:])) { _ in
                let data = summaryPayload(for: session.project.document)
                let hasComp = session.project.document.reliefModel?.hasComponents ?? false
                let text = hasComp ? "3D relief model summary." : "This project has no 3D relief components yet."
                return Reply.output(text, data)
            }

        let createShape = AssistantTool(
            name: "create_relief_shape",
            description: "Creates a parametric 3D relief shape component (curved dome, angular pyramid, or flat slab) from one or more closed 2D vectors.",
            inputSchema: Schema.object([
                "name": Schema.string("Component name."),
                "shape_ids": Schema.array("Closed 2D vector IDs.", of: Schema.string("Closed vector shape UUID.")),
                "profile": Schema.string("Profile kind.", oneOf: ["curved", "angular", "flat"]),
                "angle_degrees": Schema.number("Profile rise angle in degrees (1.0 to 89.5; default 45 for curved/angular)."),
                "height_limit": Schema.number("Optional height cap (> 0) for limit or scale_exact."),
                "height_limit_mode": Schema.string("How height_limit applies.", oneOf: ["none", "limit", "scale_exact"]),
                "combine_mode": Schema.string("Combine mode.", oneOf: ["add", "subtract", "mergeHigh", "mergeLow"]),
                "base_height": Schema.number("Uniform base height pedestal (default 0)."),
                "shape_height": Schema.number("Optional explicit shape height override (> 0)."),
                "level_id": Schema.string("Optional target relief level UUID (defaults to first level)."),
            ], required: ["shape_ids", "profile"])) { raw in
                let args = Args(raw)
                let ids = try parseUUIDArray(args.raw["shape_ids"], field: "shape_ids")
                let profileKind = try args.requireString("profile")
                let angle = args.double("angle_degrees") ?? 45.0
                let profile: ShapeRelief.Profile
                switch profileKind {
                case "curved": profile = .curved(angleDegrees: angle)
                case "angular": profile = .angular(angleDegrees: angle)
                case "flat": profile = .flat
                default: throw ToolError("\"profile\" must be curved, angular, or flat.")
                }
                let limitMode = args.string("height_limit_mode") ?? (args.double("height_limit") != nil ? "limit" : "none")
                let heightLimit: ShapeRelief.HeightLimit
                switch limitMode {
                case "none": heightLimit = .none
                case "limit":
                    guard let h = args.double("height_limit") else { throw ToolError("\"height_limit\" is required for mode limit.") }
                    heightLimit = .limit(h)
                case "scale_exact":
                    guard let h = args.double("height_limit") else { throw ToolError("\"height_limit\" is required for mode scale_exact.") }
                    heightLimit = .scaleExact(h)
                default: throw ToolError("\"height_limit_mode\" must be none, limit, or scale_exact.")
                }
                let mode = try parseCombineMode(args.string("combine_mode")) ?? .add
                let levelID = try parseOptionalUUID(args.string("level_id"), field: "level_id")
                let comp = ReliefComponent(
                    id: UUID(),
                    name: args.string("name") ?? "Shape Relief",
                    combineMode: mode,
                    source: .shape(ShapeRelief(shapeIDs: ids, profile: profile, heightLimit: heightLimit)),
                    shapeHeight: args.double("shape_height"),
                    baseHeight: args.double("base_height") ?? 0
                )
                try mutateDocument(session, action: "Create Relief Shape") { doc in
                    try ReliefCommands.addComponent(comp, toLevel: levelID, in: &doc)
                }
                return Reply.output("Created relief shape \"\(comp.name)\" (\(comp.id.uuidString)).",
                                    ["id": comp.id.uuidString, "summary": summaryPayload(for: session.project.document)])
            }

        let createSweep = AssistantTool(
            name: "create_two_rail_sweep",
            description: "Creates a parametric two-rail sweep 3D relief component along rail_a and rail_b using one or more 2D cross-section vectors.",
            inputSchema: Schema.object([
                "name": Schema.string("Component name."),
                "rail_a_id": Schema.string("First drive rail vector UUID."),
                "rail_b_id": Schema.string("Second drive rail vector UUID."),
                "cross_section_ids": Schema.array("1 to 32 cross-section vector IDs.", of: Schema.string("Cross-section vector UUID.")),
                "scale_height_with_width": Schema.boolean("Scale cross-section height proportionally with width between rails (default true)."),
                "reverse_rail_b": Schema.boolean("Reverse rail B direction (default false)."),
                "fill_center": Schema.boolean("Fill interior of nested closed rails (default false)."),
                "combine_mode": Schema.string("Combine mode.", oneOf: ["add", "subtract", "mergeHigh", "mergeLow"]),
                "level_id": Schema.string("Optional target relief level UUID."),
            ], required: ["rail_a_id", "rail_b_id", "cross_section_ids"])) { raw in
                let args = Args(raw)
                let railA = try parseRequiredUUID(args.string("rail_a_id"), field: "rail_a_id")
                let railB = try parseRequiredUUID(args.string("rail_b_id"), field: "rail_b_id")
                let csIDs = try parseUUIDArray(args.raw["cross_section_ids"], field: "cross_section_ids")
                guard !csIDs.isEmpty else { throw ToolError("\"cross_section_ids\" must contain at least one UUID.") }
                let mode = try parseCombineMode(args.string("combine_mode")) ?? .add
                let levelID = try parseOptionalUUID(args.string("level_id"), field: "level_id")
                let comp = ReliefComponent(
                    id: UUID(),
                    name: args.string("name") ?? "Two-Rail Sweep",
                    combineMode: mode,
                    source: .twoRailSweep(TwoRailSweepRelief(
                        railAID: railA, railBID: railB,
                        crossSections: csIDs.map { .init(shapeID: $0) },
                        scaleHeightWithWidth: args.raw["scale_height_with_width"] == nil ? true : args.bool("scale_height_with_width"),
                        reverseRailB: args.bool("reverse_rail_b"),
                        fillCenter: args.bool("fill_center")
                    ))
                )
                try mutateDocument(session, action: "Create Two-Rail Sweep") { doc in
                    try ReliefCommands.addComponent(comp, toLevel: levelID, in: &doc)
                }
                return Reply.output("Created two-rail sweep \"\(comp.name)\" (\(comp.id.uuidString)).",
                                    ["id": comp.id.uuidString, "summary": summaryPayload(for: session.project.document)])
            }

        let createExtrude = AssistantTool(
            name: "create_relief_extrude",
            description: "Creates a parametric profile extrusion 3D relief component along a drive rail using a 2D cross-section vector.",
            inputSchema: Schema.object([
                "name": Schema.string("Component name."),
                "drive_rail_id": Schema.string("Drive rail vector UUID."),
                "cross_section_id": Schema.string("Cross-section vector UUID."),
                "stretch_to_width": Schema.number("Optional extrusion width override (> 0)."),
                "miter_corners": Schema.boolean("Miter sharp corners (default true)."),
                "reverse_cross_section": Schema.boolean("Reverse cross-section left-to-right (default false)."),
                "combine_mode": Schema.string("Combine mode.", oneOf: ["add", "subtract", "mergeHigh", "mergeLow"]),
                "level_id": Schema.string("Optional target relief level UUID."),
            ], required: ["drive_rail_id", "cross_section_id"])) { raw in
                let args = Args(raw)
                let railID = try parseRequiredUUID(args.string("drive_rail_id"), field: "drive_rail_id")
                let csID = try parseRequiredUUID(args.string("cross_section_id"), field: "cross_section_id")
                let mode = try parseCombineMode(args.string("combine_mode")) ?? .add
                let levelID = try parseOptionalUUID(args.string("level_id"), field: "level_id")
                let comp = ReliefComponent(
                    id: UUID(),
                    name: args.string("name") ?? "Extrude Relief",
                    combineMode: mode,
                    source: .extrude(ExtrudeRelief(
                        driveRailID: railID, crossSectionID: csID,
                        stretchToWidth: args.double("stretch_to_width"),
                        miterCorners: args.raw["miter_corners"] == nil ? true : args.bool("miter_corners"),
                        reverseCrossSection: args.bool("reverse_cross_section")
                    ))
                )
                try mutateDocument(session, action: "Create Extrude Relief") { doc in
                    try ReliefCommands.addComponent(comp, toLevel: levelID, in: &doc)
                }
                return Reply.output("Created extrude relief \"\(comp.name)\" (\(comp.id.uuidString)).",
                                    ["id": comp.id.uuidString, "summary": summaryPayload(for: session.project.document)])
            }

        let manageLevel = AssistantTool(
            name: "manage_relief_level",
            description: "Adds, updates, removes, or reorders relief levels, or updates global relief resolution and Z placement.",
            inputSchema: Schema.object([
                "action": Schema.string("Level operation.", oneOf: ["add", "update", "remove", "reorder", "set_placement"]),
                "level_id": Schema.string("Level UUID (for update/remove)."),
                "name": Schema.string("Level name (for add/update)."),
                "visible": Schema.boolean("Level visibility (for update)."),
                "combine_mode": Schema.string("Level combine mode.", oneOf: ["add", "subtract", "mergeHigh", "mergeLow"]),
                "ordered_ids": Schema.array("Full ordered level UUID list (for reorder).", of: Schema.string("Level UUID.")),
                "resolution": Schema.string("Modeling resolution (for set_placement).", oneOf: ["standard", "high", "veryHigh"]),
                "gap_above_model": Schema.number("Gap below material top (>= 0, for set_placement)."),
                "target_thickness": Schema.number("Optional total composite relief thickness (> 0, for set_placement)."),
                "zero_plane": Schema.boolean("Include zero plane across primary sheet (for set_placement)."),
            ], required: ["action"])) { raw in
                let args = Args(raw)
                let action = try args.requireString("action")
                switch action {
                case "add":
                    let name = args.string("name") ?? "Level"
                    let mode = try parseCombineMode(args.string("combine_mode")) ?? .add
                    var createdID = UUID()
                    try mutateDocument(session, action: "Add Relief Level") { doc in
                        createdID = try ReliefCommands.addLevel(named: name, combineMode: mode, in: &doc).id
                    }
                    return Reply.output("Added relief level \"\(name)\" (\(createdID.uuidString)).",
                                        ["id": createdID.uuidString, "summary": summaryPayload(for: session.project.document)])
                case "update":
                    let id = try parseRequiredUUID(args.string("level_id"), field: "level_id")
                    let vis: Bool? = args.raw["visible"] == nil ? nil : args.bool("visible")
                    let mode = try parseCombineMode(args.string("combine_mode"))
                    try mutateDocument(session, action: "Update Relief Level") { doc in
                        try ReliefCommands.updateLevel(id: id, name: args.string("name"), isVisible: vis, combineMode: mode, in: &doc)
                    }
                    return Reply.output("Updated relief level \(id.uuidString).", summaryPayload(for: session.project.document))
                case "remove":
                    let id = try parseRequiredUUID(args.string("level_id"), field: "level_id")
                    try mutateDocument(session, action: "Remove Relief Level") { doc in
                        try ReliefCommands.removeLevel(id: id, in: &doc)
                    }
                    return Reply.output("Removed relief level \(id.uuidString).", summaryPayload(for: session.project.document))
                case "reorder":
                    let ids = try parseUUIDArray(args.raw["ordered_ids"], field: "ordered_ids")
                    try mutateDocument(session, action: "Reorder Relief Levels") { doc in
                        try ReliefCommands.reorderLevels(orderedIDs: ids, in: &doc)
                    }
                    return Reply.output("Reordered relief levels.", summaryPayload(for: session.project.document))
                case "set_placement":
                    try mutateDocument(session, action: "Update Relief Placement") { doc in
                        let current = ReliefCommands.ensureReliefModel(in: &doc)
                        if let resStr = args.string("resolution") {
                            guard let res = ReliefModelingResolution(rawValue: resStr) else {
                                throw ToolError("\"resolution\" must be standard, high, or veryHigh.")
                            }
                            try ReliefCommands.updateResolution(res, in: &doc)
                        }
                        var zp = current.zPlacement
                        if let gap = args.double("gap_above_model") { zp.gapAboveModel = gap }
                        if let thick = args.double("target_thickness") { zp.targetThickness = thick }
                        if args.raw["zero_plane"] != nil { zp.zeroPlane = args.bool("zero_plane") }
                        try ReliefCommands.updateZPlacement(zp, in: &doc)
                    }
                    return Reply.output("Updated relief placement/resolution.", summaryPayload(for: session.project.document))
                default:
                    throw ToolError("Unknown action \"\(action)\".")
                }
            }

        let updateComponent = AssistantTool(
            name: "update_relief_component",
            description: "Updates properties/modifiers of an existing 3D relief component, or deletes/duplicates it.",
            inputSchema: Schema.object([
                "component_id": Schema.string("Target relief component UUID."),
                "action": Schema.string("Operation (default update).", oneOf: ["update", "remove", "duplicate"]),
                "name": Schema.string("New component name."),
                "visible": Schema.boolean("Visibility flag."),
                "combine_mode": Schema.string("Combine mode.", oneOf: ["add", "subtract", "mergeHigh", "mergeLow"]),
                "shape_height": Schema.number("Explicit shape height override (> 0)."),
                "base_height": Schema.number("Uniform base height pedestal."),
                "smooth_strength": Schema.number("Gaussian smooth strength (0 to 1)."),
                "tilt_angle_degrees": Schema.number("Optional tilt angle (-45 to 45) along X axis."),
                "fade_percent": Schema.number("Optional linear fade percentage (0 to 100) along X axis."),
            ], required: ["component_id"])) { raw in
                let args = Args(raw)
                let id = try parseRequiredUUID(args.string("component_id"), field: "component_id")
                let action = args.string("action") ?? "update"
                switch action {
                case "remove":
                    try mutateDocument(session, action: "Remove Relief Component") { doc in
                        try ReliefCommands.removeComponent(id: id, in: &doc)
                    }
                    return Reply.output("Removed relief component \(id.uuidString).", summaryPayload(for: session.project.document))
                case "duplicate":
                    var copyID = UUID()
                    try mutateDocument(session, action: "Duplicate Relief Component") { doc in
                        copyID = try ReliefCommands.duplicateComponent(id: id, in: &doc).id
                    }
                    return Reply.output("Duplicated relief component -> \(copyID.uuidString).",
                                        ["id": copyID.uuidString, "summary": summaryPayload(for: session.project.document)])
                case "update":
                    guard var comp = session.project.document.reliefModel?.allComponents.first(where: { $0.id == id }) else {
                        throw ToolError("No relief component has id \(id.uuidString).")
                    }
                    if let name = args.string("name") { comp.name = name }
                    if args.raw["visible"] != nil { comp.isVisible = args.bool("visible") }
                    if let mode = try parseCombineMode(args.string("combine_mode")) { comp.combineMode = mode }
                    if let sh = args.double("shape_height") { comp.shapeHeight = sh }
                    if let bh = args.double("base_height") { comp.baseHeight = bh }
                    if let sm = args.double("smooth_strength") { comp.smoothStrength = sm }
                    if let deg = args.double("tilt_angle_degrees") {
                        comp.tilt = ReliefTilt(localAnchor: Vec2(0, 0.5), localDirectionPoint: Vec2(1, 0.5), angleDegrees: deg)
                    }
                    if let pct = args.double("fade_percent") {
                        comp.fade = ReliefFade(localAnchor: Vec2(0, 0.5), localDirectionPoint: Vec2(1, 0.5), percent: pct)
                    }
                    try mutateDocument(session, action: "Update Relief Component") { doc in
                        try ReliefCommands.updateComponent(comp, in: &doc)
                    }
                    return Reply.output("Updated relief component \"\(comp.name)\".", summaryPayload(for: session.project.document))
                default:
                    throw ToolError("Unknown action \"\(action)\".")
                }
            }

        let bakeRelief = AssistantTool(
            name: "bake_relief",
            description: "Bakes either a single relief component or all visible components into a lossless 16-bit baked heightfield.",
            inputSchema: Schema.object([
                "component_id": Schema.string("Optional single component UUID to bake in place; omit to bake all visible components."),
                "name": Schema.string("Name for the baked composite component (default \"Baked Relief\")."),
                "replace_visible": Schema.boolean("Replace visible levels when baking composite (default true)."),
            ])) { raw in
                let args = Args(raw)
                let compID = try parseOptionalUUID(args.string("component_id"), field: "component_id")
                var bakedID = UUID()
                try mutateDocument(session, action: "Bake 3D Relief") { doc in
                    if let compID {
                        bakedID = try ReliefCommands.bakeComponent(id: compID, in: &doc).id
                    } else {
                        let name = args.string("name") ?? "Baked Relief"
                        let replace = args.raw["replace_visible"] == nil ? true : args.bool("replace_visible")
                        bakedID = try ReliefCommands.bakeVisible(named: name, replaceVisible: replace, in: &doc).id
                    }
                }
                return Reply.output("Baked relief component \(bakedID.uuidString).",
                                    ["id": bakedID.uuidString, "summary": summaryPayload(for: session.project.document)])
            }

        return [reliefSummary, createShape, createSweep, createExtrude, manageLevel, updateComponent, bakeRelief]
    }

    // MARK: Summary & Helpers

    static func summaryPayload(for doc: Document) -> [String: Any] {
        guard let model = doc.reliefModel else {
            return ["hasComponents": false, "levels": []]
        }
        let primaryJob = doc.job(ofSheet: MaterialSheet.primaryID) ?? doc.job
        let spec = try? ReliefGridSpec(bounds: primaryJob.materialBounds, resolution: model.resolution)
        let diags = ReliefCommands.diagnostics(for: doc)
        var out: [String: Any] = [
            "hasComponents": model.hasComponents,
            "resolution": model.resolution.rawValue,
            "zPlacement": [
                "gapAboveModel": model.zPlacement.gapAboveModel,
                "targetThickness": model.zPlacement.targetThickness as Any,
                "zeroPlane": model.zPlacement.zeroPlane,
            ],
            "levels": model.levels.map { level -> [String: Any] in
                [
                    "id": level.id.uuidString,
                    "name": level.name,
                    "visible": level.isVisible,
                    "combineMode": level.combineMode.rawValue,
                    "components": level.components.map { c -> [String: Any] in
                        [
                            "id": c.id.uuidString,
                            "name": c.name,
                            "visible": c.isVisible,
                            "combineMode": c.combineMode.rawValue,
                            "kind": sourceKindName(c.source),
                            "baseHeight": c.baseHeight,
                            "smoothStrength": c.smoothStrength,
                        ]
                    },
                ]
            },
            "diagnostics": diags.map { ["componentID": $0.componentID.uuidString, "component": $0.componentName, "message": $0.message] },
        ]
        if let spec {
            out["cellSize"] = spec.cellSize
            out["grid"] = ["columns": spec.columns, "rows": spec.rows]
        }
        if model.hasComponents,
           let eval = try? ReliefCompositor.evaluate(model: model, document: doc, cache: nil, strictForCAM: false),
           eval.hasMaskedCells {
            let b = eval.activeMaskedBounds
            out["bounds"] = ["x": b.min.x, "y": b.min.y, "width": b.width, "height": b.height]
            out["compositeThickness"] = eval.datum.span
            out["maxDepth"] = eval.datum.maxDepth
        }
        return out
    }

    private static func sourceKindName(_ source: ReliefSource) -> String {
        switch source {
        case .shape: return "shape"
        case .twoRailSweep: return "twoRailSweep"
        case .extrude: return "extrude"
        case .depthMap: return "depthMap"
        case .mesh: return "mesh"
        case .baked: return "baked"
        }
    }

    private static func mutateDocument(_ session: CoreSession, action: String, _ edit: (inout Document) throws -> Void) throws {
        var copy = session.project.document
        do {
            try edit(&copy)
        } catch {
            throw ToolError(ToolpathCalculator.describe(error))
        }
        session.perform(action) { $0.document = copy }
    }

    private static func parseCombineMode(_ raw: String?) throws -> ReliefCombineMode? {
        guard let raw else { return nil }
        guard let mode = ReliefCombineMode(rawValue: raw) else {
            throw ToolError("\"combine_mode\" must be add, subtract, mergeHigh, or mergeLow.")
        }
        return mode
    }

    private static func parseRequiredUUID(_ raw: String?, field: String) throws -> UUID {
        guard let raw, let id = UUID(uuidString: raw) else {
            throw ToolError("\"\(field)\" must be a valid UUID.")
        }
        return id
    }

    private static func parseOptionalUUID(_ raw: String?, field: String) throws -> UUID? {
        guard let raw else { return nil }
        guard let id = UUID(uuidString: raw) else {
            throw ToolError("\"\(field)\" must be a valid UUID.")
        }
        return id
    }

    private static func parseUUIDArray(_ raw: Any?, field: String) throws -> [UUID] {
        guard let arr = raw as? [String] else {
            throw ToolError("\"\(field)\" must be an array of UUID strings.")
        }
        return try arr.map { s in
            guard let id = UUID(uuidString: s) else { throw ToolError("\"\(field)\" contains an invalid UUID: \(s).") }
            return id
        }
    }
}
