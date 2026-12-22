import CADCore
import Foundation
import Testing
@testable import CAMCore

@Suite struct ReliefGeneratorsTests {
    private func makeDoc(width: Double = 10, height: Double = 10, thickness: Double = 1.0) -> Document {
        Document(name: "GenTest", units: .inch, job: JobSetup(width: width, height: height, thickness: thickness))
    }

    @Test func exactEDTMatchesBruteForceOnStraightSlantedAndKinkedEdges() throws {
        // 1. Straight edge x = 0 at sample x = 2.5 -> d^2 = 6.25
        let straightLoop = [Vec2(0, -10), Vec2(20, -10), Vec2(20, 30), Vec2(0, 30)]
        let spec1 = try ReliefGridSpec(bounds: Rect2(x: 0, y: 0, width: 10, height: 10),
                                       cellSize: 1.0, columns: 10, rows: 10)
        let mask1 = [UInt8](repeating: 1, count: spec1.cellCount)
        let d1 = ExactPolygonEDT.computeDistances(loops: [straightLoop], spec: spec1, mask: mask1)
        // Cell (2, 5) has center (2.5, 5.5) -> distance to x = 0 is 2.5 -> d^2 = 6.25
        let idx1 = 5 * 10 + 2
        #expect(abs(d1[idx1] * d1[idx1] - 6.25) < 1e-6)

        // 2. Slanted edge y = x/5 from (-30, -6) to (30, 6) with outer walls far away (> 20 units)
        // At sample p = (0, 13): exact closest point is (2.5, 0.5) -> d^2 = 2.5^2 + 12.5^2 = 162.5
        let slantLoop = [Vec2(-30, -6), Vec2(30, 6), Vec2(30, 40), Vec2(-30, 40)]
        // Build spec whose cell (5, 13) has exact center (0.0, 13.0): origin = (-5, 0), cellSize = 1.0
        let spec2 = try ReliefGridSpec(bounds: Rect2(x: -5.5, y: -0.5, width: 20, height: 20),
                                       cellSize: 1.0, columns: 20, rows: 20)
        // Center of cell (5, 13) is (-5.5 + 0.5 + 5, -0.5 + 0.5 + 13) = (0.0, 13.0)
        #expect(abs(spec2.x(at: 5) - 0.0) < 1e-12)
        #expect(abs(spec2.y(at: 13) - 13.0) < 1e-12)
        let mask2 = [UInt8](repeating: 1, count: spec2.cellCount)
        let d2 = ExactPolygonEDT.computeDistances(loops: [slantLoop], spec: spec2, mask: mask2)
        let sampleSlant = d2[13 * 20 + 5]
        #expect(abs(sampleSlant * sampleSlant - 162.5) < 1e-5)

        // 3. Shallow inward kink fixture: (2.49, 0.498) -> (2.5, 0.501) -> (2.51, 0.502)
        // At (0, 13), closest point is kink apex (2.5, 0.501) -> d^2 = 2.5^2 + 12.499^2 = 162.475001
        let kinkLoop = [
            Vec2(-30, -6),
            Vec2(2.49, 0.498),
            Vec2(2.5, 0.501),
            Vec2(2.51, 0.502),
            Vec2(30, 6),
            Vec2(30, 40),
            Vec2(-30, 40),
        ]
        let dKink = ExactPolygonEDT.computeDistances(loops: [kinkLoop], spec: spec2, mask: mask2)
        let sampleKink = dKink[13 * 20 + 5]
        let expectedKinkSq = 2.5 * 2.5 + 12.499 * 12.499
        #expect(abs(sampleKink * sampleKink - expectedKinkSq) < 1e-5)
    }

    @Test func shapeReliefCurvedAngularFlatDonutLimitsAndZeroCoverage() throws {
        var doc = makeDoc(width: 10, height: 10)
        let circle = Shape(name: "Circle", layerID: doc.defaultLayerID,
                           paths: [ShapeFactory.circle(center: Vec2(5, 5), radius: 2.0)])
        doc.add(circle)
        let spec = try ReliefGridSpec(bounds: doc.job.materialBounds, cellSize: 0.05, columns: 200, rows: 200)

        // Curved dome at 30, 60, 85 degrees: theoretical peak H = R_disc * (1 - cos(a)) / sin(a) = R_disc * tan(a/2)
        for deg in [30.0, 60.0, 85.0] {
            let src = ShapeRelief(shapeIDs: [circle.id], profile: .curved(angleDegrees: deg))
            let (grid, diags) = try ShapeReliefGenerator.generate(
                source: src, componentID: UUID(), componentName: "Dome",
                document: doc, spec: spec, strictForCAM: true
            )
            #expect(diags.isEmpty)
            let mm = try #require(grid.minMaxMaskedHeight())
            let expectedPeak = 2.0 * tan((deg * .pi / 180.0) * 0.5)
            #expect(abs(mm.max - expectedPeak) < 0.08)
        }

        // Angular 45-degree pyramid: peak ~ 2.0
        let (angGrid, _) = try ShapeReliefGenerator.generate(
            source: ShapeRelief(shapeIDs: [circle.id], profile: .angular(angleDegrees: 45)),
            componentID: UUID(), componentName: "Cone", document: doc, spec: spec, strictForCAM: true
        )
        #expect(abs((angGrid.minMaxMaskedHeight()?.max ?? 0) - 2.0) < 0.06)

        // Height limits: .limit(0.5) and .scaleExact(0.75)
        let (limGrid, _) = try ShapeReliefGenerator.generate(
            source: ShapeRelief(shapeIDs: [circle.id], profile: .angular(angleDegrees: 45), heightLimit: .limit(0.5)),
            componentID: UUID(), componentName: "Lim", document: doc, spec: spec, strictForCAM: true
        )
        #expect(abs((limGrid.minMaxMaskedHeight()?.max ?? 0) - 0.5) < 1e-4)

        let (scGrid, _) = try ShapeReliefGenerator.generate(
            source: ShapeRelief(shapeIDs: [circle.id], profile: .angular(angleDegrees: 45), heightLimit: .scaleExact(0.75)),
            componentID: UUID(), componentName: "Sc", document: doc, spec: spec, strictForCAM: true
        )
        #expect(abs((scGrid.minMaxMaskedHeight()?.max ?? 0) - 0.75) < 1e-4)

        // Flat profile: natural height is 0 across masked interior
        let (flatGrid, _) = try ShapeReliefGenerator.generate(
            source: ShapeRelief(shapeIDs: [circle.id], profile: .flat),
            componentID: UUID(), componentName: "Flat", document: doc, spec: spec, strictForCAM: true
        )
        let flatMM = try #require(flatGrid.minMaxMaskedHeight())
        #expect(flatMM.min == 0 && flatMM.max == 0)

        // Donut / hole even-odd fill: center cell must be unmasked!
        let hole = Shape(name: "Hole", layerID: doc.defaultLayerID,
                         paths: [ShapeFactory.circle(center: Vec2(5, 5), radius: 0.8)])
        doc.add(hole)
        let (donutGrid, _) = try ShapeReliefGenerator.generate(
            source: ShapeRelief(shapeIDs: [circle.id, hole.id], profile: .angular(angleDegrees: 45)),
            componentID: UUID(), componentName: "Donut", document: doc, spec: spec, strictForCAM: true
        )
        #expect(!donutGrid.isMasked(at: 100, 100)) // center (5, 5) is inside the hole
        #expect(donutGrid.isMasked(at: 128, 100))  // ring at x ~ 6.4 is masked

        // Sub-resolution zero-coverage polygon throws in strictForCAM
        let tiny = Shape(name: "Tiny", layerID: doc.defaultLayerID,
                         paths: [ShapeFactory.rectangle(Rect2(x: 5.001, y: 5.001, width: 0.002, height: 0.002))])
        doc.add(tiny)
        #expect(throws: CAMError.self) {
            _ = try ShapeReliefGenerator.generate(
                source: ShapeRelief(shapeIDs: [tiny.id], profile: .flat),
                componentID: UUID(), componentName: "Tiny", document: doc, spec: spec, strictForCAM: true
            )
        }
    }

    @Test func twoRailSweepCylinderTaperReverseAndPostCapSpacingGuard() throws {
        var doc = makeDoc(width: 10, height: 10)
        // Two straight parallel rails along X from x=1..9 at y=3 and y=7 (width 4)
        let railA = Shape(name: "A", layerID: doc.defaultLayerID,
                          paths: [Path(start: Vec2(1, 3), segments: [.line(to: Vec2(9, 3))])])
        let railB = Shape(name: "B", layerID: doc.defaultLayerID,
                          paths: [Path(start: Vec2(1, 7), segments: [.line(to: Vec2(9, 7))])])
        // Semicircular arch cross-section of width 4, height 2 (half-cylinder!)
        var archSegs: [PathSegment] = []
        let nSeg = 32
        for k in 1...nSeg {
            let theta = .pi * (1.0 - Double(k) / Double(nSeg))
            archSegs.append(.line(to: Vec2(2.0 + 2.0 * cos(theta), 2.0 * sin(theta))))
        }
        let arch = Shape(name: "Arch", layerID: doc.defaultLayerID,
                         paths: [Path(start: Vec2(0, 0), segments: archSegs)])
        doc.add(railA); doc.add(railB); doc.add(arch)

        let spec = try ReliefGridSpec(bounds: doc.job.materialBounds, cellSize: 0.05, columns: 200, rows: 200)
        let (cyl, diags) = try TwoRailSweepGenerator.generate(
            source: TwoRailSweepRelief(railAID: railA.id, railBID: railB.id,
                                       crossSections: [.init(shapeID: arch.id)],
                                       scaleHeightWithWidth: true),
            componentID: UUID(), componentName: "Cyl", document: doc, spec: spec, strictForCAM: true
        )
        #expect(diags.isEmpty)
        // At center (5, 5) -> cell (100, 100), height should be ~2.0; at (5, 4) -> y offset 1 from center -> sqrt(4 - 1) = 1.732
        #expect(abs(Double(cyl.height(at: 100, 100)) - 2.0) < 0.05)
        #expect(abs(Double(cyl.height(at: 100, 80)) - sqrt(3.0)) < 0.08)

        // Tapered rail B: width goes from 4 at x=1 to 2 at x=9 -> height scales to ~1.0 near x=8.5
        let railBTaper = Shape(name: "BTaper", layerID: doc.defaultLayerID,
                               paths: [Path(start: Vec2(1, 7), segments: [.line(to: Vec2(9, 5))])])
        doc.add(railBTaper)
        let (tapered, _) = try TwoRailSweepGenerator.generate(
            source: TwoRailSweepRelief(railAID: railA.id, railBID: railBTaper.id,
                                       crossSections: [.init(shapeID: arch.id)],
                                       scaleHeightWithWidth: true),
            componentID: UUID(), componentName: "Taper", document: doc, spec: spec, strictForCAM: true
        )
        // Near x=2 (u=0.125), width ~ 3.75 -> peak ~ 1.875; near x=8 (u=0.875), width ~ 2.25 -> peak ~ 1.125
        let hLeft = Double(tapered.height(at: 40, 97))
        let hRight = Double(tapered.height(at: 160, 82))
        #expect(hLeft > hRight + 0.4)

        // ReverseRailB untwists opposite-wound closed loops (concentric circles)
        let outerLoop = Shape(name: "Outer", layerID: doc.defaultLayerID,
                              paths: [ShapeFactory.circle(center: Vec2(5, 5), radius: 3.0)])
        let innerLoopCW = Shape(name: "Inner", layerID: doc.defaultLayerID,
                                paths: [ShapeFactory.circle(center: Vec2(5, 5), radius: 1.5).reversed()])
        doc.add(outerLoop); doc.add(innerLoopCW)
        let (untwisted, _) = try TwoRailSweepGenerator.generate(
            source: TwoRailSweepRelief(railAID: outerLoop.id, railBID: innerLoopCW.id,
                                       crossSections: [.init(shapeID: arch.id)],
                                       scaleHeightWithWidth: false, reverseRailB: true, alignClosedRails: true),
            componentID: UUID(), componentName: "Ring", document: doc, spec: spec, strictForCAM: true
        )
        // At mid-radius r = 2.25 (x = 7.25, y = 5 -> cell (145, 100)), height should be near 2.0 (untwisted)
        #expect(Double(untwisted.height(at: 145, 100)) > 1.8)

        // Folded-rail post-cap spacing rejection: 40,960-cell long rail exceeds maxNU=16,384 -> stepU > 2*cellSize -> throws!
        var zigSegs: [PathSegment] = []
        // 512 zig-zags of length 4.0 each = 2,048" total length = 40,960 cells at cellSize 0.05!
        for k in 0..<512 {
            let x = (k % 2 == 0) ? 5.0 : 1.0
            let y = 1.0 + Double(k) * 0.005
            zigSegs.append(.line(to: Vec2(x, y)))
        }
        let foldedA = Shape(name: "FoldA", layerID: doc.defaultLayerID,
                            paths: [Path(start: Vec2(1, 1), segments: zigSegs)])
        let foldedB = Shape(name: "FoldB", layerID: doc.defaultLayerID,
                            paths: [Path(start: Vec2(1, 1.15), segments: zigSegs.map { seg in
                                if case .line(let p) = seg { return .line(to: Vec2(p.x, p.y + 0.15)) }
                                return seg
                            })])
        doc.add(foldedA); doc.add(foldedB)
        #expect(throws: CAMError.self) {
            _ = try TwoRailSweepGenerator.generate(
                source: TwoRailSweepRelief(railAID: foldedA.id, railBID: foldedB.id,
                                           crossSections: [.init(shapeID: arch.id)]),
                componentID: UUID(), componentName: "Folded", document: doc, spec: spec, strictForCAM: true
            )
        }
    }

    @Test func extrudeMiteredRectangularFrame() throws {
        var doc = makeDoc(width: 10, height: 10)
        let frame = Shape(name: "Frame", layerID: doc.defaultLayerID,
                          paths: [ShapeFactory.rectangle(Rect2(x: 2, y: 2, width: 6, height: 6))])
        // Triangular ridge cross-section: width 1.0, peak 0.5 at v=0.5
        let ridge = Shape(name: "Ridge", layerID: doc.defaultLayerID,
                          paths: [Path(start: Vec2(0, 0), segments: [.line(to: Vec2(0.5, 0.5)), .line(to: Vec2(1.0, 0))])])
        doc.add(frame); doc.add(ridge)
        let spec = try ReliefGridSpec(bounds: doc.job.materialBounds, cellSize: 0.05, columns: 200, rows: 200)
        let (grid, diags) = try ExtrudeReliefGenerator.generate(
            source: ExtrudeRelief(driveRailID: frame.id, crossSectionID: ridge.id, stretchToWidth: 1.0, miterCorners: true),
            componentID: UUID(), componentName: "Frame", document: doc, spec: spec, strictForCAM: true
        )
        #expect(diags.isEmpty)
        // Ridge centerline along bottom edge (5, 2) -> cell (100, 40) ~ 0.5; corner (2, 2) -> cell (40, 40) ~ 0.5; interior (5, 5) unmasked
        #expect(abs(Double(grid.height(at: 100, 40)) - 0.5) < 0.06)
        #expect(abs(Double(grid.height(at: 40, 40)) - 0.5) < 0.08)
        #expect(!grid.isMasked(at: 100, 100))
    }

    @Test func depthMap16BitGradientInvertAndAlphaMask() throws {
        let pw = 32, ph = 8
        var rgba = [UInt8](repeating: 0, count: pw * ph * 4)
        for y in 0..<ph {
            for x in 0..<pw {
                let o = (y * pw + x) * 4
                let q = UInt16((Double(x) / Double(pw - 1) * 65_535.0).rounded())
                rgba[o] = UInt8(q >> 8)
                rgba[o + 1] = UInt8(q & 0xFF)
                rgba[o + 2] = 0
                // Top half transparent, bottom half opaque
                rgba[o + 3] = y < 4 ? 0 : 255
            }
        }
        let png = try #require(RasterCodec.encodeRGBA8PNG(width: pw, height: ph, rgba: rgba))
        let spec = try ReliefGridSpec(bounds: Rect2(x: 0, y: 0, width: 4, height: 4),
                                      cellSize: 0.1, columns: 40, rows: 40)
        let dm = DepthMapRelief(png: RasterBlob(data: png), pixelWidth: pw, pixelHeight: ph,
                                rect: Rect2(x: 0, y: 0, width: 4, height: 4), invert: false, zHeight: 1.0)
        let (grid, diags) = try DepthMapReliefGenerator.generate(
            source: dm, componentID: UUID(), componentName: "DM", spec: spec, strictForCAM: true
        )
        #expect(diags.isEmpty)
        // PNG top half (y < 4) maps to world upper half (cy > 2) -> unmasked!
        #expect(!grid.isMasked(at: 20, 35))
        // World lower half (cy < 2) -> masked, linear gradient left (0) to right (1)
        #expect(grid.isMasked(at: 2, 10) && grid.isMasked(at: 37, 10))
        #expect(Double(grid.height(at: 37, 10)) > Double(grid.height(at: 2, 10)) + 0.8)

        // Invert flips gradient
        var dmInv = dm; dmInv.invert = true
        let (invGrid, _) = try DepthMapReliefGenerator.generate(
            source: dmInv, componentID: UUID(), componentName: "DMInv", spec: spec, strictForCAM: true
        )
        #expect(Double(invGrid.height(at: 2, 10)) > Double(invGrid.height(at: 37, 10)) + 0.8)
    }

    @Test func meshReliefMapsFullVertexZBoundsAndPlanarMeshes() throws {
        let spec = try ReliefGridSpec(bounds: Rect2(x: 0, y: 0, width: 4, height: 4),
                                      cellSize: 0.1, columns: 40, rows: 40)
        // Solid-backed prism with z in [10, 20], mapped to baseHeightZ = 0.5 -> top should reach 0.5
        let ramp = Mesh3D(
            vertices: [Vec3(0, 0, 10), Vec3(2, 0, 20), Vec3(2, 2, 20), Vec3(0, 2, 10)],
            indices: [0, 1, 2, 0, 2, 3]
        )
        let (rampGrid, _) = try MeshReliefGenerator.generate(
            source: MeshRelief(mesh: ramp, baseRect: Rect2(x: 1, y: 1, width: 2, height: 2), baseHeightZ: 0.5),
            componentID: UUID(), componentName: "Ramp", spec: spec, strictForCAM: true
        )
        let mm = try #require(rampGrid.minMaxMaskedHeight())
        #expect(mm.min >= 0 && mm.min < 0.05)
        #expect(abs(mm.max - 0.5) < 0.05)

        // Planar mesh (zSpan == 0) maps all vertices to baseHeightZ = 0.3
        let flat = Mesh3D(
            vertices: [Vec3(0, 0, 5), Vec3(2, 0, 5), Vec3(2, 2, 5), Vec3(0, 2, 5)],
            indices: [0, 1, 2, 0, 2, 3]
        )
        let (flatGrid, _) = try MeshReliefGenerator.generate(
            source: MeshRelief(mesh: flat, baseRect: Rect2(x: 1, y: 1, width: 2, height: 2), baseHeightZ: 0.3),
            componentID: UUID(), componentName: "FlatMesh", spec: spec, strictForCAM: true
        )
        let flatMM = try #require(flatGrid.minMaxMaskedHeight())
        #expect(abs(flatMM.min - 0.3) < 1e-5 && abs(flatMM.max - 0.3) < 1e-5)
    }

    @Test func extremeVectorCoordinatesFailClosedWithoutTrapping() throws {
        var doc = makeDoc(width: 10, height: 10)
        let huge = Shape(name: "Huge", layerID: doc.defaultLayerID,
                         paths: [ShapeFactory.rectangle(Rect2(x: 1e20, y: 1e20, width: 10, height: 10))])
        doc.add(huge)
        let spec = try ReliefGridSpec(bounds: doc.job.materialBounds, cellSize: 0.05, columns: 200, rows: 200)
        #expect(throws: CAMError.self) {
            _ = try ShapeReliefGenerator.generate(
                source: ShapeRelief(shapeIDs: [huge.id], profile: .flat),
                componentID: UUID(), componentName: "Huge", document: doc, spec: spec, strictForCAM: true
            )
        }
    }

    @Test func bottomSideVectorOnTwoSidedPrimarySheetRejectedInCAM() throws {
        var job = JobSetup(width: 10, height: 10, thickness: 1.0)
        job.twoSided = TwoSidedSetup(flip: .leftRight, bottomZZero: .spoilboard)
        var doc = Document(name: "TwoSide", units: .inch, job: job)
        var botLayer = Layer(name: "Bottom"); botLayer.side = .bottom; botLayer.sheetID = MaterialSheet.primaryID
        doc.layers.append(botLayer)
        let botCircle = Shape(name: "Bot", layerID: botLayer.id,
                              paths: [ShapeFactory.circle(center: Vec2(5, 5), radius: 1.5)])
        doc.add(botCircle)
        let spec = try ReliefGridSpec(bounds: doc.job.materialBounds, cellSize: 0.05, columns: 200, rows: 200)

        #expect(throws: CAMError.self) {
            _ = try ShapeReliefGenerator.generate(
                source: ShapeRelief(shapeIDs: [botCircle.id], profile: .curved(angleDegrees: 45)),
                componentID: UUID(), componentName: "BotDome", document: doc, spec: spec, strictForCAM: true
            )
        }
        let (_, diags) = try ShapeReliefGenerator.generate(
            source: ShapeRelief(shapeIDs: [botCircle.id], profile: .curved(angleDegrees: 45)),
            componentID: UUID(), componentName: "BotDome", document: doc, spec: spec, strictForCAM: false
        )
        #expect(!diags.isEmpty)
    }

    @Test func extrudeEnforcesTotalQuadBudgetIncludingMitersAndRoundFans() throws {
        var doc = makeDoc(width: 10, height: 10)
        // 4,000-segment zig-zag drive rail with wide cross-section (~6" wide at 0.005" cellSize -> ~2,400 samples across)
        // would produce ~24M quads (>16M cap) if quad budget only checked base nu * nv before corner station emission!
        var segs: [PathSegment] = []
        for k in 1...4_000 {
            let x = 1.0 + Double(k) * 0.002
            let y = (k % 2 == 0) ? 5.0 : 5.004
            segs.append(.line(to: Vec2(x, y)))
        }
        let zig = Shape(name: "Zig", layerID: doc.defaultLayerID, paths: [Path(start: Vec2(1, 5), segments: segs)])
        let wide = Shape(name: "Wide", layerID: doc.defaultLayerID,
                         paths: [Path(start: Vec2(0, 0), segments: [.line(to: Vec2(3.0, 0.5)), .line(to: Vec2(6.0, 0))])])
        doc.add(zig); doc.add(wide)
        let spec = try ReliefGridSpec(bounds: doc.job.materialBounds, cellSize: 0.005, columns: 2000, rows: 2000)
        #expect(throws: CAMError.self) {
            _ = try ExtrudeReliefGenerator.generate(
                source: ExtrudeRelief(driveRailID: zig.id, crossSectionID: wide.id, stretchToWidth: 6.0, miterCorners: false),
                componentID: UUID(), componentName: "TooManyQuads", document: doc, spec: spec, strictForCAM: true
            )
        }
    }

    @Test func twoRailSweepMeasuresExactCrossWidthAtNarrowSpikeBetweenCoarseSamples() throws {
        var doc = makeDoc(width: 8, height: 2)
        // Narrow local spike in rail separation at x = 1.03 (between coarse 1/64 samples of a 6.36" rail):
        // At x = 1.03, railA dips to y = 0.96 and railB rises to y = 1.05 -> gap = 0.09" vs baseline 0.01".
        let railA = Shape(name: "SpikeA", layerID: doc.defaultLayerID,
                          paths: [Path(start: Vec2(1.0, 1.0), segments: [
                            .line(to: Vec2(1.03, 0.96)),
                            .line(to: Vec2(1.06, 1.0)),
                            .line(to: Vec2(7.36, 1.0)),
                          ])])
        let railB = Shape(name: "SpikeB", layerID: doc.defaultLayerID,
                          paths: [Path(start: Vec2(1.0, 1.01), segments: [
                            .line(to: Vec2(1.03, 1.05)),
                            .line(to: Vec2(1.06, 1.01)),
                            .line(to: Vec2(7.36, 1.01)),
                          ])])
        let ridge = Shape(name: "Ridge", layerID: doc.defaultLayerID,
                          paths: [Path(start: Vec2(0, 0), segments: [.line(to: Vec2(0.5, 0.25)), .line(to: Vec2(1.0, 0))])])
        doc.add(railA); doc.add(railB); doc.add(ridge)

        let spec = try ReliefGridSpec(bounds: doc.job.materialBounds, cellSize: 0.005, columns: 1600, rows: 400)
        let (grid, diags) = try TwoRailSweepGenerator.generate(
            source: TwoRailSweepRelief(railAID: railA.id, railBID: railB.id,
                                       crossSections: [.init(shapeID: ridge.id)],
                                       scaleHeightWithWidth: false),
            componentID: UUID(), componentName: "Spike", document: doc, spec: spec, strictForCAM: true
        )
        #expect(diags.isEmpty)
        // Center of the spike at (1.03, 1.005) -> cell (206, 201) must be rasterized near peak height 0.25 without holes!
        let iSpike = Int(((1.03 - spec.origin.x) / spec.cellSize).rounded())
        let jSpike = Int(((1.005 - spec.origin.y) / spec.cellSize).rounded())
        #expect(grid.isMasked(at: iSpike, jSpike))
        #expect(Double(grid.height(at: iSpike, jSpike)) > 0.2)
    }

    @Test func extrudeRoundCornerFanSubdividesOuterArcWithoutHoles() throws {
        var doc = makeDoc(width: 10, height: 10)
        // L-rail (1,5)->(5,5)->(5,9), width 4 (radius 2 outer fan), triangular ridge, miterCorners: false at cell 0.01.
        let rail = Shape(name: "LRail", layerID: doc.defaultLayerID,
                         paths: [Path(start: Vec2(1, 5), segments: [.line(to: Vec2(5, 5)), .line(to: Vec2(5, 9))])])
        let ridge = Shape(name: "Ridge", layerID: doc.defaultLayerID,
                          paths: [Path(start: Vec2(0, 0), segments: [.line(to: Vec2(2.0, 0.5)), .line(to: Vec2(4.0, 0))])])
        doc.add(rail); doc.add(ridge)
        let spec = try ReliefGridSpec(bounds: doc.job.materialBounds, cellSize: 0.01, columns: 1000, rows: 1000)
        let (grid, diags) = try ExtrudeReliefGenerator.generate(
            source: ExtrudeRelief(driveRailID: rail.id, crossSectionID: ridge.id, stretchToWidth: 4.0, miterCorners: false),
            componentID: UUID(), componentName: "RoundFan", document: doc, spec: spec, strictForCAM: true
        )
        #expect(diags.isEmpty)
        // Cell (697, 473) has center (6.975, 4.735), radius ~1.9927 from corner (5, 5) — strictly inside the radius-2 fan!
        #expect(grid.isMasked(at: 697, 473))

        // Closed rectangular rail with miterCorners: false must cover all 4 symmetric corners including the start/end seam!
        let closedRect = Shape(name: "ClosedRect", layerID: doc.defaultLayerID,
                               paths: [ShapeFactory.rectangle(Rect2(x: 2, y: 2, width: 6, height: 6))])
        let ridge1 = Shape(name: "Ridge1", layerID: doc.defaultLayerID,
                           paths: [Path(start: Vec2(0, 0), segments: [.line(to: Vec2(0.5, 0.25)), .line(to: Vec2(1.0, 0))])])
        doc.add(closedRect); doc.add(ridge1)
        let specCoarse = try ReliefGridSpec(bounds: doc.job.materialBounds, cellSize: 0.05, columns: 200, rows: 200)
        let (closedGrid, closedDiags) = try ExtrudeReliefGenerator.generate(
            source: ExtrudeRelief(driveRailID: closedRect.id, crossSectionID: ridge1.id, stretchToWidth: 1.0, miterCorners: false),
            componentID: UUID(), componentName: "ClosedRound", document: doc, spec: specCoarse, strictForCAM: true
        )
        #expect(closedDiags.isEmpty)
        for (i, j) in [(35, 35), (164, 35), (164, 164), (35, 164)] {
            #expect(closedGrid.isMasked(at: i, j))
        }

        // High-segment zig-zag with wide round-corner fans must reject early before allocating millions of fan stations!
        var bigSegs: [PathSegment] = []
        bigSegs.reserveCapacity(20_000)
        for k in 1...20_000 {
            bigSegs.append(.line(to: Vec2(1.0 + 0.0004 * Double(k), (k % 2 == 1) ? 5.004 : 5.0)))
        }
        let hugeZig = Shape(name: "HugeZig", layerID: doc.defaultLayerID, paths: [Path(start: Vec2(1, 5), segments: bigSegs)])
        let wide8 = Shape(name: "Wide8", layerID: doc.defaultLayerID,
                          paths: [Path(start: Vec2(0, 0), segments: [.line(to: Vec2(4.0, 0.5)), .line(to: Vec2(8.0, 0))])])
        doc.add(hugeZig); doc.add(wide8)
        let fineSpec = try ReliefGridSpec(bounds: doc.job.materialBounds, cellSize: 0.005, columns: 2000, rows: 2000)
        #expect(throws: CAMError.self) {
            _ = try ExtrudeReliefGenerator.generate(
                source: ExtrudeRelief(driveRailID: hugeZig.id, crossSectionID: wide8.id, stretchToWidth: 8.0, miterCorners: false),
                componentID: UUID(), componentName: "HugeFan", document: doc, spec: fineSpec, strictForCAM: true
            )
        }
    }

    @Test func extrudeStationPlannerCapsNVByActualGeneratedStepsWithinMaxQuads() throws {
        // 4,000-segment collinear mitered rail (length 160", width 112.5", cell 0.05):
        // fits maxAllowedSteps (8,000 <= 14,222) but actualSteps (8,000) exceeds nuTarget (4,267),
        // requiring nv to be reduced from 3,000 down to 2,000 so actualSteps * nv <= 16M quads!
        var segs: [PathSegment] = []
        segs.reserveCapacity(4_000)
        for k in 1...4_000 {
            segs.append(.line(to: Vec2(0.04 * Double(k), 1.0)))
        }
        let path = Path(start: Vec2(0, 1), segments: segs)
        let sampled = try #require(ReliefGeneratorSupport.SampledRail(path: path, tolerance: 0.01))
        var diags: [ReliefDiagnostic] = []
        let plan = try #require(ExtrudeReliefGenerator.planStations(
            sampled: sampled, width: 112.5, cellSize: 0.05, miterCorners: true,
            componentID: UUID(), componentName: "BudgetCap", strictForCAM: true, diagnostics: &diags
        ))
        let actualSteps = plan.stations.count - 1
        #expect(diags.isEmpty)
        #expect(actualSteps == 8_000)
        #expect(plan.nv == 2_000)
        #expect(actualSteps * plan.nv <= ExtrudeReliefGenerator.maxQuads)
    }
}
