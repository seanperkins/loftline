import CADCore
import Foundation
import Testing
@testable import CAMCore

private func repoRoot(filePath: String = #filePath) -> URL {
    URL(fileURLWithPath: filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
}

private func elapsedMS(_ body: () throws -> Void) rethrows -> Double {
    let clock = ContinuousClock()
    let start = clock.now
    try body()
    let d = start.duration(to: clock.now)
    return Double(d.components.seconds) * 1000.0 + Double(d.components.attoseconds) * 1e-15
}

// MARK: - Reference oracles for exact numerical equivalence

/// Reference Sutherland–Hodgman polygon clip against axis-aligned box.
private func referenceClip(_ poly: [Vec3], _ inside: (Vec3) -> Double) -> [Vec3] {
    guard !poly.isEmpty else { return [] }
    var out: [Vec3] = []
    var prev = poly[poly.count - 1]
    var prevIn = inside(prev)
    for cur in poly {
        let curIn = inside(cur)
        if curIn >= 0 {
            if prevIn < 0 { out.append(prev + (cur - prev) * (prevIn / (prevIn - curIn))) }
            out.append(cur)
        } else if prevIn >= 0 {
            out.append(prev + (cur - prev) * (prevIn / (prevIn - curIn)))
        }
        prev = cur; prevIn = curIn
    }
    return out
}

private func referenceMinDepth(of tri: [Vec3], inBox x0: Double, _ x1: Double, _ y0: Double, _ y1: Double) -> Double? {
    var p = tri
    p = referenceClip(p) { $0.x - x0 }
    p = referenceClip(p) { x1 - $0.x }
    p = referenceClip(p) { $0.y - y0 }
    p = referenceClip(p) { y1 - $0.y }
    return p.map(\.z).min()
}

private func referenceDropDepth(map: ReliefHeightmap, cutter: CutterProfile, at p: Vec2) -> Double {
    let r = cutter.radius
    let cs = map.cellSize
    let half = cs / 2
    let i0 = max(0, Int(ceil((p.x - r - half - map.origin.x) / cs)))
    let i1 = min(map.columns - 1, Int(floor((p.x + r + half - map.origin.x) / cs)))
    let j0 = max(0, Int(ceil((p.y - r - half - map.origin.y) / cs)))
    let j1 = min(map.rows - 1, Int(floor((p.y + r + half - map.origin.y) / cs)))
    guard i0 <= i1, j0 <= j1 else { return map.baseDepth }
    var best = Double.infinity
    let r2 = r * r
    for j in j0...j1 {
        let dy = max(0, abs(map.origin.y + Double(j) * cs - p.y) - half)
        if dy * dy > r2 { continue }
        for i in i0...i1 {
            let dx = max(0, abs(map.origin.x + Double(i) * cs - p.x) - half)
            let q = dx * dx + dy * dy
            if q > r2 { continue }
            let cand = map[i, j] + cutter.height(at: q.squareRoot())
            if cand < best { best = cand }
        }
    }
    return best.isFinite ? best : map.baseDepth
}

// MARK: - Equivalence tests

@Test func reliefRasterizeMatchesSutherlandHodgmanOracle() throws {
    // Mix of sloped, inverted-winding, vertical, sliver, and overlapping triangles.
    var rng = SplitMix64(seed: 42)
    var verts: [Vec3] = []
    var indices: [UInt32] = []
    for _ in 0..<80 {
        let base = UInt32(verts.count)
        let x0 = rng.next() * 2.0, y0 = rng.next() * 2.0
        let a = Vec3(x0, y0, 0.1 + rng.next() * 0.8)
        let b = Vec3(x0 + (rng.next() - 0.5) * 0.7, y0 + (rng.next() - 0.5) * 0.7, 0.1 + rng.next() * 0.8)
        let c = Vec3(x0 + (rng.next() - 0.5) * 0.7, y0 + (rng.next() - 0.5) * 0.7, 0.1 + rng.next() * 0.8)
        verts.append(contentsOf: [a, b, c])
        indices.append(contentsOf: [base, base + 1, base + 2])
    }
    // Add an explicit vertical wall triangle (zero XY area).
    let vb = UInt32(verts.count)
    verts.append(contentsOf: [Vec3(0.5, 0.5, 0.0), Vec3(1.5, 1.2, 0.0), Vec3(1.0, 0.85, 0.9)])
    indices.append(contentsOf: [vb, vb + 1, vb + 2])

    let mesh = Mesh3D(vertices: verts, indices: indices)
    let placed = PlacedModel(name: "Test", mesh: mesh, depth: 1.0, zTop: 0.0)
    let area = Rect2(x: 0, y: 0, width: 2, height: 2)
    let cs = 0.04
    let actual = try ReliefHeightmap.rasterize(placed, over: area, cellSize: cs)

    // Reference oracle rasterisation.
    var expected = ReliefHeightmap(origin: area.min, cellSize: cs, columns: actual.columns, rows: actual.rows,
                                   baseDepth: 1.0)
    let depthOf = placed.depthMapper()
    let mapped = mesh.vertices.map { Vec3(placed.materialXY($0), z: depthOf($0.z)) }
    let half = cs / 2
    var t = 0
    while t + 2 < indices.count {
        let tri = [mapped[Int(indices[t])], mapped[Int(indices[t + 1])], mapped[Int(indices[t + 2])]]
        t += 3
        for j in 0..<expected.rows {
            let cy = area.min.y + Double(j) * cs
            for i in 0..<expected.columns {
                let cx = area.min.x + Double(i) * cs
                if let d = referenceMinDepth(of: tri, inBox: cx - half, cx + half, cy - half, cy + half),
                   d < expected[i, j] {
                    expected[i, j] = d
                }
            }
        }
    }

    var maxDiff = 0.0
    var worstInfo = ""
    for j in 0..<actual.rows {
        for i in 0..<actual.columns {
            let diff = abs(actual[i, j] - expected[i, j])
            if diff > maxDiff {
                maxDiff = diff
                worstInfo = "at (\(i),\(j)) center=\(actual.position(i, j)) actual=\(actual[i, j]) expected=\(expected[i, j])"
            }
        }
    }
    #expect(maxDiff < 1e-10, "max rasterizer diff \(maxDiff) \(worstInfo)")
}

@Test func dropCutterMatchesBruteForceAcrossAllProfiles() {
    var map = ReliefHeightmap(origin: Vec2(-0.5, 0.25), cellSize: 0.02, columns: 85, rows: 73, baseDepth: 0.75)
    var rng = SplitMix64(seed: 1337)
    for k in map.depths.indices {
        map.depths[k] = 0.05 + 0.65 * rng.next()
    }
    // Insert sharp peaks and flat plateaus.
    map[20, 20] = 0.0
    map[60, 45] = 0.01

    let profiles: [CutterProfile] = [
        CutterProfile(shape: .flat, radius: 0.125),
        CutterProfile(shape: .ball, radius: 0.125),
        CutterProfile(shape: .vee(angle: 90, tipDiameter: 0), radius: 0.25),
        CutterProfile(shape: .vee(angle: 60, tipDiameter: 0.02), radius: 0.18),
        CutterProfile(shape: .shaped(.bullNose(cornerRadius: 0.03)), radius: 0.125),
        CutterProfile(shape: .shaped(.taperedBallNose(tipRadius: 0.03, halfAngle: 5.5)), radius: 0.125),
        CutterProfile(shape: .shaped(.form(points: [
            FormToolPoint(height: 0.0, radius: 0.02),
            FormToolPoint(height: 0.05, radius: 0.08),
            FormToolPoint(height: 0.15, radius: 0.125),
        ])), radius: 0.125),
    ]

    for profile in profiles {
        let fast = DropCutter(map: map, cutter: profile)
        for _ in 0..<120 {
            let p = Vec2(-0.6 + rng.next() * 1.9, 0.15 + rng.next() * 1.7)
            let a = fast.depth(at: p)
            let b = referenceDropDepth(map: map, cutter: profile, at: p)
            #expect(abs(a - b) < 1e-12, "profile \(profile) at \(p): fast=\(a) ref=\(b)")
        }
    }
}

@Test func incrementalHeightfieldMeshMatchesColdBuild() throws {
    let samplesDir = repoRoot().appendingPathComponent("samples")
    let signData = try Data(contentsOf: samplesDir.appendingPathComponent("sign.loftline"))
    let project = try LoftLineProject.decode(from: signData)
    var ctx = CAMContext(document: project.document, tools: .seeded)
    ctx.operations = project.operations
    let tps = try project.operations.flatMap { try $0.generate(in: ctx) }
    let job = project.document.job
    let cell = Heightfield.automaticCellSize(width: job.width, height: job.height, targetCells: 80_000, minimum: 0.01)

    var player = SimulationPlayer(job: job, toolpaths: tps, rapidRate: 180, cellSize: cell)
    var incMesh = HeightfieldMesh()
    let total = player.timeline.totalTime
    let appearances: [StockAppearance] = [.preset(.oak), .preset(.oak), .preset(.maple), .default]

    // Scrub forward, then backward, then forward again while switching appearances.
    let fractions: [Double] = [0.05, 0.15, 0.35, 0.65, 1.0, 0.5, 0.2, 0.85, 1.0]
    for (idx, frac) in fractions.enumerated() {
        let app = appearances[min(idx / 3, appearances.count - 1)]
        let dirty = player.seekTrackingDirty(to: total * frac)
        incMesh.update(from: player.heightfield, thickness: job.thickness, dirty: dirty,
                       maxVertices: 50_000, appearance: app, unitsPerInch: 1)
        let cold = HeightfieldMesh(heightfield: player.heightfield, thickness: job.thickness,
                                   maxVertices: 50_000, appearance: app, unitsPerInch: 1)

        #expect(incMesh.indices == cold.indices, "indices diverged at step \(idx)")
        #expect(incMesh.positions.count == cold.positions.count)
        var maxPosErr: Float = 0
        var maxNormErr: Float = 0
        var maxColErr: Float = 0
        for k in incMesh.positions.indices {
            maxPosErr = max(maxPosErr, abs(incMesh.positions[k] - cold.positions[k]))
            maxNormErr = max(maxNormErr, abs(incMesh.normals[k] - cold.normals[k]))
            maxColErr = max(maxColErr, abs(incMesh.colors[k] - cold.colors[k]))
        }
        #expect(maxPosErr < 1e-6, "step \(idx) pos err \(maxPosErr)")
        #expect(maxNormErr < 1e-5, "step \(idx) norm err \(maxNormErr)")
        #expect(maxColErr < 1e-5, "step \(idx) col err \(maxColErr)")
    }
}

@Test func materialSimulatorBatchMatchesScalarCarveAcrossShapesAndZModes() {
    let tools: [Tool] = [
        Tool(name: "flat", kind: .endMill, diameter: 0.25, stepdown: 0.1, stepover: 0.1, feedRate: 60, plungeRate: 20),
        Tool(name: "ball", kind: .ballNose, diameter: 0.25, stepdown: 0.1, stepover: 0.1, feedRate: 60, plungeRate: 20),
        Tool(name: "vee", kind: .vBit, diameter: 0.5, angle: 90, stepdown: 0.1, stepover: 0.1, feedRate: 60, plungeRate: 20),
    ]
    for mode in [ZZeroMode.materialTop, .spoilboard] {
        let job = JobSetup(width: 4, height: 4, thickness: 0.75, zZero: mode)
        let c = MachineCoordinates(job: job)
        for tool in tools {
            var moves: [Move] = [.rapid(to: c.machineAtSafeZ(Vec2(0.5, 0.5)))]
            // Diagonal, horizontal, vertical, and ramped segments (enough to trigger parallel batching).
            for k in 0..<30 {
                let y = 0.5 + Double(k) * 0.1
                moves.append(.linear(to: c.machine(Vec2(0.5, y), depth: 0.1 + Double(k % 5) * 0.04), feed: 60))
                moves.append(.linear(to: c.machine(Vec2(3.5, y + 0.05), depth: 0.15 + Double(k % 4) * 0.05), feed: 60))
            }
            let tp = Toolpath(name: tool.name, kind: .profile, tool: tool, moves: moves)
            var batchSim = MaterialSimulator(job: job, cellSize: 0.02)
            batchSim.apply(tp)

            var serialSim = MaterialSimulator(job: job, cellSize: 0.02)
            let shape = ToolShape(tool: tool)
            for seg in MotionPath.segments(of: moves, arcTolerance: serialSim.arcTolerance) {
                serialSim.apply(seg, shape: shape)
            }

            var maxErr: Float = 0
            for k in batchSim.heightfield.depths.indices {
                maxErr = max(maxErr, abs(batchSim.heightfield.depths[k] - serialSim.heightfield.depths[k]))
            }
            #expect(maxErr < 1e-5, "mode=\(mode) tool=\(tool.name) maxErr=\(maxErr)")
        }
    }
}

// MARK: - Permanent performance ratchets

@Test func reliefAndSimulationPerformanceRatchet() throws {
    let samplesDir = repoRoot().appendingPathComponent("samples")
    let stlData = try Data(contentsOf: samplesDir.appendingPathComponent("relief.stl"))
    let mesh = try STLImporter(sourceUnits: .millimeter).importMesh(from: stlData, targetUnits: .inch)
    let reliefJob = JobSetup(width: 12, height: 12, thickness: 0.75)
    let placed = ModelPlacement.place(mesh, name: "Relief", in: reliefJob, fitting: Vec2(10, 10), depth: 0.5)
    let reliefArea = placed.footprint.insetBy(-0.2)

    let ballQuarter = ToolLibrary.seeded.tools[3]
    let ballEighth = ToolLibrary.seeded.tools[4]
    let region = [ReliefRegion.rectangle(placed.footprint)]
    let coords = MachineCoordinates(job: reliefJob)

    #if !DEBUG
    // Production release-mode ceilings (generous headroom over Apple M2 measurements;
    // still >10x tighter than the pre-optimization baselines so regressions fail loudly).
    var reliefMap = ReliefHeightmap(origin: .zero, cellSize: 0.01, columns: 1, rows: 1, baseDepth: 0)
    let rasterMS = try elapsedMS {
        reliefMap = try ReliefHeightmap.rasterize(placed, over: reliefArea, cellSize: 0.01)
    }
    var finMoves: [Move] = []
    let finishMS = elapsedMS {
        finMoves = ReliefFinishing.moves(map: reliefMap, region: region, tool: ballQuarter,
                                         stepover: 0.025, angle: 0, coords: coords,
                                         tolerance: 0.0005, clearance: 0.04)
    }
    let restMap = try ReliefHeightmap.rasterize(placed, over: reliefArea, cellSize: 0.02)
    let restMS = elapsedMS {
        _ = ReliefRest.region(map: restMap, boundary: region, tool: ballEighth, previousTool: ballQuarter,
                              margin: 0.0625, threshold: 0.01, tolerance: 0.0005)
    }

    let signData = try Data(contentsOf: samplesDir.appendingPathComponent("sign.loftline"))
    let signProject = try LoftLineProject.decode(from: signData)
    var signCtx = CAMContext(document: signProject.document, tools: .seeded)
    signCtx.operations = signProject.operations
    let signToolpaths = try signProject.operations.flatMap { try $0.generate(in: signCtx) }
    let signJob = signProject.document.job
    let signCell = Heightfield.automaticCellSize(width: signJob.width, height: signJob.height,
                                                 targetCells: 800_000, minimum: 0.004)
    var signPlayer = SimulationPlayer(job: signJob, toolpaths: signToolpaths, rapidRate: 180, cellSize: signCell)
    let simSignMS = elapsedMS {
        signPlayer = SimulationPlayer(job: signJob, toolpaths: signToolpaths, rapidRate: 180, cellSize: signCell)
        signPlayer.runToEnd()
    }
    let oak = StockAppearance.preset(.oak)
    let meshColdMS = elapsedMS {
        _ = HeightfieldMesh(heightfield: signPlayer.heightfield, thickness: signJob.thickness,
                            maxVertices: 200_000, appearance: oak, unitsPerInch: 1)
    }
    var scrubPlayer = SimulationPlayer(job: signJob, toolpaths: signToolpaths, rapidRate: 180, cellSize: signCell)
    var scrubMesh = HeightfieldMesh()
    let total = scrubPlayer.timeline.totalTime
    let scrub30MS = elapsedMS {
        for f in 1...30 {
            let dirty = scrubPlayer.seekTrackingDirty(to: total * Double(f) / 30.0)
            scrubMesh.update(from: scrubPlayer.heightfield, thickness: signJob.thickness, dirty: dirty,
                             maxVertices: 200_000, appearance: oak, unitsPerInch: 1)
        }
    }

    // Baselines were: raster 2560ms, finish 4970ms, rest 305ms, simSign 104ms, meshCold 16.2ms, scrub30 775ms.
    #expect(!finMoves.isEmpty)
    #expect(rasterMS < 100.0, "1M relief rasterize regressed: \(rasterMS) ms")
    #expect(finishMS < 350.0, "relief drop-cutter finishing regressed: \(finishMS) ms")
    #expect(restMS < 120.0, "relief rest region regressed: \(restMS) ms")
    #expect(simSignMS < 60.0, "800k sign simulation regressed: \(simSignMS) ms")
    #expect(meshColdMS < 6.0, "200k cold oak mesh build regressed: \(meshColdMS) ms")
    #expect(scrub30MS < 120.0, "30-frame oak scrub regressed: \(scrub30MS) ms")
    #else
    // Debug-mode sanity ratchet (catches algorithmic regressions during normal `scripts/test.sh`).
    let rasterMS = try elapsedMS {
        _ = try ReliefHeightmap.rasterize(placed, over: reliefArea, cellSize: 0.04)
    }
    let map = try ReliefHeightmap.rasterize(placed, over: reliefArea, cellSize: 0.05)
    let finishMS = elapsedMS {
        _ = ReliefFinishing.moves(map: map, region: region, tool: ballQuarter,
                                  stepover: 0.1, angle: 0, coords: coords,
                                  tolerance: 0.001, clearance: 0.04)
    }
    #expect(rasterMS < 2_000.0, "debug rasterize regressed: \(rasterMS) ms")
    #expect(finishMS < 3_000.0, "debug drop-cutter finishing regressed: \(finishMS) ms")
    #endif
}
