import CADCore
import CAMCore
import Foundation
import Testing
@testable import PostCore

@Suite struct PostSafetyGaps99Tests {
    func copy(_ p: PostProfile, _ edit: (inout PostProfile) -> Void = { _ in }) -> PostProfile {
        var c = p
        c.id = p.id + "-custom-1"
        edit(&c)
        return c
    }

    func cut(_ name: String, from x: Double = 1, pause: PauseStep? = nil) -> Toolpath {
        var tp = Toolpath(name: name, kind: .profile, tool: PostFixtures.endMill, moves: [
            .rapid(to: Vec3(x, 1, 0.2)),
            .linear(to: Vec3(x, 1, -0.1), feed: 30),
            .linear(to: Vec3(x + 1, 1, -0.1), feed: 100),
            .rapid(to: Vec3(x + 1, 1, 0.2)),
        ])
        tp.pauseAfter = pause
        return tp
    }

    func validate(_ gcode: String, profile: PostProfile, units: LengthUnit = .inch) -> [GCodeIssue] {
        let job = units == .millimeter ? PostFixtures.job().scaled(by: 25.4) : PostFixtures.job()
        return GCodeValidator(profile: profile, job: job, units: units).validate(gcode: gcode)
    }

    func wrap(_ body: String, unitsCode: String = "G20", safe: String = "0.2") -> String {
        """
        \(unitsCode)
        G90
        G0 Z\(safe)
        M3 S18000
        \(body)
        G0 Z\(safe)
        M5
        M30
        """
    }

    @Test func omittingBodyCommentsSuppressesToolpathAndPauseComments() throws {
        var p = copy(BuiltInPosts.avidMach4Inch) {
            $0.headerComments = false
            $0.bodyComments = .omit
            $0.toolChange = ["M5", "T{T} M6"]
            $0.pause = ["M5", "{STOP}"]
        }
        let job = PostJob(name: "NoComments", units: .inch, job: PostFixtures.job(),
                          toolpaths: [cut("A", pause: PauseStep(message: "Flip")), cut("B", from: 4)])
        let text = try TemplatePostProcessor(profile: p).post(job)
        #expect(!text.contains("Toolpath:"))
        #expect(!text.contains("Pause after toolpath:"))
        #expect(!text.contains("("))
        #expect(!text.contains(";"))
        #expect(text.hasPrefix("G20\n"))

        p.bodyComments = nil
        let withBody = try TemplatePostProcessor(profile: p).post(job)
        #expect(withBody.contains("( Toolpath: A [Profile] )"))
        #expect(withBody.contains("( Pause after toolpath: A )"))
    }

    @Test func bodyCommentsDefaultIsNilAndPreservesSchemaAndBuiltInValueEquality() throws {
        for builtIn in BuiltInPosts.all {
            #expect(builtIn.bodyComments == nil, "\(builtIn.id)")
            #expect(builtIn.emitsBodyComments, "\(builtIn.id)")
            let json = String(decoding: try builtIn.toJSON(), as: UTF8.self)
            #expect(!json.contains("\"bodyComments\""), "\(builtIn.id)")
        }

        var p = BuiltInPosts.avidMach4Inch
        #expect(p.requiredSchemaVersion == 1)
        p.bodyComments = .omit
        #expect(p.requiredSchemaVersion == 6)
        #expect(try PostProfile.fromJSON(p.toJSON()) == p)
        #expect(try PostProfile(snapshot: p.snapshot()) == p)

        #expect(throws: SnapshotError.newerSchema(found: 6, supported: 5)) {
            try SnapshotDecoding.decode(PostProfile.self, from: p.snapshot(), supported: 5)
        }

        var json = String(decoding: try p.toJSON(), as: UTF8.self)
        json = json.replacingOccurrences(of: "\"omit\"", with: "\"include\"")
        #expect(throws: (any Error).self) { try PostProfile.fromJSON(Data(json.utf8)) }

        p.bodyComments = nil
        #expect(p.requiredSchemaVersion == 1)
        #expect(p == BuiltInPosts.avidMach4Inch)
        #expect(BuiltInPosts.probeController(for: p) == .mach4)
    }

    @Test func postDraftReportStillChecksStopsWhenBodyCommentsAreOmitted() {
        let good = copy(BuiltInPosts.avidMach4Inch) {
            $0.headerComments = false
            $0.bodyComments = .omit
            $0.toolChange = ["M5", "T{T} M6"]
            $0.pause = ["M5", "{STOP}"]
        }
        let report = PostDraftReport.make(good)
        #expect(report.canSave, "\(report.problems)")
        #expect(report.program?.contains("Toolpath:") == false)
        #expect(PostDraftReport.sampleStopProblem(good) == nil)

        // Removing the stop must still be caught even though body comments are off.
        let bad = copy(BuiltInPosts.avidMach4Inch) {
            $0.headerComments = false
            $0.bodyComments = .omit
            $0.pause = ["M5"]
        }
        #expect(!PostDraftReport.make(bad).canSave)
        #expect(PostDraftReport.sampleStopProblem(bad) != nil)
    }

    // MARK: Item 5b — Controller line-length warnings

    @Test func grblWarnsOnlyWhenCodeAfterStrippingCommentsExceeds80Characters() {
        // 80-char code line is accepted; 81-char code line warns.
        let line80 = "G1 " + String(repeating: "X1.000 ", count: 11) // 3 + 77 = 80 chars
        let trimmed80 = line80.trimmingCharacters(in: .whitespaces) // 79 chars
        let exact80 = trimmed80 + "0" // 80 chars
        let over81 = exact80 + "0" // 81 chars
        #expect(exact80.count == 80 && over81.count == 81)

        var customGRBL = BuiltInPosts.avidMach4MM
        customGRBL.id = "my-grbl"
        customGRBL.controller = .grbl

        for profile in [BuiltInPosts.genericGRBLMM, copy(BuiltInPosts.genericGRBLMM), BuiltInPosts.genericGRBLInch, customGRBL] {
            let unitsCode = profile.units == .millimeter ? "G21" : "G20"
            let safe = profile.units == .millimeter ? "5" : "0.2"
            let longCommentOnly = "(" + String(repeating: "A", count: 140) + ")"
            let codeWithLongComment = "G0 X1 Y1 (" + String(repeating: "B", count: 120) + ") ; " + String(repeating: "C", count: 90)
            let ok = validate(wrap("\(longCommentOnly)\n\(codeWithLongComment)\n\(exact80)", unitsCode: unitsCode, safe: safe),
                              profile: profile, units: profile.units)
            #expect(!ok.contains { $0.message.contains("80-character") }, "\(profile.id): \(ok)")

            let bad = validate(wrap(over81, unitsCode: unitsCode, safe: safe), profile: profile, units: profile.units)
            let warning = bad.first { $0.severity == .warning && $0.message.contains("80-character") }
            #expect(warning != nil, "\(profile.id): \(bad)")
            #expect(warning?.line == 5, "\(profile.id)")
        }
    }

    @Test func mach4AndLinuxCNCWarnWhenAnyLineExceeds256Characters() {
        let exact256 = "(" + String(repeating: "x", count: 254) + ")"
        let over257 = "(" + String(repeating: "x", count: 255) + ")"
        #expect(exact256.count == 256 && over257.count == 257)

        var customMach4 = BuiltInPosts.avidMach4Inch
        customMach4.id = "my-mach4"
        customMach4.controller = .mach4

        for profile in [BuiltInPosts.avidMach4Inch, BuiltInPosts.avidMach4MM, copy(BuiltInPosts.avidMach4Inch),
                        BuiltInPosts.linuxCNCInch, BuiltInPosts.linuxCNCMM, BuiltInPosts.onefinityBBInch, customMach4] {
            let unitsCode = profile.units == .millimeter ? "G21" : "G20"
            let safe = profile.units == .millimeter ? "5" : "0.2"
            let ok = validate(wrap(exact256, unitsCode: unitsCode, safe: safe), profile: profile, units: profile.units)
            #expect(!ok.contains { $0.message.contains("256-character") }, "\(profile.id): \(ok)")

            let bad = validate(wrap(over257, unitsCode: unitsCode, safe: safe), profile: profile, units: profile.units)
            let warning = bad.first { $0.severity == .warning && $0.message.contains("256-character") }
            #expect(warning != nil, "\(profile.id): \(bad)")
            #expect(warning?.line == 5, "\(profile.id)")
        }
    }

    // MARK: Item 6 — Mandatory M0 vs optional-stop M1 safety

    @Test func optionalStopOnMassoUccncNcStudioAndCarbideMotionPostsM0() throws {
        let profiles = [BuiltInPosts.massoG3Inch, BuiltInPosts.massoG3MM, BuiltInPosts.uccncInch, BuiltInPosts.uccncMM,
                        BuiltInPosts.ncstudioMM, BuiltInPosts.carbideMotionInch, BuiltInPosts.carbideMotionMM]
        for profile in profiles {
            let job = PostJob(name: "Stop", units: .inch, job: PostFixtures.job(),
                              toolpaths: [cut("A", pause: PauseStep(message: "Flip", isOptionalStop: true)), cut("B", from: 4)])
            let lines = try TemplatePostProcessor(profile: profile).post(job).split(separator: "\n").map(String.init)
            #expect(lines.contains("M0"), "\(profile.id)")
            #expect(!lines.contains("M1"), "\(profile.id)")
        }
    }

    @Test func validatorRejectsM1OnControllersThatDoNotHonourOptionalStop() {
        var declaredGRBL = BuiltInPosts.avidMach4Inch
        declaredGRBL.id = "custom-grbl"
        declaredGRBL.controller = .grbl

        let cases: [(PostProfile, String)] = [
            (BuiltInPosts.genericGRBLMM, "GRBL ignores M1"),
            (copy(BuiltInPosts.genericGRBLInch), "GRBL ignores M1"),
            (declaredGRBL, "GRBL ignores M1"),
            (BuiltInPosts.carbideMotionInch, "Carbide Motion treats M1 as Sleep"),
            (copy(BuiltInPosts.carbideMotionMM), "Carbide Motion treats M1 as Sleep"),
            (BuiltInPosts.massoG3Inch, "MASSO has no documented Optional Stop switch"),
            (copy(BuiltInPosts.massoG3MM), "MASSO has no documented Optional Stop switch"),
            (BuiltInPosts.uccncInch, "UCCNC has no documented Optional Stop switch"),
            (copy(BuiltInPosts.uccncMM), "UCCNC has no documented Optional Stop switch"),
            (BuiltInPosts.ncstudioMM, "NcStudio has no documented Optional Stop switch"),
            (copy(BuiltInPosts.ncstudioMM), "NcStudio has no documented Optional Stop switch"),
            (BuiltInPosts.othermillInch, "does not support M1"),
            (BuiltInPosts.onefinityBBInch, "does not support M1"),
        ]
        for (profile, fragment) in cases {
            let unitsCode = profile.units == .millimeter ? "G21" : "G20"
            let safe = profile.units == .millimeter ? "5" : "0.2"
            let m1Program = wrap("M5\nM1\nM3 S18000", unitsCode: unitsCode, safe: safe)
            let issues = validate(m1Program, profile: profile, units: profile.units)
            let err = issues.first { $0.severity == .error && $0.message.contains(fragment) }
            #expect(err != nil, "\(profile.id): expected '\(fragment)' in \(issues)")
            #expect(err?.line == 6, "\(profile.id)")

            // Mandatory M0 stays clean.
            let m0Program = wrap("M5\nM0\nM3 S18000", unitsCode: unitsCode, safe: safe)
            let m0Issues = validate(m0Program, profile: profile, units: profile.units)
            #expect(!m0Issues.contains { $0.message.contains("M1") }, "\(profile.id): \(m0Issues)")
        }

        // Mach4 and LinuxCNC honour M1 with their Optional Stop switch, so M1 stays clean there.
        for profile in [BuiltInPosts.avidMach4Inch, BuiltInPosts.linuxCNCInch] {
            let issues = validate(wrap("M5\nM1\nM3 S18000"), profile: profile, units: .inch)
            #expect(issues.isEmpty, "\(profile.id): \(issues)")
        }
    }

    @Test func customCopyCannotSilentlyEmitM1InPostEditor() {
        for base in [BuiltInPosts.genericGRBLMM, BuiltInPosts.massoG3Inch, BuiltInPosts.uccncInch,
                     BuiltInPosts.ncstudioMM, BuiltInPosts.carbideMotionInch] {
            let c = copy(base) { $0.preamble.append("M1") }
            let report = PostDraftReport.make(c)
            #expect(!report.canSave, "\(base.id)")
            #expect(report.issues.contains { $0.severity == .error && $0.message.contains("M1") }, "\(base.id): \(report.issues)")
        }
    }

    // MARK: Item 8 — GRBL arc safety (G90.1 rejection & I/J precision)

    @Test func grblRejectsAbsoluteArcsAndG90Point1() {
        var declared = BuiltInPosts.avidMach4MM
        declared.id = "shop-grbl"
        declared.controller = .grbl
        declared.arcOutput = .absoluteIJ

        let absMM = copy(BuiltInPosts.genericGRBLMM) { $0.arcOutput = .absoluteIJ }
        let absInch = copy(BuiltInPosts.genericGRBLInch) { $0.arcOutput = .absoluteIJ }

        for profile in [absMM, absInch, declared] {
            // Caught by DialectChecks directly.
            let dialect = DialectChecks.issues(toolpaths: [cut("A")], profile: profile)
            #expect(dialect.contains { $0.severity == .error && $0.message == DialectChecks.grblAbsoluteArcsMessage }, "\(profile.id)")

            // Caught in PostDraftReport (blocks Save in the editor).
            let report = PostDraftReport.make(profile)
            #expect(!report.canSave, "\(profile.id)")
            #expect(report.issues.contains { $0.severity == .error && $0.message == DialectChecks.grblAbsoluteArcsMessage }, "\(profile.id)")
        }

        // A literal G90.1 in G-code is caught even on an incremental GRBL post.
        let gcode = wrap("G90.1\nG0 X10 Y10", unitsCode: "G21", safe: "5")
        let issues = validate(gcode, profile: BuiltInPosts.genericGRBLMM, units: .millimeter)
        let err = issues.first { $0.severity == .error && $0.message == DialectChecks.grblAbsoluteArcsMessage }
        #expect(err != nil && err?.line == 5, "\(issues)")

        // Non-GRBL posts still allow G90.1 / absoluteIJ.
        var mach4Abs = BuiltInPosts.avidMach4Inch
        mach4Abs.arcOutput = .absoluteIJ
        #expect(DialectChecks.issues(toolpaths: [cut("A")], profile: mach4Abs).isEmpty)
        #expect(validate(wrap("G90.1\nG0 X2 Y1\nG1 Z-0.1 F30\nG2 X0 Y1 I1 J1"), profile: mach4Abs, units: .inch).isEmpty)
    }

    @Test func grblWarnsOnCoarseArcPrecisionAndStaysQuietWhenLinearizedOrSufficient() {
        let coarseMM = copy(BuiltInPosts.genericGRBLMM) { $0.decimals = 2 }
        let coarseInch = copy(BuiltInPosts.genericGRBLInch) { $0.decimals = 3 }
        var declaredCoarse = BuiltInPosts.avidMach4MM
        declaredCoarse.id = "custom-grbl-coarse"
        declaredCoarse.controller = .grbl
        declaredCoarse.decimals = 2

        for profile in [coarseMM, coarseInch, declaredCoarse] {
            let dialect = DialectChecks.issues(toolpaths: [cut("A")], profile: profile)
            #expect(dialect.contains { $0.severity == .warning && $0.message.hasPrefix(DialectChecks.grblArcPrecisionWarningPrefix) },
                    "\(profile.id): \(dialect)")

            // Validator catches arcs in G-code too, once per program, with the exact same message so export merges cleanly.
            let unitsCode = profile.units == .millimeter ? "G21" : "G20"
            let safe = profile.units == .millimeter ? "5" : "0.2"
            let depth = profile.units == .millimeter ? "-2" : "-0.1"
            let arcBody = "G0 X1 Y1\nG1 Z\(depth) F30\nG2 X3 Y1 I1 J0 F100\nG3 X1 Y1 I-1 J0"
            let valIssues = validate(wrap(arcBody, unitsCode: unitsCode, safe: safe), profile: profile, units: profile.units)
            let precisionWarnings = valIssues.filter {
                $0.severity == .warning && $0.message.hasPrefix(DialectChecks.grblArcPrecisionWarningPrefix)
            }
            #expect(precisionWarnings.count == 1, "\(profile.id): \(valIssues)")
            #expect(precisionWarnings[0].line == 7, "\(profile.id)")
            #expect(precisionWarnings[0].message == dialect.first { $0.message.hasPrefix(DialectChecks.grblArcPrecisionWarningPrefix) }?.message)
        }

        // Linearized arcs on a coarse GRBL post do not emit G2/G3, so no Error 33 warning.
        let linearMM = copy(BuiltInPosts.genericGRBLMM) { $0.decimals = 2; $0.arcOutput = .linearize }
        let linearInch = copy(BuiltInPosts.genericGRBLInch) { $0.decimals = 3; $0.arcOutput = .linearize }
        for profile in [linearMM, linearInch] {
            let dialect = DialectChecks.issues(toolpaths: [cut("A")], profile: profile)
            #expect(!dialect.contains { $0.message.hasPrefix(DialectChecks.grblArcPrecisionWarningPrefix) }, "\(profile.id)")
        }

        // Built-in GRBL posts (3 decimals mm, 4 decimals inch) stay quiet.
        for profile in [BuiltInPosts.genericGRBLMM, BuiltInPosts.genericGRBLInch] {
            let dialect = DialectChecks.issues(toolpaths: [cut("A")], profile: profile)
            #expect(!dialect.contains { $0.message.hasPrefix(DialectChecks.grblArcPrecisionWarningPrefix) }, "\(profile.id)")
        }
    }

    @Test func allBuiltInPostsTriggerNoNewFalsePositives() throws {
        for p in BuiltInPosts.all {
            let report = PostDraftReport.make(p)
            #expect(report.canSave && report.issues.isEmpty, "\(p.id): \(report.problems) \(report.issues)")
            let dialectErrors = DialectChecks.issues(toolpaths: [cut("A")], profile: p).filter { $0.severity == .error }
            #expect(dialectErrors.isEmpty, "\(p.id): \(dialectErrors)")
        }
    }
}
