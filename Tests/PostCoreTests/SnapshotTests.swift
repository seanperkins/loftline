import CADCore
import Foundation
import Testing
@testable import PostCore

@Suite struct SnapshotTests {
    private func object(_ v: JSONValue) -> [String: JSONValue] {
        guard case .object(let o) = v else { Issue.record("not an object"); return [:] }
        return o
    }

    @Test func builtInsRoundTripThroughSnapshots() throws {
        for p in BuiltInPosts.all { #expect(try PostProfile(snapshot: p.snapshot()) == p, "\(p.id)") }
        for m in BuiltInMachines.all { #expect(try MachineDefinition(snapshot: m.snapshot()) == m, "\(m.id)") }
    }

    @Test func everyFieldSurvivesTheDecoder() throws {
        var p = BuiltInPosts.avidMach4Inch
        p.id = "x"; p.name = "X"; p.version = "9.9"; p.lineNumbers = true; p.pause = ["M0"]; p.helicalArcs = false
        p.spindleDwellSeconds = 0.25; p.arcTolerance = 0.00123; p.footer = ["M30", "%"]
        p.prelude = ["%", "O1000"]; p.unitsCodes = .g70g71; p.lineEnding = .crlf; p.bodyComments = .omit
        #expect(try PostProfile(snapshot: p.snapshot()) == p)
        #expect(try PostProfile.fromJSON(p.toJSON()) == p)
        let m = MachineDefinition(id: "m", name: "M", units: .millimeter, limits: BuiltInPosts.avidMach4MM.limits, postIDs: ["a", "b"],
                                  rapidRate: 5000, maxFeed: 4000, minRPM: 1000, maxRPM: 24000, notes: "n")
        #expect(try MachineDefinition(snapshot: m.snapshot()) == m)
    }

    @Test func schemaVersionIsAlwaysWritten() throws {
        // The built-ins that dwell in milliseconds need version 2 (an older LoftLine would print {MILLISECONDS}); the rest are 1.
        // Syntec and Haas need 3: a program wrapper, G70/G71, {DECIMAL_SECONDS} and {APPROACH_Z}.
        let versionTwo: Set<String> = ["uccnc-inch", "uccnc-mm"]
        let versionThree: Set<String> = ["syntec-inch", "syntec-mm", "haas-inch", "haas-mm"]
        // NcStudio needs 4: its ' comments.
        let versionFour: Set<String> = ["ncstudio-mm"]
        // MASSO needs 5: CRLF line endings (#99 item 4).
        let versionFive: Set<String> = ["masso-g3-inch", "masso-g3-mm"]
        for p in BuiltInPosts.all {
            let v = JSONValue.number(versionFive.contains(p.id) ? 5 : versionFour.contains(p.id) ? 4 : versionThree.contains(p.id) ? 3 : versionTwo.contains(p.id) ? 2 : 1)
            #expect(object(try p.snapshot())["schemaVersion"] == v, "\(p.id)")
            #expect(object(try JSONDecoder().decode(JSONValue.self, from: p.toJSON()))["schemaVersion"] == v, "\(p.id)")
        }
        #expect(versionTwo.union(versionThree).union(versionFour).union(versionFive).allSatisfy { BuiltInPosts.profile(id: $0) != nil })
        #expect(object(try BuiltInMachines.all[0].snapshot())["schemaVersion"] == .number(1))
        #expect(PostProfile.currentSchemaVersion == 6 && MachineDefinition.currentSchemaVersion == 1)
    }

    /// The written version is what the content needs (#99 item 1): an older LoftLine would print `{MILLISECONDS}` literally.
    @Test func aMillisecondDwellIsWrittenAsVersionTwoAndOnlyThen() throws {
        var ms = BuiltInPosts.avidMach4Inch
        ms.id = "ms"
        ms.dwell = "G4 P{MILLISECONDS}"
        #expect(object(try ms.snapshot())["schemaVersion"] == .number(2))
        #expect(object(try JSONDecoder().decode(JSONValue.self, from: ms.toJSON()))["schemaVersion"] == .number(2))
        // Read back, it holds 1 in memory and equals what was written.
        let back = try PostProfile(snapshot: ms.snapshot())
        #expect(back == ms && back.schemaVersion == 1)
        #expect(try PostProfile.fromJSON(ms.toJSON()) == ms)
        // Switched back to seconds, it is written as 1 again.
        var seconds = try PostProfile.fromJSON(ms.toJSON())
        seconds.dwell = "G4 P{SECONDS}"
        #expect(object(try seconds.snapshot())["schemaVersion"] == .number(1))
        // A reader of version 1 refuses the millisecond post.
        #expect(throws: SnapshotError.newerSchema(found: 2, supported: 1)) {
            try SnapshotDecoding.decode(PostProfile.self, from: ms.snapshot(), supported: 1)
        }
    }

    /// Version 3 (#106, #110, #111): a program wrapper, G70/G71, `{DECIMAL_SECONDS}` or `{APPROACH_Z}`, each of which an
    /// older LoftLine would drop or print literally.
    @Test func eachVersionThreeFeatureIsWrittenAsVersionThree() throws {
        func version(_ change: (inout PostProfile) -> Void) throws -> JSONValue? {
            var p = BuiltInPosts.avidMach4Inch
            p.id = "v3"
            change(&p)
            #expect(p.requiredSchemaVersion == 3)
            return object(try p.snapshot())["schemaVersion"]
        }
        #expect(try version { $0.prelude = ["%"] } == .number(3))
        #expect(try version { $0.unitsCodes = .g70g71 } == .number(3))
        #expect(try version { $0.dwell = "G4 X{DECIMAL_SECONDS}" } == .number(3))
        #expect(try version { $0.useToolLengthOffset = true; $0.toolLengthOffset = "G0 G43 Z{APPROACH_Z} H{T}" } == .number(3))
        #expect(try version { $0.footer.append("G0 Z{APPROACH_Z}") } == .number(3))
        #expect(try version { $0.pause = ["M5", "G0 Z{APPROACH_Z}", "{STOP}"] } == .number(3))
        var v3 = BuiltInPosts.avidMach4Inch
        v3.prelude = ["%"]
        #expect(throws: SnapshotError.newerSchema(found: 3, supported: 2)) {
            try SnapshotDecoding.decode(PostProfile.self, from: v3.snapshot(), supported: 2)
        }
    }

    @Test func anEmptyPreludeIsNone() {
        var p = BuiltInPosts.avidMach4Inch
        p.prelude = []
        #expect(p.normalized.prelude == nil && p.normalized == BuiltInPosts.avidMach4Inch)
        #expect(p.requiredSchemaVersion == 1)
    }

    @Test func unitsCodesNameTheUnitsWord() {
        var mm = BuiltInPosts.avidMach4MM, inch = BuiltInPosts.avidMach4Inch
        #expect(mm.unitsCode == "G21" && inch.unitsCode == "G20")
        mm.unitsCodes = .g70g71; inch.unitsCodes = .g70g71
        #expect(mm.unitsCode == "G71" && inch.unitsCode == "G70")
    }

    /// A stored version never reaches value equality: a GRBL copy saved by a newer LoftLine is still the built-in, and still
    /// writes M0 for an optional stop (#115).
    @Test func aDecodedVersionDoesNotDefeatBuiltInRecognition() throws {
        var o = object(try BuiltInPosts.genericGRBLMM.snapshot())
        o["schemaVersion"] = .number(2)
        let copy = try PostProfile(snapshot: .object(o))
        #expect(copy == BuiltInPosts.genericGRBLMM)
        #expect(!copy.honoursOptionalStop)
    }

    @Test func schemaVersionAbsentDecodesAsOne() throws {
        var post = object(try BuiltInPosts.avidMach4Inch.snapshot()); post["schemaVersion"] = nil
        #expect(try PostProfile(snapshot: .object(post)).schemaVersion == 1)
        var machine = object(try BuiltInMachines.all[0].snapshot()); machine["schemaVersion"] = nil
        #expect(try MachineDefinition(snapshot: .object(machine)).schemaVersion == 1)
        let data = try JSONEncoder().encode(JSONValue.object(post))
        #expect(try PostProfile.fromJSON(data).schemaVersion == 1)
    }

    @Test func newerSchemaThrows() throws {
        let future = PostProfile.currentSchemaVersion + 1
        var post = object(try BuiltInPosts.avidMach4Inch.snapshot()); post["schemaVersion"] = .number(Double(future))
        post["aFieldFromTheFuture"] = .array([.string("x")])
        let refused = SnapshotError.newerSchema(found: future, supported: PostProfile.currentSchemaVersion)
        #expect(throws: refused) { try PostProfile(snapshot: .object(post)) }
        #expect(throws: refused) {
            try PostProfile.fromJSON(JSONEncoder().encode(JSONValue.object(post)))
        }
        var machine = object(try BuiltInMachines.all[0].snapshot()); machine["schemaVersion"] = .number(2)
        #expect(throws: SnapshotError.newerSchema(found: 2, supported: 1)) { try MachineDefinition(snapshot: .object(machine)) }
        #expect(throws: SnapshotError.newerSchema(found: 2, supported: 1)) {
            try MachineDefinition.fromJSON(JSONEncoder().encode(JSONValue.object(machine)))
        }
    }

    @Test func newerSchemaWinsOverAnUndecodableField() throws {
        var post = object(try BuiltInPosts.avidMach4Inch.snapshot())
        let future = PostProfile.currentSchemaVersion + 1
        post["schemaVersion"] = .number(Double(future)); post["decimals"] = .string("not a number any more")
        #expect(throws: SnapshotError.newerSchema(found: future, supported: PostProfile.currentSchemaVersion)) {
            try PostProfile(snapshot: .object(post))
        }
    }

    @Test func undecodableSnapshotIsMalformed() {
        for bad in [JSONValue.string("nope"), .null, .object(["id": .string("only")])] {
            do { _ = try PostProfile(snapshot: bad); Issue.record("accepted \(bad)") } catch let e as SnapshotError {
                guard case .malformed = e else { Issue.record("wrong error \(e)"); continue }
            } catch { Issue.record("not a SnapshotError: \(error)") }
            do { _ = try MachineDefinition(snapshot: bad); Issue.record("accepted \(bad)") } catch let e as SnapshotError {
                guard case .malformed = e else { Issue.record("wrong error \(e)"); continue }
            } catch { Issue.record("not a SnapshotError: \(error)") }
        }
    }
}

/// A post that asks for absurd precision would exhaust memory when numbers are formatted with it.
@Suite struct SnapshotBoundsTests {
    @Test func decimalsAreBoundedWhereverAPostIsRead() throws {
        for decimals in [1_000_000_000, 13, -1] {
            var post = BuiltInPosts.avidMach4Inch
            post.decimals = decimals
            let snapshot = try post.snapshot()
            do { _ = try PostProfile(snapshot: snapshot); Issue.record("accepted decimals \(decimals)") } catch let e as SnapshotError {
                guard case .malformed(let why) = e else { Issue.record("wrong error \(e)"); continue }
                #expect(why.contains("decimals"), "\(why)")
            }
            #expect(throws: SnapshotError.self) { try PostProfile.fromJSON(JSONEncoder().encode(snapshot)) }
            var feed = BuiltInPosts.avidMach4Inch
            feed.feedDecimals = decimals
            #expect(throws: SnapshotError.self) { try PostProfile(snapshot: feed.snapshot()) }
        }
        for decimals in [0, 3, 4, 12] {
            var post = BuiltInPosts.avidMach4Inch
            post.decimals = decimals; post.feedDecimals = decimals
            #expect(try PostProfile(snapshot: post.snapshot()) == post)
        }
    }
}
