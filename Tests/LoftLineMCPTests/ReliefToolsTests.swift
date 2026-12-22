import CADCore
import CAMCore
import Foundation
import Testing
@testable import LoftLineKit
@testable import LoftLineMCP

@Suite struct ReliefToolsTests {
    @Test func allSevenReliefMCPToolsAndDescribeProjectWorkEndToEnd() throws {
        let h = MCPHarness()
        _ = try h.call("new_project", ["units": "inch", "width": 10, "height": 10, "thickness": 0.75, "discard": true])

        // Empty relief summary
        let emptySummary = try h.json("relief_summary")
        #expect(emptySummary["hasComponents"] as? Bool == false)

        // Add vectors for shape, two-rail sweep, and extrude
        let addRes = try h.json("add_shapes", ["shapes": [
            ["type": "circle", "name": "DomeVec", "x": 5, "y": 5, "radius": 2.0],
            ["type": "polyline", "name": "RailA", "points": [["x": 1, "y": 2], ["x": 9, "y": 2]]],
            ["type": "polyline", "name": "RailB", "points": [["x": 1, "y": 3], ["x": 9, "y": 3]]],
            ["type": "polyline", "name": "Arch", "points": [["x": 0, "y": 0], ["x": 0.5, "y": 0.25], ["x": 1, "y": 0]]],
        ]])
        let shapeIDs = try #require(addRes["ids"] as? [String])
        #expect(shapeIDs.count == 4)

        // 1. create_relief_shape
        let shapeRes = try h.json("create_relief_shape", [
            "name": "CenterDome",
            "shape_ids": [shapeIDs[0]],
            "profile": "curved",
            "angle_degrees": 45,
            "base_height": 0.05,
        ])
        let domeID = try #require(shapeRes["id"] as? String)

        // 2. create_two_rail_sweep
        let sweepRes = try h.json("create_two_rail_sweep", [
            "name": "BorderSweep",
            "rail_a_id": shapeIDs[1],
            "rail_b_id": shapeIDs[2],
            "cross_section_ids": [shapeIDs[3]],
            "combine_mode": "mergeHigh",
        ])
        #expect((sweepRes["id"] as? String) != nil)

        // 3. create_relief_extrude
        let extRes = try h.json("create_relief_extrude", [
            "name": "TrimExtrude",
            "drive_rail_id": shapeIDs[1],
            "cross_section_id": shapeIDs[3],
            "stretch_to_width": 0.5,
        ])
        #expect((extRes["id"] as? String) != nil)

        // 4. manage_relief_level (add + set_placement)
        let lvlRes = try h.json("manage_relief_level", [
            "action": "add", "name": "Details", "combine_mode": "subtract",
        ])
        #expect((lvlRes["id"] as? String) != nil)
        _ = try h.call("manage_relief_level", [
            "action": "set_placement", "resolution": "standard", "gap_above_model": 0.02, "zero_plane": true,
        ])

        // 5. update_relief_component
        _ = try h.call("update_relief_component", [
            "component_id": domeID, "name": "UpdatedDome", "base_height": 0.08, "smooth_strength": 0.2,
        ])
        let summary = try h.json("relief_summary")
        #expect(summary["hasComponents"] as? Bool == true)
        #expect((summary["compositeThickness"] as? Double ?? 0) > 0)

        // describe_project includes reliefModel
        let described = try h.json("describe_project")
        let rm = try #require(described["reliefModel"] as? [String: Any])
        #expect(rm["hasComponents"] as? Bool == true)

        // preview renders cleanly with 2D relief underlay
        let previewOut = try h.call("preview", ["width": 128, "height": 128, "show_toolpaths": false])
        #expect(previewOut.image != nil)

        // 6. bake_relief
        let bakedRes = try h.json("bake_relief", ["name": "FinalBaked", "replace_visible": true])
        #expect((bakedRes["id"] as? String) != nil)
        #expect(h.session.project.document.reliefModel?.levels.count == 1)
    }

    @Test func updateToolpathRetargetsCompositeOpToStandaloneModelIDWithoutTargetField() throws {
        let h = MCPHarness()
        _ = try h.call("new_project", ["units": "inch", "width": 8, "height": 8, "thickness": 0.75, "discard": true])
        let addRes = try h.json("add_shapes", ["shapes": [
            ["type": "circle", "name": "C", "x": 4, "y": 4, "radius": 1.5],
        ]])
        let shapeID = try #require((addRes["ids"] as? [String])?.first)
        _ = try h.call("create_relief_shape", ["shape_ids": [shapeID], "profile": "curved", "angle_degrees": 45])

        // Add a standalone PlacedModel as well
        let mesh = Mesh3D(vertices: [Vec3(0, 0, 0), Vec3(2, 0, 0), Vec3(0, 2, 0.3)], indices: [0, 1, 2])
        let placed = PlacedModel(name: "Standalone", mesh: mesh, depth: 0.4, zTop: 0.05)
        h.session.perform("Add Model") { $0.document.models.append(placed) }

        // add_toolpath defaults to compositeRelief
        let tpRes = try h.json("add_toolpath", ["kind": "relief3D"])
        let tpID = try #require(tpRes["id"] as? String)
        guard case .relief3D(let before) = h.session.project.operations.first else {
            Issue.record("expected relief3D op"); return
        }
        #expect(before.params.effectiveTarget == .compositeRelief)

        // Patching ONLY params.modelID to placed.id (without sending params.target) MUST retarget to placed.id!
        _ = try h.call("update_toolpath", [
            "id": tpID,
            "settings": ["params": ["modelID": placed.id.uuidString]],
        ])
        guard case .relief3D(let after) = h.session.project.operations.first else {
            Issue.record("expected relief3D op"); return
        }
        #expect(after.params.modelID == placed.id)
        #expect(after.params.effectiveTarget == .model(placed.id))
    }
}
