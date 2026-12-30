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

        let bad = copy(BuiltInPosts.avidMach4Inch) {
            $0.headerComments = false
            $0.bodyComments = .omit
            $0.pause = ["M5"]
        }
        #expect(!PostDraftReport.make(bad).canSave)
        #expect(PostDraftReport.sampleStopProblem(bad) != nil)
    }

    /// GRBL buffers at most 79 bytes (`LINE_BUFFER_SIZE` 80 with its terminator) after dropping comments and spaces.
    @Test func grblWarnsWhenCompactCodeExceeds79Bytes() {
        let compact80 = "G" + String(repeating: "0", count: 77) + "90"
        let compact79 = "G" + String(repeating: "0", count: 76) + "90"
        let spaced = "G90" + String(repeating: " ", count: 80) + "G17"
        #expect(compact80.utf8.count == 80 && compact79.utf8.count == 79)

        var customGRBL = BuiltInPosts.avidMach4MM
        customGRBL.id = "my-grbl"
        customGRBL.controller = .grbl

        for profile in [BuiltInPosts.genericGRBLMM, copy(BuiltInPosts.genericGRBLMM), BuiltInPosts.genericGRBLInch, customGRBL] {
            let unitsCode = profile.units == .millimeter ? "G21" : "G20"
            let safe = profile.units == .millimeter ? "5" : "0.2"
            let longCommentOnly = "(" + String(repeating: "A", count: 140) + ")"
            let codeWithLongComment = "G0 X1 Y1 (" + String(repeating: "B", count: 120) + ") ; " + String(repeating: "C", count: 90)
            let ok = validate(wrap([longCommentOnly, codeWithLongComment, compact79, spaced].joined(separator: "\n"),
                                   unitsCode: unitsCode, safe: safe), profile: profile, units: profile.units)
            #expect(!ok.contains { $0.message.contains("79-byte") }, "\(profile.id): \(ok)")

            let bad = validate(wrap(compact80, unitsCode: unitsCode, safe: safe), profile: profile, units: profile.units)
            let warning = bad.first { $0.severity == .warning && $0.message.contains("79-byte") }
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

            let m0Program = wrap("M5\nM0\nM3 S18000", unitsCode: unitsCode, safe: safe)
            let m0Issues = validate(m0Program, profile: profile, units: profile.units)
            #expect(!m0Issues.contains { $0.message.contains("M1") }, "\(profile.id): \(m0Issues)")
        }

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

    @Test func grblRejectsAbsoluteArcsAndG90Point1() {
        var declared = BuiltInPosts.avidMach4MM
        declared.id = "shop-grbl"
        declared.controller = .grbl
        declared.arcOutput = .absoluteIJ

        let absMM = copy(BuiltInPosts.genericGRBLMM) { $0.arcOutput = .absoluteIJ }
        let absInch = copy(BuiltInPosts.genericGRBLInch) { $0.arcOutput = .absoluteIJ }

        for profile in [absMM, absInch, declared] {
            let dialect = DialectChecks.issues(toolpaths: [cut("A")], profile: profile)
            #expect(dialect.contains { $0.severity == .error && $0.message == DialectChecks.grblAbsoluteArcsMessage }, "\(profile.id)")

            let report = PostDraftReport.make(profile)
            #expect(!report.canSave, "\(profile.id)")
            #expect(report.issues.contains { $0.severity == .error && $0.message == DialectChecks.grblAbsoluteArcsMessage }, "\(profile.id)")
        }

        let gcode = wrap("G90.1\nG0 X10 Y10", unitsCode: "G21", safe: "5")
        let issues = validate(gcode, profile: BuiltInPosts.genericGRBLMM, units: .millimeter)
        let err = issues.first { $0.severity == .error && $0.message == DialectChecks.grblAbsoluteArcsMessage }
        #expect(err != nil && err?.line == 5, "\(issues)")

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

        let linearMM = copy(BuiltInPosts.genericGRBLMM) { $0.decimals = 2; $0.arcOutput = .linearize }
        let linearInch = copy(BuiltInPosts.genericGRBLInch) { $0.decimals = 3; $0.arcOutput = .linearize }
        for profile in [linearMM, linearInch] {
            let dialect = DialectChecks.issues(toolpaths: [cut("A")], profile: profile)
            #expect(!dialect.contains { $0.message.hasPrefix(DialectChecks.grblArcPrecisionWarningPrefix) }, "\(profile.id)")
        }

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

    /// Comments do not nest: the first `)` ends one, so code after it runs, and a nested `(` is refused.
    @Test func nestedParenthesesNeverHideCode() {
        let parsed = GCodeParser.parse("((note)M1\n(a(b)G0 X1\n(plain) G0 X2", comments: .standard)
        #expect(parsed.blocks.map(\.line) == [1, 2, 3])
        #expect(parsed.blocks[0].has("M", 1) && parsed.blocks[1].value("X") == 1)
        #expect(parsed.nestedCommentLines == [1, 2])

        let issues = validate(wrap("((note)G90.1\n((note)M1", unitsCode: "G21", safe: "5"), profile: BuiltInPosts.genericGRBLMM,
                              units: .millimeter)
        #expect(issues.contains { $0.severity == .error && $0.message == DialectChecks.grblAbsoluteArcsMessage && $0.line == 5 })
        #expect(issues.contains { $0.severity == .error && $0.message.contains("GRBL ignores M1") && $0.line == 6 })
        #expect(issues.contains { $0.severity == .error && $0.message.contains("comments do not nest") && $0.line == 5 })

        let nested = copy(BuiltInPosts.avidMach4Inch) { $0.preamble.append("((note)M1") }
        #expect(nested.postProblem?.contains("comments do not nest") == true)
        let smuggled = copy(BuiltInPosts.avidMach4Inch) { $0.preamble.append("(a(b) {JOB_NAME} ;)") }
        let report = PostDraftReport.make(smuggled)
        #expect(!report.canSave)
        #expect(report.problems.contains { $0.contains("{JOB_NAME} is text and must be inside a comment") }, "\(report.problems)")
        #expect(report.problems.contains { $0.contains("comments do not nest") }, "\(report.problems)")
    }

    /// A `G90.1` in a comment does not state the arc centre mode: the builder still writes it, and GRBL is refused once.
    @Test func commentedG90Point1NeitherSuppressesTheModeNorTheGRBLError() throws {
        let job = PostJob(name: "Arc", units: .inch, job: PostFixtures.job(), toolpaths: [cut("A")])
        for preamble in ["(G90.1)", "; G90.1", "G91.1"] {
            let mach4 = copy(BuiltInPosts.avidMach4Inch) { $0.arcOutput = .absoluteIJ; $0.preamble.append(preamble) }
            let text = try TemplatePostProcessor(profile: mach4).post(job)
            #expect(text.split(separator: "\n").contains("G90.1"), "\(preamble)")
        }
        let stated = copy(BuiltInPosts.avidMach4Inch) { $0.arcOutput = .absoluteIJ; $0.preamble.append("G90.1") }
        let text = try TemplatePostProcessor(profile: stated).post(job)
        #expect(text.split(separator: "\n").filter { $0 == "G90.1" }.count == 1)

        for preamble in ["(G90.1)", "; G90.1", "G90.1"] {
            let grbl = copy(BuiltInPosts.genericGRBLMM) { $0.arcOutput = .absoluteIJ; $0.preamble.append(preamble) }
            let report = PostDraftReport.make(grbl)
            #expect(!report.canSave, "\(preamble)")
            #expect(report.issues.filter { $0.message == DialectChecks.grblAbsoluteArcsMessage }.count == 1, "\(preamble): \(report.issues)")
        }
    }

    @Test func validatorFollowsTheArcCentreModeInForce() {
        let arc = "G0 X2 Y1\nG1 Z-0.1 F30\nG2 X0 Y1 I1 J1"
        var mach4Abs = BuiltInPosts.avidMach4Inch
        mach4Abs.arcOutput = .absoluteIJ
        let switched = validate(wrap("G91.1\n" + arc), profile: mach4Abs, units: .inch)
        #expect(switched.contains { $0.severity == .error && $0.message.contains("G91.1 in force") && $0.line == 8 }, "\(switched)")

        let mach4Inc = BuiltInPosts.avidMach4Inch
        let absolute = validate(wrap("G90.1\nG0 X2 Y1\nG1 Z-0.1 F30\nG2 X0 Y1 I-1 J0"), profile: mach4Inc, units: .inch)
        #expect(absolute.contains { $0.severity == .error && $0.message.contains("G90.1 in force") }, "\(absolute)")

        let grblAbs = copy(BuiltInPosts.genericGRBLMM) { $0.arcOutput = .absoluteIJ }
        let mm = "G0 X20 Y10\nG1 Z-2 F300\nG2 X0 Y10 I10 J10"
        let unstated = validate(wrap(mm, unitsCode: "G21", safe: "5"), profile: grblAbs, units: .millimeter)
        #expect(unstated.contains { $0.message == DialectChecks.grblAbsoluteArcsMessage && $0.line == 7 }, "\(unstated)")
        let twice = validate(wrap("G90.1\nG90.1\n" + mm, unitsCode: "G21", safe: "5"), profile: grblAbs, units: .millimeter)
        #expect(twice.filter { $0.message.hasPrefix(DialectChecks.grblAbsoluteArcsMessage) }.map(\.message)
            == [DialectChecks.grblAbsoluteArcsMessage], "\(twice)")
    }

    /// A bare CR ends a line, as it does for the controller, so it cannot hide code behind a `;` comment.
    @Test func bareCarriageReturnEndsALine() {
        let program = "G21\nG90\nG0 Z5\nM3 S18000\n; ok\rM1\rG90.1\rG0 Z5\nM5\nM30\n"
        #expect(GCodeParser.parse(program, comments: .standard).blocks.contains { $0.has("M", 1) && $0.line == 6 })
        let issues = validate(program, profile: BuiltInPosts.genericGRBLMM, units: .millimeter)
        #expect(issues.contains { $0.severity == .error && $0.message.contains("GRBL ignores M1") && $0.line == 6 }, "\(issues)")
        #expect(issues.contains { $0.message == DialectChecks.grblAbsoluteArcsMessage && $0.line == 7 }, "\(issues)")
        let read = GCodeReader.read("G21\n; x\rG0 X5 Y5\n", units: .millimeter, startZ: 5)
        #expect(read.moveCount == 1)
    }

    @Test func tabAfterAnAddressLetterIsStillThatWordAndTemplatesRefuseControlCharacters() {
        let parsed = GCodeParser.parse("G\t90.1\nM\t1", comments: .standard)
        #expect(parsed.garbage.isEmpty)
        #expect(parsed.blocks[0].has("G", 90.1) && parsed.blocks[1].has("M", 1))

        for line in ["G90\tG17", "G90\u{7F}", "G90\u{1B}"] {
            let p = copy(BuiltInPosts.avidMach4Inch) { $0.preamble.append(line) }
            #expect(p.lineBreakProblem?.contains("control character") == true, "\(line)")
            #expect(!PostDraftReport.make(p).canSave, "\(line)")
        }
        let broken = copy(BuiltInPosts.avidMach4Inch) { $0.preamble.append("G90\rG17") }
        #expect(broken.lineBreakProblem?.contains("line break") == true)
    }

    @Test func chainedCustomSuffixesKeepTheFamily() {
        let id = BuiltInPosts.genericGRBLMM.id
        #expect(BuiltInPosts.family(of: id + "-custom-1-custom-1") == id)
        #expect(BuiltInPosts.family(of: id + "-custom-2-custom-10-custom-3") == id)
        #expect(BuiltInPosts.family(of: "shop-custom-1-custom-1") == nil)
        var chained = BuiltInPosts.genericGRBLMM
        chained.id = id + "-custom-1-custom-1"
        #expect(!chained.honoursOptionalStop && DialectChecks.isGRBL(chained))
    }

    /// A literal arc in a template is checked for GRBL's precision even when the post writes its own arcs as lines.
    @Test func literalArcOnALinearizingCoarseGRBLPostWarns() {
        let p = copy(BuiltInPosts.genericGRBLInch) { $0.decimals = 3; $0.arcOutput = .linearize }
        let issues = validate(wrap("G0 X1 Y1\nG1 Z-0.1 F30\nG2 X3 Y1 I1 J0 F100"), profile: p, units: .inch)
        #expect(issues.contains { $0.severity == .warning && $0.message.hasPrefix(DialectChecks.grblArcPrecisionWarningPrefix) },
                "\(issues)")
    }

    /// Spaces and a mid-line `/` mean nothing to GRBL (`M0 1` and `M0/1` are M01, `G90 .1` is G90.1): none passes as a stop.
    @Test func spacedAndSlashedWordsAreReadAsTheControllerJoinsThem() throws {
        let parsed = GCodeParser.parse("M0 1\nG90 .1\nG0 X 1 0", comments: .standard)
        #expect(parsed.garbage.isEmpty)
        #expect(parsed.blocks[0].has("M", 1) && parsed.blocks[1].has("G", 90.1) && parsed.blocks[2].value("X") == 10)

        for stop in ["M0 1", "M0/1"] {
            let p = try PostProfile.fromJSON(copy(BuiltInPosts.genericGRBLInch) { $0.toolChange = ["M5", stop] }.toJSON())
            #expect(PostDraftReport.sampleStopProblem(p) != nil, "\(stop)")
            #expect(!PostDraftReport.make(p).canSave, "\(stop)")
            let issues = validate(wrap("M5\n\(stop)\nM3 S18000"), profile: p, units: .inch)
            #expect(issues.contains { $0.severity == .error && $0.line == 6 }, "\(stop): \(issues)")
        }
        let arcs = copy(BuiltInPosts.genericGRBLInch) { $0.preamble.append("G90 .1") }
        #expect(!PostDraftReport.make(arcs).canSave)
        #expect(validate(wrap("G90 .1"), profile: arcs, units: .inch)
            .contains { $0.severity == .error && $0.message == DialectChecks.grblAbsoluteArcsMessage })
    }

    /// A block-delete line may be skipped, so `/G90.1` neither states the arc centre mode for the builder nor for the validator.
    @Test func blockDeletedArcCentreModeSetsNothing() throws {
        let p = copy(BuiltInPosts.linuxCNCInch) { $0.arcOutput = .absoluteIJ; $0.preamble += ["G91.1", "/g90.1"] }
        let text = try TemplatePostProcessor(profile: p).post(PostJob(name: "Arc", units: .inch, job: PostFixtures.job(),
                                                                      toolpaths: [cut("A")]))
        let lines = text.split(separator: "\n").map(String.init)
        let skipped = try #require(lines.firstIndex(of: "/g90.1"))
        #expect(lines[(skipped + 1)...].contains("G90.1"), "\(lines)")
        #expect(!PostDraftReport.make(p).canSave)

        let issues = validate(wrap("G91.1\n/g90.1\nG0 X2 Y1\nG1 Z-0.1 F30\nG2 X0 Y1 I1 J1"), profile: p, units: .inch)
        #expect(issues.contains { $0.severity == .error && $0.message.contains("block-delete line") && $0.line == 6 }, "\(issues)")
        #expect(issues.contains { $0.severity == .error && $0.message.contains("G91.1 in force") && $0.line == 9 }, "\(issues)")
    }

    /// GRBL's serial interrupt acts on `?`, `~` and `!` and drops them, so `M0?1` reaches the parser as M01.
    @Test func grblRealtimeCharactersAreRefusedAndKeptOutOfComments() throws {
        for stop in ["M0?1", "M0~1", "M0!1"] {
            let p = try PostProfile.fromJSON(copy(BuiltInPosts.genericGRBLInch) { $0.toolChange = ["M5", stop] }.toJSON())
            #expect(p.postProblem != nil, "\(stop)")
            // Where the character is only unreadable text (Mach4), its line still proves no stop.
            #expect(PostDraftReport.sampleStopProblem(copy(BuiltInPosts.avidMach4Inch) { $0.toolChange = ["M5", stop] }) != nil, "\(stop)")
            #expect(!PostDraftReport.make(p).canSave, "\(stop)")
            let issues = validate(wrap("M5\n\(stop)\nM3 S18000"), profile: p, units: .inch)
            #expect(issues.contains { $0.severity == .error && $0.message.contains("real-time") && $0.line == 6 }, "\(stop): \(issues)")
        }
        let arcs = try PostProfile.fromJSON(copy(BuiltInPosts.genericGRBLInch) { $0.preamble.append("G90?.1") }.toJSON())
        #expect(!PostDraftReport.make(arcs).canSave)
        #expect(validate(wrap("(Done!)"), profile: arcs, units: .inch).contains { $0.message.contains("real-time") })

        var named = cut("Done?!~")
        named.tool.name = "Bit!"
        let job = PostJob(name: "Job?", units: .inch, job: PostFixtures.job(), toolpaths: [named])
        let grbl = try TemplatePostProcessor(profile: BuiltInPosts.genericGRBLInch).post(job)
        #expect(!grbl.contains { DialectChecks.grblRealtimeCharacters.contains($0) })
        #expect(validate(grbl, profile: BuiltInPosts.genericGRBLInch).filter { $0.severity == .error }.isEmpty)
        #expect(try TemplatePostProcessor(profile: BuiltInPosts.avidMach4Inch).post(job).contains("Done?!~"))
    }

    /// Scanned by scalar and byte: a combining mark cannot join a `)` or a `!` into one Character and hide it.
    @Test func combiningMarksAndNonASCIIBytesHideNothing() throws {
        let stop = "M0(note)\u{0301}1"
        #expect(GCodeParser.stripComments(Substring(stop), comments: .standard).code.unicodeScalars.contains("1"))
        #expect(GCodeParser.lines("G0 X1\r\u{0301}G0 X2").count == 2)

        let p = try PostProfile.fromJSON(copy(BuiltInPosts.genericGRBLInch) { $0.toolChange = ["M5", stop] }.toJSON())
        #expect(copy(BuiltInPosts.avidMach4Inch) { $0.toolChange = ["M5", stop] }.postProblem?.contains("plain ASCII") == true)
        #expect(!PostDraftReport.make(p).canSave)
        #expect(p.postProblem?.contains("plain ASCII") == true)
        let issues = validate(wrap("M5\n\(stop)\nM3 S18000"), profile: p, units: .inch)
        #expect(issues.contains { $0.severity == .error && $0.line == 6 }, "\(issues)")

        for line in ["(Done!\u{FE0F})", "(\u{26A0}\u{FE0F})"] {
            let q = try PostProfile.fromJSON(copy(BuiltInPosts.genericGRBLInch) { $0.preamble.append(line) }.toJSON())
            #expect(!PostDraftReport.make(q).canSave, "\(line)")
            #expect(validate(wrap(line), profile: BuiltInPosts.genericGRBLInch, units: .inch)
                .contains { $0.severity == .error && $0.line == 5 }, "\(line)")
        }
        #expect(validate(wrap("(Done\u{FE0F})"), profile: BuiltInPosts.genericGRBLInch, units: .inch)
            .contains { $0.message.contains("plain ASCII") })
    }

    /// Only ASCII is case-mapped, trimmed or counted as a digit: Unicode rules would read `ſ` as S, a no-break space as blank
    /// and `²` as a line number's digit.
    @Test func onlyASCIIIsUppercasedTrimmedOrADigit() {
        for text in ["\u{017F}18000 M3", "\u{0131}5"] {
            let parsed = GCodeParser.parse(text, comments: .standard)
            #expect(!parsed.garbage.isEmpty && !parsed.blocks.contains { $0.value("S") != nil || $0.value("I") != nil }, "\(text)")
        }
        for text in ["T1 M6\u{00A0}(change)", "\u{00A0}M3 S18000"] {
            #expect(GCodeParser.parse(text, comments: .standard).garbage.map(\.text) == ["\u{00A0}"], "\(text)")
        }
        let numbered = GCodeParser.parse("N\u{00B2} /M0", comments: .standard)
        #expect(numbered.blockDeleteLines.isEmpty && !numbered.garbage.isEmpty)
        #expect(GCodeParser.parse("N10 /M0", comments: .standard).blockDeleteLines == [1])

        #expect(PostProfile.dwellForm("G4 P{M\u{0131}LLISECONDS}") == nil)
        #expect(PostProfile.dwellForm("g4 p{MILLISECONDS}")?.placeholder == "MILLISECONDS")

        for profile in [BuiltInPosts.massoG3MM, BuiltInPosts.ncstudioMM] {
            let issues = validate(wrap("\u{00A0}M3 S18000\nT1 M6\u{00A0}(change)", unitsCode: "G21", safe: "5"), profile: profile,
                                  units: .millimeter)
            #expect(issues.contains { $0.message.contains("Unrecognised") && $0.line == 5 }, "\(profile.id): \(issues)")
            let p = copy(profile) { $0.spindleOn = "\u{017F}{S} M3" }
            #expect(p.postProblem?.contains("plain ASCII") == true, "\(profile.id)")
        }
    }

    /// GRBL drops control bytes and resets on 0x18 (Ctrl-X), even in a comment; a tab is only whitespace.
    @Test func grblRefusesEveryControlByteButTab() {
        let controls = (0x00...0x1F).filter { ![0x09, 0x0A, 0x0D].contains($0) } + [0x7F]
        for byte in controls {
            let c = String(Character(Unicode.Scalar(UInt8(byte))))
            for line in ["G0\(c)X1", "(abc\(c)xyz)"] {
                let issues = validate(wrap(line), profile: BuiltInPosts.genericGRBLInch, units: .inch)
                #expect(issues.contains { $0.severity == .error && $0.message.contains("plain ASCII") && $0.line == 5 },
                        "0x\(String(byte, radix: 16)) in \(line.debugDescription): \(issues)")
            }
        }
        let tab = validate(wrap("G0\tX1 (a\tb)"), profile: BuiltInPosts.genericGRBLInch, units: .inch)
        #expect(!tab.contains { $0.severity == .error }, "\(tab)")
    }
}
