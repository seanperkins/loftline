import Foundation
import Testing
@testable import CADCore

@Suite struct ReliefModelTests {
    private func validPNG(width: Int = 2, height: Int = 2) -> Data {
        let rgba = [UInt8](repeating: 255, count: width * height * 4)
        return RasterCodec.encodeRGBA8PNG(width: width, height: height, rgba: rgba)!
    }

    @Test func allSixSourcesRoundTripAndOmitNilReliefModel() throws {
        var plain = Document(name: "Plain", units: .inch)
        #expect(!plain.has3DContent)
        let plainData = try DocumentFile.encode(plain)
        let plainJSON = try #require(String(data: plainData, encoding: .utf8))
        #expect(!plainJSON.contains("reliefModel"))

        let png = validPNG(width: 2, height: 2)
        let blob = RasterBlob(data: png)
        #expect(blob.digestHex.count == 64)
        #expect(blob == RasterBlob(data: png))

        let mesh = Mesh3D(
            vertices: [Vec3(0, 0, 0), Vec3(1, 0, 0), Vec3(0, 1, 0.5)],
            indices: [0, 1, 2]
        )
        let comps: [ReliefComponent] = [
            ReliefComponent(id: UUID(), name: "Dome", combineMode: .add,
                            source: .shape(ShapeRelief(shapeIDs: [UUID()], profile: .curved(angleDegrees: 45), heightLimit: .limit(0.5))),
                            baseHeight: 0.1, tilt: ReliefTilt(localAnchor: Vec2(0, 0), localDirectionPoint: Vec2(1, 0), angleDegrees: 5),
                            fade: ReliefFade(localAnchor: Vec2(0, 0), localDirectionPoint: Vec2(0, 1), percent: 25),
                            smoothStrength: 0.2),
            ReliefComponent(id: UUID(), name: "Sweep", combineMode: .mergeHigh,
                            source: .twoRailSweep(TwoRailSweepRelief(railAID: UUID(), railBID: UUID(),
                                                                     crossSections: [.init(shapeID: UUID(), position: 0.5)],
                                                                     scaleHeightWithWidth: true, sweepBetweenSpans: true,
                                                                     reverseRailB: true, alignClosedRails: false, fillCenter: true))),
            ReliefComponent(id: UUID(), name: "Extrude", combineMode: .subtract,
                            source: .extrude(ExtrudeRelief(driveRailID: UUID(), crossSectionID: UUID(),
                                                           stretchToWidth: 1.5, miterCorners: true, reverseCrossSection: true))),
            ReliefComponent(id: UUID(), name: "DepthMap", combineMode: .mergeLow,
                            source: .depthMap(DepthMapRelief(png: blob, pixelWidth: 2, pixelHeight: 2,
                                                             rect: Rect2(x: 0, y: 0, width: 4, height: 4),
                                                             invert: true, zHeight: 0.35)),
                            transform: ReliefTransform(offset: Vec2(1, 2), scaleX: 1.2, scaleY: 0.8, rotationDegrees: 15, mirrorX: true, mirrorY: false),
                            shapeHeight: 0.4),
            ReliefComponent(id: UUID(), name: "Mesh", combineMode: .mergeHigh,
                            source: .mesh(MeshRelief(mesh: mesh, baseRect: Rect2(x: 1, y: 1, width: 2, height: 2), baseHeightZ: 0.5))),
            ReliefComponent(id: UUID(), name: "Baked", combineMode: .add,
                            source: .baked(BakedRelief(bounds: Rect2(x: 0, y: 0, width: 4, height: 4),
                                                       columns: 2, rows: 2, minHeight: 0, maxHeight: 0.5, png: blob))),
        ]
        let model = ReliefModel(
            levels: [ReliefLevel(id: UUID(), name: "Level 1", isVisible: true, combineMode: .add, components: comps)],
            resolution: .high,
            zPlacement: ReliefZPlacement(gapAboveModel: 0.05, targetThickness: 0.6, zeroPlane: true)
        )
        try model.validate()

        plain.reliefModel = model
        #expect(plain.has3DContent)
        let data = try DocumentFile.encode(plain)
        #expect(try LoftLineFile.formatVersion(of: data) == 4)
        let decoded = try DocumentFile.decode(from: data)
        #expect(decoded == plain)
    }

    @Test func rasterBlobSHA256MatchesKnownVector() {
        // FIPS 180-4 test vector: SHA-256("abc")
        let abc = RasterBlob(data: Data("abc".utf8))
        #expect(abc.digestHex == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        // Empty message: SHA-256("")
        let empty = RasterBlob(data: Data())
        #expect(empty.digestHex == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
    }

    @Test func validationRejectsCraftedAndOutOfRangeValues() throws {
        let validShape = ReliefComponent(id: UUID(), name: "OK",
                                         source: .shape(ShapeRelief(shapeIDs: [UUID()], profile: .curved(angleDegrees: 45))))
        func wrap(_ c: ReliefComponent) -> ReliefModel {
            ReliefModel(levels: [ReliefLevel(id: UUID(), name: "L1", components: [c])])
        }

        // Reserved sentinel ID on level or component
        var badComp = validShape
        badComp.id = ReliefModel.compositeSentinelID
        #expect(throws: LoftLineIOError.self) { try wrap(badComp).validate() }
        let badLevel = ReliefModel(levels: [ReliefLevel(id: ReliefModel.compositeSentinelID, name: "L1", components: [validShape])])
        #expect(throws: LoftLineIOError.self) { try badLevel.validate() }

        // Non-finite and magnitude-out-of-bounds
        var huge = validShape; huge.baseHeight = 1e308
        #expect(throws: LoftLineIOError.self) { try wrap(huge).validate() }
        var nanComp = validShape; nanComp.baseHeight = .nan
        #expect(throws: LoftLineIOError.self) { try wrap(nanComp).validate() }
        var infComp = validShape; infComp.baseHeight = .infinity
        #expect(throws: LoftLineIOError.self) { try wrap(infComp).validate() }

        // Negative targetThickness / gapAboveModel
        var badZ = wrap(validShape); badZ.zPlacement.targetThickness = -0.1
        #expect(throws: LoftLineIOError.self) { try badZ.validate() }
        var badGap = wrap(validShape); badGap.zPlacement.gapAboveModel = -0.01
        #expect(throws: LoftLineIOError.self) { try badGap.validate() }

        // Shape angle outside [1.0, 89.5]
        let zeroAngle = ReliefComponent(id: UUID(), name: "A", source: .shape(ShapeRelief(shapeIDs: [UUID()], profile: .curved(angleDegrees: 0))))
        #expect(throws: LoftLineIOError.self) { try wrap(zeroAngle).validate() }
        let steepAngle = ReliefComponent(id: UUID(), name: "B", source: .shape(ShapeRelief(shapeIDs: [UUID()], profile: .angular(angleDegrees: 90))))
        #expect(throws: LoftLineIOError.self) { try wrap(steepAngle).validate() }

        // Non-identity transform on vector source
        var movedVec = validShape; movedVec.transform.offset = Vec2(1, 0)
        #expect(throws: LoftLineIOError.self) { try wrap(movedVec).validate() }

        // Zero scaleX on non-vector source
        let png = validPNG(width: 2, height: 2)
        var badScale = ReliefComponent(id: UUID(), name: "DM",
                                       source: .depthMap(DepthMapRelief(png: RasterBlob(data: png), pixelWidth: 2, pixelHeight: 2,
                                                                        rect: Rect2(x: 0, y: 0, width: 2, height: 2), zHeight: 0.25)))
        badScale.transform.scaleX = 0
        #expect(throws: LoftLineIOError.self) { try wrap(badScale).validate() }

        // Columns * rows overflow
        let overflowBaked = ReliefComponent(
            id: UUID(), name: "Overflow",
            source: .baked(BakedRelief(bounds: Rect2(x: 0, y: 0, width: 2, height: 2),
                                       columns: 4_611_686_018_427_387_904, rows: 4,
                                       minHeight: 0, maxHeight: 1, png: RasterBlob(data: png)))
        )
        #expect(throws: LoftLineIOError.self) { try wrap(overflowBaked).validate() }

        // Declared vs IHDR dimension mismatch
        let mismatchBaked = ReliefComponent(
            id: UUID(), name: "Mismatch",
            source: .baked(BakedRelief(bounds: Rect2(x: 0, y: 0, width: 2, height: 2),
                                       columns: 10, rows: 10, minHeight: 0, maxHeight: 1, png: RasterBlob(data: png)))
        )
        #expect(throws: LoftLineIOError.self) { try wrap(mismatchBaked).validate() }

        // MeshRelief invalid index
        let badMesh = ReliefComponent(
            id: UUID(), name: "BadMesh",
            source: .mesh(MeshRelief(mesh: Mesh3D(vertices: [Vec3(0, 0, 0)], indices: [0, 1, 2]),
                                     baseRect: Rect2(x: 0, y: 0, width: 2, height: 2), baseHeightZ: 0.5))
        )
        #expect(throws: LoftLineIOError.self) { try wrap(badMesh).validate() }

        // Tilt / Fade / Smooth bounds
        var badTilt = validShape
        badTilt.tilt = ReliefTilt(localAnchor: .zero, localDirectionPoint: Vec2(1, 0), angleDegrees: 50)
        #expect(throws: LoftLineIOError.self) { try wrap(badTilt).validate() }
        var badFade = validShape
        badFade.fade = ReliefFade(localAnchor: .zero, localDirectionPoint: .zero, percent: 50)
        #expect(throws: LoftLineIOError.self) { try wrap(badFade).validate() }
        var badSmooth = validShape; badSmooth.smoothStrength = 1.5
        #expect(throws: LoftLineIOError.self) { try wrap(badSmooth).validate() }

        // Collection caps: >64 levels
        let tooManyLevels = ReliefModel(levels: (0..<65).map { ReliefLevel(id: UUID(), name: "L\($0)") })
        #expect(throws: LoftLineIOError.self) { try tooManyLevels.validate() }
    }

    @Test func decodeValidatesCraftedJSONAutomatically() throws {
        let json = """
        {
          "formatVersion": 4,
          "document": {
            "name": "Bad",
            "units": "inch",
            "job": {"width": 12, "height": 12, "thickness": 0.75, "xyOrigin": "lowerLeft", "zZero": "materialTop", "safeZ": 0.25, "rapidZ": 0.25, "homeZ": 1},
            "layers": [{"id": "11111111-1111-1111-1111-111111111111", "name": "Layer 1", "colorHex": "#000000", "isVisible": true, "isLocked": false}],
            "shapes": [],
            "models": [],
            "gridSpacing": 0.25,
            "reliefModel": {
              "levels": [{"id": "00000000-0000-4000-8000-000000000001", "name": "Bad", "isVisible": true, "combineMode": "add", "components": []}],
              "resolution": "standard",
              "zPlacement": {"gapAboveModel": 0, "zeroPlane": false}
            }
          }
        }
        """
        #expect(throws: LoftLineIOError.self) {
            try DocumentFile.decode(from: Data(json.utf8))
        }
    }

    @Test func v1v2v3MigrateToV4() throws {
        let d = Document(name: "Mig", units: .inch)
        let v4 = try DocumentFile.encode(d)
        #expect(try LoftLineFile.formatVersion(of: v4) == 4)
        for oldVersion in [1, 2, 3] {
            var obj = try #require(JSONSerialization.jsonObject(with: v4) as? [String: Any])
            obj["formatVersion"] = oldVersion
            let data = try JSONSerialization.data(withJSONObject: obj)
            #expect(try DocumentFile.decode(from: data) == d)
        }
    }
}
