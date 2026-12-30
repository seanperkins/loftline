import CADCore
import CAMCore
import Foundation

public struct GCodeIssue: Hashable, Sendable, CustomStringConvertible {
    public enum Severity: String, Hashable, Sendable { case warning, error }
    public var severity: Severity
    /// 1-based line number in the G-code, when applicable.
    public var line: Int?
    public var message: String

    public init(severity: Severity, line: Int? = nil, message: String) {
        self.severity = severity; self.line = line; self.message = message
    }

    public var description: String {
        "\(severity.rawValue)\(line.map { " line \($0)" } ?? ""): \(message)"
    }
}

/// Safety checks on toolpaths / generated G-code: travel extents, cut depth vs. material
/// bottom + spoilboard allowance, XY rapids below safe Z / inside the material, cutting with
/// the spindle off, missing feed, RPM range.
///
/// `job` is in `units` (the document's units). G-code is checked in the units it declares
/// (G20/G21, defaulting to the profile's units).
public struct GCodeValidator: Sendable {
    public var profile: PostProfile
    public var job: JobSetup
    public var units: LengthUnit

    public init(profile: PostProfile, job: JobSetup, units: LengthUnit) {
        self.profile = profile; self.job = job; self.units = units
    }

    /// The opening of the warning that the stock plus the highest Z is more than the Z travel (#119).
    public static let zEnvelopePrefix = "The stock plus the highest Z"

    /// Issues sorted errors first.
    public static func errors(in issues: [GCodeIssue]) -> [GCodeIssue] { issues.filter { $0.severity == .error } }

    // MARK: Toolpaths

    public func validate(toolpaths: [Toolpath]) -> [GCodeIssue] {
        var check = MotionChecker(profile: profile, job: job, jobUnits: units, units: units, checksTravel: false)
        var pos: Vec3?
        var previous: Toolpath?
        // Two different tools with one T number post as one tool: the controller sees no change
        // and the second geometry cuts with the first bit in the spindle.
        var byNumber: [Int: [Tool]] = [:]
        for tp in toolpaths where !byNumber[tp.tool.number, default: []].contains(where: { $0.id == tp.tool.id }) {
            byNumber[tp.tool.number, default: []].append(tp.tool)
        }
        for (number, tools) in byNumber where tools.count > 1 {
            let sameGeometry = tools.allSatisfy { $0.hasSameGeometry(as: tools[0]) }
            check.issues.add("tool-number-\(number)", sameGeometry ? .warning : .error, line: nil,
                             "T\(number) is used by \(tools.count) different tools (\(tools.map(\.name).joined(separator: ", ")))"
                                 + (sameGeometry ? "" : " with different geometry; give each tool its own number"))
        }
        for tp in toolpaths {
            if tp.moves.isEmpty {
                check.issues.add("empty-\(tp.id)", .warning, line: nil, "Toolpath '\(tp.name)' has no moves")
                continue
            }
            check.rpm(tp.spindleRPM, min: profile.minRPM, max: profile.maxRPM, line: nil)
            // Deeper than the flutes: the shank rubs the wall. An error, which the export sheets make
            // the operator accept explicitly, so a hand-edited tool or a depth typed past the flute
            // length does not reach the machine unnoticed.
            if let over = tp.cutBeyondFlute(coords: check.coords, units: units, tolerance: check.eps) {
                check.issues.add("flute-\(tp.id)", .error, line: nil, "Toolpath '\(tp.name)' \(over.description)")
            }
            // Where the post writes a tool change or an operator stop, either of which can change the bit
            // (the same stops the time estimate counts).
            if let previous, ToolpathStats.stopsBefore(tp, after: previous) { check.leaveHole() }
            previous = tp
            for move in tp.moves {
                switch move {
                case .dwell(let seconds):
                    // Posts as G4, which is not a plain move in the G-code check; the writer drops a
                    // dwell that prints as zero, so it does not forget the hole here either.
                    if profile.writesDwell(seconds: seconds) { check.leaveHole() }
                    continue
                case .rapid(let p):
                    // The post retracts before a toolpath's first rapid, so an unknown start is fine.
                    if let s = pos {
                        check.rapid(from: s, to: p, xyMove: s.xy.distance(to: p.xy) > check.eps, line: nil)
                    } else {
                        check.visit(p, line: nil)
                    }
                case .linear(let p, let feed):
                    check.feedMove(from: pos, path: [p], feed: feed, spindleOn: true, line: nil, startKnown: true)
                case .arcCW(let p, let c, let feed), .arcCCW(let p, let c, let feed):
                    let path = pos.map {
                        ArcGeometry.points(from: $0, to: p, center: c, clockwise: isCW(move), tolerance: check.eps)
                    } ?? [p]
                    check.feedMove(from: pos, path: path, feed: feed, spindleOn: true, line: nil, startKnown: true)
                }
                pos = move.target ?? pos
            }
        }
        check.finish()
        // The markers, not the kind: a merge turns an inlay or relief piece's kind into .merge but keeps its marker.
        let parts = Set(toolpaths.compactMap { $0.metadata["part"] })
        if parts.contains("female") && parts.contains("male") {
            check.issues.add("inlay-mixed-parts", .error, line: nil,
                             "Inlay pocket (female) and plug (male) are in the same program. The plug is cut in place "
                                 + "over the pocket, so cut each part on its own board and export them separately.")
        }
        let reliefSides = Set(toolpaths.compactMap { $0.metadata["side"] })
        if reliefSides.count > 1 {
            check.issues.add("relief-mixed-sides", .error, line: nil,
                             "Two-sided 3D relief: the top and bottom sides are in the same program. The bottom side "
                                 + "is cut after turning the board over, so export each side as its own file.")
        }
        return check.issues.issues
    }

    private func isCW(_ m: Move) -> Bool { if case .arcCW = m { return true } else { return false } }

    // MARK: G-code

    public func validate(gcode: String) -> [GCodeIssue] {
        let parsed = GCodeParser.parse(gcode, comments: profile.parserComments)
        var gUnits: LengthUnit?
        var check = MotionChecker(profile: profile, job: job, jobUnits: units, units: profile.units, checksTravel: true)
        var carried = IssueCollector()
        for g in parsed.garbage {
            if g.text == "/" {
                carried.add("mid-line-slash", .error, line: g.line,
                            "A '/' after the start of a line: GRBL drops it and joins the words around it (M0/1 reads as M01), "
                                + "other controllers refuse the line")
            } else if profile.parserComments == .apostrophe {
                // A controller that reads only `'` comments runs any other text as code.
                if ["(", ")", ";"].contains(g.text) {
                    carried.add("garbage-comment", .error, line: g.line,
                                "This controller reads only ' comments: '\(g.text)' would be sent to it as code")
                } else {
                    carried.add("garbage", .error, line: g.line, "Unrecognised text '\(g.text)' would be sent to the controller as code")
                }
            } else {
                carried.add("garbage", .warning, line: g.line, "Unrecognised text '\(g.text)'")
            }
        }
        for line in parsed.blockDeleteLines {
            carried.add("block-delete-\(line)", .warning, line: line,
                        "Line starts with '/' (block delete): the controller runs it whenever Block Delete is off, so it is checked as code")
        }
        // MASSO changes tools only with the spindle stopped and the T word first ("Txx M06 is correct and behaves differently
        // to M06 Txx"), and skips a block-delete line when Block Delete is on (#99 item 11).
        let masso = BuiltInPosts.family(of: profile.id).map(DialectChecks.massoIDs.contains) ?? false
        let grbl = DialectChecks.isGRBL(profile)
        if grbl {
            for (index, raw) in GCodeParser.lines(gcode).enumerated() {
                // Byte by byte, as GRBL's serial interrupt reads them: a combining mark cannot hide one inside a Character.
                if raw.utf8.contains(where: DialectChecks.grblRealtimeBytes.contains) {
                    carried.add("grbl-realtime-char", .error, line: index + 1,
                                "GRBL acts on '?', '~' and '!' as real-time commands wherever they appear, even in a comment, and "
                                    + "drops them from the line (M0?1 reads as M01)")
                }
                if raw.utf8.contains(where: { ($0 < 0x20 && $0 != 0x09) || $0 >= 0x7F }) {
                    carried.add("grbl-non-ascii", .error, line: index + 1,
                                "GRBL reads bytes from 0x80 up as real-time overrides and drops control bytes, even in a comment, "
                                    + "so the line it runs is not the line written: use plain ASCII")
                }
                let bytes = GCodeParser.stripComments(raw, comments: profile.parserComments).code.utf8.filter { $0 > 0x20 }.count
                if bytes > DialectChecks.grblLineBufferBytes {
                    carried.add("line-length", .warning, line: index + 1,
                                "Line exceeds GRBL's \(DialectChecks.grblLineBufferBytes)-byte line buffer (\(bytes) bytes of code "
                                    + "without comments and spaces): GRBL may overflow and drop the line")
                }
            }
        } else if DialectChecks.isRS274LineLengthFamily(profile) {
            for (index, raw) in GCodeParser.lines(gcode).enumerated() where raw.count > DialectChecks.rs274MaxLineLength {
                carried.add("line-length", .warning, line: index + 1,
                            "Line exceeds the \(DialectChecks.rs274MaxLineLength)-character controller line limit (\(raw.count) characters)")
            }
        }
        for line in parsed.nestedCommentLines {
            carried.add("nested-comment", .error, line: line,
                        "A '(' inside a ( … ) comment: comments do not nest, so the first ')' ends it and the rest of the line runs as code")
        }
        // Reported at most once, without a "(n more)" count, so the message matches `DialectChecks` and merges with it.
        var reportedGRBLArcPrecision = false, reportedGRBLAbsoluteArcs = false
        func reportGRBLAbsoluteArcs(line: Int) {
            guard !reportedGRBLAbsoluteArcs else { return }
            reportedGRBLAbsoluteArcs = true
            carried.add("grbl-absolute-arcs", .error, line: line, DialectChecks.grblAbsoluteArcsMessage)
        }
        let blockDeleted = Set(parsed.blockDeleteLines)
        var absoluteArcMode: Bool?
        var pendingT = false
        // The last spindle word (3, 4 or 5): MASSO wants an M5 before M6, not just a spindle never started.
        var lastSpindleWord: Double?
        var absolute = true
        var sawAbsolute = false
        var motion: Int?
        var x: Double?, y: Double?, z: Double?
        var feed: Double?
        var spindleOn = false
        var sawSpeed = false
        // The speed in force (nil until a block sets S): a known speed below the floor leaves a started spindle stopped, so a
        // cut under it is a cut with the spindle off. Unknown is not zero (ShopBot's plain M3 sets its speed at the router).
        var speed: Double?
        var sawEnd = false
        var probeCheck: ProbeSequenceChecker?
        if case .on(let p)? = profile.toolChangeProbe {
            probeCheck = ProbeSequenceChecker(probe: p, profile: profile, job: job, jobUnits: units)
        }
        /// After a probe the motion mode is unknown (GRBL's G38.2 is modal): the next axis block must name one.
        var needMotionWord = false

        var index = 0
        while index < parsed.blocks.count {
            let b = parsed.blocks[index]
            index += 1
            if var pc = probeCheck {
                let effect = pc.step(b, next: parsed.blocks[index...], spindleOn: spindleOn, motion: motion, issues: &carried)
                probeCheck = pc
                if effect.consumed > 0 {
                    index += effect.consumed - 1
                    check.leaveHole()
                    if effect.positionUnknown { x = nil; y = nil; z = nil }
                    if let p = effect.xy { x = p.x; y = p.y }
                    if let v = effect.z { z = v }
                    if effect.afterProbe { motion = nil; absolute = true; needMotionWord = true }
                    continue
                }
            }
            if needMotionWord, b.value("X") != nil || b.value("Y") != nil || b.value("Z") != nil {
                if !b.values("G").contains(where: { Self.motionG.contains($0) }) {
                    carried.add("probe-no-motion", .error, line: b.line,
                                "Axis words after a probe with no motion mode: the controller may still be probing")
                }
                needMotionWord = false
            }
            var nonMotion = false
            if sawEnd, b.value("X") != nil || b.value("Y") != nil || b.value("Z") != nil {
                carried.add("after-end", .warning, line: b.line, "Motion after the program end (M30/M2)")
            }
            for word in b.values("G") {
                // A post that writes G70/G71 (Syntec, #110) means units by them; for any other they stay unknown (a cycle on
                // Haas and Fanuc lathes).
                let g = profile.unitsCodes == .g70g71 && (word == 70 || word == 71) ? word - 50 : word
                if !Self.knownG.contains(g) {
                    carried.add("unknown-g", .warning, line: b.line,
                                "G\(NumberFormat.compact(g, maxDecimals: 1)) is not a code this validator knows")
                }
                switch g {
                case 20, 21:
                    let u: LengthUnit = g == 20 ? .inch : .millimeter
                    if u != profile.units {
                        carried.add("units-mismatch", .warning, line: b.line,
                                    "Program units \(u.abbreviation) differ from the profile's \(profile.units.abbreviation)")
                    }
                    // A program is written in one unit: a units word that changes the units already in force (a G21 in
                    // an inch post's tool change template) makes every later coordinate mean something else.
                    if let was = gUnits, u != was {
                        carried.add("units-change", .error, line: b.line,
                                    "G\(NumberFormat.compact(word, maxDecimals: 1)) switches the program from \(was.abbreviation) to "
                                        + "\(u.abbreviation) mid-program: every later coordinate would be read in \(u.abbreviation). "
                                        + "Remove it from the post's templates.")
                    }
                    if u != (gUnits ?? profile.units) {
                        // Restart the checker in the new units, keeping what it found so far.
                        let old = check
                        let f = (gUnits ?? profile.units).factor(to: u)
                        x = x.map { $0 * f }; y = y.map { $0 * f }; z = z.map { $0 * f }
                        feed = feed.map { $0 * f }
                        check = MotionChecker(profile: profile, job: job, jobUnits: units, units: u, checksTravel: true)
                        check.issues = old.issues
                        check.carryExtents(from: old, scale: f)
                    }
                    gUnits = u
                case 90: absolute = true; sawAbsolute = true
                case 90.1, 91.1:
                    if g == 90.1, grbl { reportGRBLAbsoluteArcs(line: b.line) }
                    if blockDeleted.contains(b.line) {
                        carried.add("arc-centre-mode-block-delete", .error, line: b.line,
                                    "G90.1/G91.1 on a block-delete line: the arc centre mode would depend on the Block Delete switch")
                    } else {
                        absoluteArcMode = g == 90.1
                    }
                case 91:
                    absolute = false
                    carried.add("incremental", .warning, line: b.line, "Incremental positioning (G91) in program")
                case _ where Self.motionG.contains(g): motion = Int(g)
                case 4: nonMotion = true
                case 31, 38.2:
                    // A probe: it stops where the probe touches, so its target is not a position.
                    nonMotion = true
                    motion = nil
                case 92.1 where probeCheck != nil:
                    break   // the probed tool change clears any G92 offset before the spot (spec §4 step 1)
                case 10, 53, 92, 92.1, 92.2:
                    // The controller now interprets every later coordinate in a frame this
                    // validator cannot see, so the depth checks below say nothing about it.
                    nonMotion = true
                    carried.add("coordinate-shift", .warning, line: b.line,
                                "G\(NumberFormat.compact(g, maxDecimals: 1)) changes the coordinate system; depth and travel checks no longer apply")
                default: break
                }
            }
            var stop: Int?
            // The remembered hole survives only plain moves: a block of nothing but motion-mode, axis,
            // arc, feed and line-number words. Any other G code may have moved the tool or changed what
            // the coordinates mean, a stop, M6 or T word may mean the bit changed, and a letter this
            // validator does not model is not vouched for. One rule that fails closed (an unlisted word
            // costs a warning, never a missed one), applied before the block's motion, because a frame
            // change or tool word applies to it, and again after, because a controller moves before it
            // stops.
            let plainMove = b.words.allSatisfy { Self.plainMoveLetters.contains($0.letter) }
                && b.values("G").allSatisfy { Self.motionG.contains($0) }
            if !plainMove { check.leaveHole() }
            defer { if !plainMove { check.leaveHole() } }
            if masso, blockDeleted.contains(b.line),
               b.words.contains(where: { $0.letter == "T" || ($0.letter == "M" && ($0.value == 5 || $0.value == 6)) }) {
                carried.add("masso-block-delete", .error, line: b.line,
                            "MASSO skips a block-delete line when Block Delete is on: take the / off the tool change.")
            }
            for m in b.values("M") {
                if !Self.knownM.contains(m) {
                    carried.add("unknown-m", .warning, line: b.line,
                                "M\(NumberFormat.compact(m, maxDecimals: 0)) is not a code this validator knows")
                }
                switch m {
                case 3, 4: spindleOn = true; lastSpindleWord = m
                case 5: spindleOn = false; lastSpindleWord = m
                case 0, 1:
                    stop = Int(m)
                    if m == 1, !profile.honoursOptionalStop {
                        carried.add("optional-stop-unsupported", .error, line: b.line,
                                    DialectChecks.unsupportedOptionalStopMessage(for: profile))
                    }
                case 6:
                    if masso {
                        if lastSpindleWord != 5 {
                            carried.add("masso-toolchange-spindle-on", .error, line: b.line,
                                        "MASSO needs the spindle stopped (M5) before M6.")
                        }
                        let m6 = b.words.firstIndex { $0.letter == "M" && $0.value == 6 } ?? b.words.endIndex
                        if !pendingT, !b.words[..<m6].contains(where: { $0.letter == "T" }) {
                            carried.add("masso-toolchange-order", .error, line: b.line,
                                        "MASSO reads the tool number before M6 (T5 M6), not after it (M6 T5): write T{T} M6.")
                        }
                        pendingT = false
                    } else if spindleOn {
                        carried.add("toolchange-spindle-on", .warning, line: b.line,
                                    "Tool change (M6) with the spindle running; stop it (M5) first")
                    }
                case 2, 30:
                    sawEnd = true
                    if spindleOn {
                        carried.add("end-spindle-on", .warning, line: b.line,
                                    "Program ends with the spindle running (no M5 before M30/M2)")
                    }
                default: break
                }
            }
            // A T on a line of its own selects the tool the next M6 changes to.
            if b.value("T") != nil, !b.has("M", 6) { pendingT = true }
            if let s = b.value("S") { sawSpeed = sawSpeed || s > 0; speed = s }
            if (b.has("M", 3) || b.has("M", 4)), !sawSpeed, b.value("S") == nil {
                carried.add("spindle-no-speed", .warning, line: b.line, "Spindle started (M3/M4) with no speed (S) set")
            }
            let starts = b.has("M", 3) || b.has("M", 4)
            if let s = b.value("S"), s > 0 || starts {
                check.rpm(s, min: profile.minRPM, max: profile.maxRPM, line: b.line)
            } else if starts, let s = speed, !(s >= PostProfile.minSpindleRPM) {
                // M3 alone starts at the speed an earlier block set; only the floor is checked again (a range error was
                // reported where that S was written).
                check.rpm(s, min: profile.minRPM, max: profile.maxRPM, line: b.line)
            }
            if let f = b.value("F") { feed = f }
            let spindleRunning = spindleOn && (speed.map { $0 >= PostProfile.minSpindleRPM } ?? true)

            let bx = b.value("X"), by = b.value("Y"), bz = b.value("Z")
            // G28/G30 with axis words first rapid to that point in work coordinates (then the named axes go on to the
            // stored position, which this validator cannot see): checked as a G0 to it, without changing the modal
            // motion; the named axes are unknown afterwards (#129). Without axis words they are not motion here.
            let reference = b.values("G").contains { $0 == 28 || $0 == 30 }
            if reference, bx != nil || by != nil || bz != nil,
               b.values("G").filter({ [0, 1, 2, 3, 28, 30].contains($0) }).count > 1 {
                carried.add("reference-and-motion", .error, line: b.line,
                            "G28/G30 and a motion code on one block: which move the controller makes is ambiguous")
            }
            if !nonMotion, (motion == 2 || motion == 3), grbl, !reportedGRBLArcPrecision,
               bx != nil || by != nil || bz != nil || b.value("I") != nil || b.value("J") != nil || b.value("R") != nil,
               let message = DialectChecks.grblArcPrecisionMessage(for: profile, requireArcOutputEnabled: false) {
                reportedGRBLArcPrecision = true
                carried.add("grbl-arc-precision", .warning, line: b.line, message)
            }
            if !nonMotion, motion == 2 || motion == 3, b.value("I") != nil || b.value("J") != nil {
                let absoluteCentres = absoluteArcMode ?? (profile.arcOutput == .absoluteIJ)
                if grbl, absoluteCentres { reportGRBLAbsoluteArcs(line: b.line) }
                if let mode = absoluteArcMode, profile.arcOutput != .linearize, mode != (profile.arcOutput == .absoluteIJ) {
                    carried.add("arc-centre-mode", .error, line: b.line, mode
                        ? "Arc I/J read as absolute centres (G90.1 in force) but the post writes them incremental"
                        : "Arc I/J read as incremental (G91.1 in force) but the post writes absolute centres")
                }
            }
            if !nonMotion, bx != nil || by != nil || bz != nil {
                if let m = reference ? 0 : motion {
                    // The program's coordinates are absolute; a template's G91 makes the controller add them up instead.
                    // A G28/G30 is the footer's own move home ("G91 G28 Z0"), not the program's coordinates.
                    if !absolute, !reference {
                        carried.add("incremental-motion", .error, line: b.line,
                                    "Motion in incremental distance mode (G91): the program's coordinates are absolute, so the "
                                        + "machine would add them up. Remove the G91 from the post, or follow it with G90.")
                    }
                    if !sawAbsolute, absolute {
                        sawAbsolute = true   // report once
                        carried.add("no-absolute", .warning, line: b.line,
                                    "Motion before G90: the controller's last distance mode (possibly G91) applies")
                    }
                    func resolve(_ v: Double?, _ cur: Double?) -> Double? {
                        guard let v else { return cur }
                        return absolute ? v : (cur ?? 0) + v
                    }
                    let tx = resolve(bx, x), ty = resolve(by, y), tz = resolve(bz, z)
                    let xyKnown = x != nil && y != nil
                    let start: Vec3? = z.map { Vec3(x ?? tx ?? 0, y ?? ty ?? 0, $0) }
                    let target = Vec3(tx ?? 0, ty ?? 0, tz ?? z ?? check.safeZ)

                    switch m {
                    case 0:
                        let xyMove = (bx != nil || by != nil)
                            && (!xyKnown || Vec2(x ?? 0, y ?? 0).distance(to: target.xy) > check.eps)
                        check.rapid(from: start, to: target, xyMove: xyMove, line: b.line)
                    case 1:
                        check.feedMove(from: start, path: [target], feed: feed, spindleOn: spindleRunning, line: b.line,
                                       startKnown: xyKnown)
                    default:
                        var path = [target]
                        if let s = start, xyKnown {
                            let i = b.value("I"), j = b.value("J")
                            if i == nil && j == nil {
                                if let r = b.value("R") {
                                    // An R arc is checked along its sweep, like an I/J one (#120).
                                    if let c = GCodeReader.rArcCentre(from: s.xy, to: target.xy, radius: r, clockwise: m == 2) {
                                        path = ArcGeometry.points(from: s, to: target, center: c, clockwise: m == 2,
                                                                  tolerance: check.eps)
                                    } else {
                                        check.issues.add("arc-r-unreachable", .error, line: b.line,
                                                         "R arc cannot reach its end point (R\(NumberFormat.compact(r, maxDecimals: 4)))")
                                    }
                                } else {
                                    check.issues.add("arc-no-centre", .error, line: b.line, "Arc without I/J or R")
                                }
                            } else {
                                let c = (absoluteArcMode ?? (profile.arcOutput == .absoluteIJ))
                                    ? Vec2(i ?? s.x, j ?? s.y)
                                    : Vec2(s.x + (i ?? 0), s.y + (j ?? 0))
                                let r0 = s.xy.distance(to: c), r1 = target.xy.distance(to: c)
                                if abs(r0 - r1) > check.eps * 2 {
                                    check.issues.add("arc-radius", .error, line: b.line,
                                                     "Arc start/end radii differ (\(NumberFormat.compact(r0, maxDecimals: 4)) vs \(NumberFormat.compact(r1, maxDecimals: 4)))")
                                }
                                path = ArcGeometry.points(from: s, to: target, center: c, clockwise: m == 2,
                                                          tolerance: check.eps)
                            }
                        }
                        check.feedMove(from: start, path: path, feed: feed, spindleOn: spindleRunning, line: b.line,
                                       startKnown: xyKnown)
                    }
                    x = tx ?? x; y = ty ?? y; z = tz ?? z
                    // The named axes then go on to the stored position, which this validator cannot see.
                    if reference {
                        if bx != nil { x = nil }
                        if by != nil { y = nil }
                        if bz != nil { z = nil }
                    }
                } else {
                    carried.add("no-motion-mode", .warning, line: b.line, "Axis words without a motion mode (G0/G1/G2/G3)")
                }
            }

            // A controller runs a block's spindle word and its motion before it stops, whatever the
            // word order (LinuxCNC's order of execution; Mach follows it), so the stop is judged on
            // the state at the end of the block. An unknown Z (nothing moved yet) is not a problem;
            // a custom post's pause template might be.
            if let stop {
                if spindleOn {
                    carried.add("stop-spindle-on", .warning, line: b.line,
                                "Program stops (M\(stop)) with the spindle running")
                }
                if let z, z < check.safeZ - check.eps {
                    carried.add("stop-below-safe-z", .warning, line: b.line,
                                "Program stops (M\(stop)) with the tool below safe Z")
                }
            }
        }
        check.finish()

        if gUnits == nil {
            let words = profile.unitsCodes == .g70g71 ? "G70/G71" : "G20/G21"
            carried.add("no-units", .warning, line: nil, "Program never sets units (\(words))")
        }
        if !sawEnd {
            carried.add("no-end", .warning, line: nil, "Program does not end with M30/M2")
        }
        var all = check.issues
        all.merge(carried)
        return all.issues
    }

    /// G-codes the checker understands or knowingly ignores. Anything else is reported, because
    /// a word the validator does not model is a word it cannot vouch for.
    static let knownG: Set<Double> = [0, 1, 2, 3, 4, 10, 17, 18, 19, 20, 21, 28, 30, 31, 38.2, 40, 41, 42, 43, 49, 53, 54, 55, 56,
                                      57, 58, 59, 61, 64, 80, 81, 82, 83, 90, 90.1, 91, 91.1, 92, 92.1, 92.2, 93, 94, 98, 99]
    static let knownM: Set<Double> = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 30]
    /// The motion modes: the only G words a block may carry and still be a plain move.
    static let motionG: Set<Double> = [0, 1, 2, 3]
    /// The word letters a plain move is made of: G, axes, arc centre and radius, feed, line number.
    static let plainMoveLetters: Set<Character> = ["G", "X", "Y", "Z", "I", "J", "K", "R", "F", "N"]
}
