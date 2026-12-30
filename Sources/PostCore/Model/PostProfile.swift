import CADCore
import Foundation

/// Data-driven post-processor definition (serialisable to JSON) so new machines can be added
/// without code. Template placeholders:
///   {T} tool number, {TOOL_NAME}, {S} spindle RPM, {SECONDS} dwell (the dwell template may use {MILLISECONDS} instead),
///   {SAFE_Z}, {HOME_X}, {HOME_Y},
///   {HOME_Z}, {JOB_NAME}, {POST_NAME}, {POST_VERSION}
/// Numeric placeholders are formatted with `decimals`.
public struct PostProfile: Codable, Hashable, Identifiable, Sendable {
    /// How a comment is written: `( … )`, `;` to the end of the line, or `'` to the end of the line (NcStudio, #109).
    public enum CommentStyle: String, Codable, Sendable {
        case parentheses, semicolon, apostrophe

        /// A message the controller shows while it waits at the next stop: a parenthesised MSG comment (Mach3/4 and LinuxCNC
        /// display it; GRBL senders echo the comment when they stop), or a plain comment in a post that writes `;` or `'`.
        public func message(_ text: String) -> String {
            switch self {
            case .parentheses: return "(MSG, \(text))"
            case .semicolon: return "; \(text)"
            case .apostrophe: return "' \(text)"
            }
        }
    }
    /// The units words a controller reads. nil is G20/G21; Syntec's 900M reads G70/G71 instead (#110). One case only, so no
    /// file can spell out the default and a built-in recognised by value never drifts.
    public enum UnitsCodes: String, Codable, Sendable { case g70g71 }
    /// The line endings of a program file (#99 item 4). nil is LF; MASSO's own post writes CRLF. One case only, like
    /// `UnitsCodes`. Applied to the bytes written to disk: the program text stays LF in memory.
    public enum LineEnding: String, Codable, Sendable {
        case crlf

        /// `program` (LF only) with a CR before every LF.
        public func apply(_ program: String) -> String {
            var out: [UInt8] = []
            out.reserveCapacity(program.utf8.count + program.utf8.count / 16)
            for b in program.utf8 {
                if b == 10 { out.append(13) }
                out.append(b)
            }
            return String(decoding: out, as: UTF8.self)
        }
    }
    /// One case only, like `UnitsCodes` and `LineEnding`: nil emits body comments, so no file can spell out the default.
    public enum BodyComments: String, Codable, Sendable { case omit }
    public enum ArcOutput: String, Codable, Sendable {
        /// G2/G3 with I J relative to the arc start (Mach default, GRBL).
        case incrementalIJ
        /// G2/G3 with absolute I J centre.
        case absoluteIJ
        /// No arcs: linearize with `arcTolerance`.
        case linearize
    }

    public var id: String
    public var name: String
    public var version: String
    public var fileExtension: String
    /// Output units; toolpaths are scaled from document units if different.
    public var units: LengthUnit
    public var commentStyle: CommentStyle
    public var lineNumbers: Bool
    /// Coordinate decimals (4 for inch, 3 for mm is typical).
    public var decimals: Int
    public var feedDecimals: Int
    /// Emit the header comment block (job, tools, material, Z zero, post version).
    public var headerComments: Bool
    /// Modal setup after the units code (G20/G21 is emitted automatically before these).
    public var preamble: [String]
    /// Lines emitted at every tool change (including the first tool).
    public var toolChange: [String]
    /// When true, `toolLengthOffset` is emitted after the tool change.
    public var useToolLengthOffset: Bool
    public var toolLengthOffset: String
    public var spindleOn: String
    /// Dwell after spindle start, seconds (0 = none).
    public var spindleDwellSeconds: Double
    public var dwell: String
    public var spindleOff: String
    public var minRPM: Double
    public var maxRPM: Double
    public var rapid: String
    public var linear: String
    public var arcCW: String
    public var arcCCW: String
    public var arcOutput: ArcOutput
    /// Chordal tolerance for linearized arcs, in output units.
    public var arcTolerance: Double
    /// Allow helical arcs (Z change during G2/G3); otherwise helices are linearized.
    public var helicalArcs: Bool
    /// Omit repeated G-words/feeds when unchanged.
    public var modal: Bool
    public var footer: [String]
    public var limits: MachineLimits
    /// Rapid traverse speed in output units per minute (for time estimates).
    public var rapidRate: Double
    public var maxFeed: Double
    /// Lines emitted for an operator pause (see `PauseStep`), after the post lifts to safe Z. Placeholders:
    /// {MESSAGE} (the pause's text, comment-safe) and {STOP} (M0, or M1 for an optional stop).
    /// nil = `defaultPause`, which stops the spindle first. Optional so older saved posts still load.
    public var pause: [String]?
    /// The controller this post's program runs on, declared by the post's owner (nil = not declared). Touch-plate tool changes
    /// need it: the probe sequence is written in code for that controller. Built-in posts leave it nil and are recognised by
    /// value (`BuiltInPosts.probeController(for:)`), so their bytes do not change.
    public var controller: ToolChangeProbe.Controller?
    /// Lines written before anything else, never numbered: a program wrapper (`%`, an O number) that a Fanuc-style controller
    /// wants first (#99 item 2). nil = none; an empty list is read as nil (`normalized`).
    public var prelude: [String]?
    /// The units words (nil = G20/G21).
    public var unitsCodes: UnitsCodes?
    /// nil = LF.
    public var lineEnding: LineEnding?
    public var bodyComments: BodyComments?
    /// The highest version of a post's JSON layout this LoftLine reads. A project or file whose copy has a higher version is
    /// refused, never read with fields or placeholders dropped. Raise it when a reader that drops a new field or placeholder
    /// could post different G-code (`controller` does not: without it a post cannot probe), and say in
    /// `requiredSchemaVersion` which content needs it. 2: `{MILLISECONDS}` in the dwell template. 3: `prelude`, `unitsCodes`,
    /// `{DECIMAL_SECONDS}` or `{APPROACH_Z}`. 4: the `apostrophe` comment style (an older LoftLine cannot decode it). 5: CRLF
    /// line endings (an older LoftLine would write LF). 6: `bodyComments = .omit` (an older LoftLine would still write body
    /// comments).
    public static let currentSchemaVersion = 6
    /// Always 1 in memory: a post is written with `requiredSchemaVersion` (`toJSON`, `snapshot`) and read back as 1, so the
    /// version never takes part in value equality (`BuiltInPosts.probeController` recognises a built-in by value).
    @SchemaVersion public var schemaVersion: Int = 1
    /// The machine's park-and-probe tool change, set by `MachineDefinition.applied(to:)` when the post is used. Never read
    /// from or written to a file, so a post file or a project copy cannot switch probing on.
    @NeverCoded public var toolChangeProbe: ProbeSetting? = nil

    public init(id: String, name: String, version: String = "1.0", fileExtension: String = "tap",
                units: LengthUnit, commentStyle: CommentStyle = .parentheses, lineNumbers: Bool = false,
                decimals: Int, feedDecimals: Int = 1, headerComments: Bool = true,
                preamble: [String], toolChange: [String], useToolLengthOffset: Bool = false,
                toolLengthOffset: String = "G43 H{T}", spindleOn: String = "M3 S{S}",
                spindleDwellSeconds: Double = 3, dwell: String = "G4 P{SECONDS}", spindleOff: String = "M5",
                minRPM: Double, maxRPM: Double, rapid: String = "G0", linear: String = "G1",
                arcCW: String = "G2", arcCCW: String = "G3", arcOutput: ArcOutput = .incrementalIJ,
                arcTolerance: Double, helicalArcs: Bool = true, modal: Bool = true, footer: [String],
                limits: MachineLimits, rapidRate: Double, maxFeed: Double, pause: [String]? = nil,
                lineEnding: LineEnding? = nil, bodyComments: BodyComments? = nil) {
        self.id = id; self.name = name; self.version = version; self.fileExtension = fileExtension
        self.units = units; self.commentStyle = commentStyle; self.lineNumbers = lineNumbers
        self.decimals = decimals; self.feedDecimals = feedDecimals; self.headerComments = headerComments
        self.preamble = preamble; self.toolChange = toolChange; self.useToolLengthOffset = useToolLengthOffset
        self.toolLengthOffset = toolLengthOffset; self.spindleOn = spindleOn
        self.spindleDwellSeconds = spindleDwellSeconds; self.dwell = dwell; self.spindleOff = spindleOff
        self.minRPM = minRPM; self.maxRPM = maxRPM; self.rapid = rapid; self.linear = linear
        self.arcCW = arcCW; self.arcCCW = arcCCW; self.arcOutput = arcOutput; self.arcTolerance = arcTolerance
        self.helicalArcs = helicalArcs; self.modal = modal; self.footer = footer; self.limits = limits
        self.rapidRate = rapidRate; self.maxFeed = maxFeed; self.pause = pause; self.lineEnding = lineEnding
        self.bodyComments = bodyComments
    }

    /// Spindle off, the message where the controller shows it (`CommentStyle.message`), then the stop.
    public static func defaultPause(for style: CommentStyle) -> [String] {
        ["M5", style.message("{MESSAGE}"), "{STOP}"]
    }

    /// The post as every reader takes it: an empty pause list means the default pause. An empty template would post no stop at
    /// all, so a file or a project copy that holds one is read this way wherever a post is read (the posts folder, an import,
    /// a project's copy).
    public var normalized: PostProfile {
        var p = self
        if p.pause?.isEmpty == true { p.pause = nil }
        if p.prelude?.isEmpty == true { p.prelude = nil }
        return p
    }

    /// The pause template in effect.
    public var pauseLines: [String] { pause ?? Self.defaultPause(for: commentStyle) }

    public var emitsBodyComments: Bool { bodyComments != .omit }

    /// Whether the controller can stop at M1 (an Optional Stop switch); where it cannot, an optional stop writes M0 and is
    /// described as a stop that always happens. A post declaring GRBL writes M0 (GRBL ignores M1, #115); a built-in family
    /// writes M1 only if it is in `BuiltInPosts.optionalStopIDs`, so an edited or duplicated copy keeps its controller's rule;
    /// a post of the owner's own honours the switch.
    public var honoursOptionalStop: Bool {
        if controller == .grbl { return false }
        if let family = BuiltInPosts.family(of: id) { return BuiltInPosts.optionalStopIDs.contains(family) }
        return true
    }

    /// The comments this post's controller reads, for every parse of its templates or its programs.
    public var parserComments: GCodeParser.Comments { commentStyle == .apostrophe ? .apostrophe : .standard }

    /// "G20" or "G21".
    public var unitsCode: String {
        switch unitsCodes {
        case .g70g71: return units == .inch ? "G70" : "G71"
        case nil: return units == .inch ? "G20" : "G21"
        }
    }

    /// Parentheses become brackets in every style: they cannot nest in `( … )`, and one anywhere locks up some senders (Carbide
    /// Motion, #105). In a `'` comment, which runs to the end of the line, a `'` is plain text.
    public func comment(_ text: String) -> String {
        let clean = commentText(text)
        switch commentStyle {
        case .parentheses: return "( \(clean) )"
        case .semicolon: return "; " + clean
        case .apostrophe: return "' " + clean
        }
    }

    /// Text for inside a comment: plain ASCII, brackets for parentheses, and on GRBL a space for `?`, `~` and `!`, which GRBL
    /// acts on as real-time commands wherever they appear in a line.
    func commentText(_ text: String) -> String {
        let clean = TemplateRenderer.commentSafe(text)
        guard DialectChecks.isGRBL(self) else { return clean }
        return String(clean.map { DialectChecks.grblRealtimeCharacters.contains($0) ? " " : $0 })
    }

    /// Controllers vary in how they treat non-ASCII bytes; keep comments plain ASCII. Control
    /// characters (a newline inside a tool or job name would start a new, uncommented block)
    /// become spaces.
    public static func asciiOnly(_ text: String) -> String {
        let replaced = text.replacingOccurrences(of: "°", with: " deg")
            .replacingOccurrences(of: "–", with: "-").replacingOccurrences(of: "—", with: "-")
            .replacingOccurrences(of: "“", with: "\"").replacingOccurrences(of: "”", with: "\"")
            .replacingOccurrences(of: "‘", with: "'").replacingOccurrences(of: "’", with: "'")
        let stripped = replaced.applyingTransform(.stripDiacritics, reverse: false) ?? replaced
        // A line break or other control character would end the comment and start a new G-code line.
        let plain = stripped.unicodeScalars.filter { $0.isASCII }.map { s -> Character in
            s.value < 0x20 || s.value == 0x7F ? " " : Character(s)
        }
        return String(plain)
    }

    public func toJSON() throws -> Data {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try enc.encode(stamped)
    }

    /// The oldest layout version that can read this post without posting different G-code: 6 for `bodyComments = .omit`,
    /// 5 for CRLF line endings, 4 for `'` comments (whatever else it holds), 3 for a program wrapper, G70/G71,
    /// `{DECIMAL_SECONDS}` or `{APPROACH_Z}` (an older LoftLine drops the field or prints the placeholder), 2 for a dwell in
    /// milliseconds (it leaves `{MILLISECONDS}` in the text), else 1, which every LoftLine since `schemaVersion` reads.
    public var requiredSchemaVersion: Int {
        if bodyComments == .omit { return 6 }
        if lineEnding == .crlf { return 5 }
        if commentStyle == .apostrophe { return 4 }
        let templates = (prelude ?? []) + preamble + toolChange + [toolLengthOffset, spindleOn, dwell] + footer + (pause ?? [])
        if prelude?.isEmpty == false || unitsCodes != nil
            || templates.contains(where: { $0.contains("{DECIMAL_SECONDS}") || $0.contains("{APPROACH_Z}") }) {
            return 3
        }
        return dwell.contains("{MILLISECONDS}") ? 2 : 1
    }

    /// This post as it is written: its version is what its content needs, not what it was read with.
    private var stamped: PostProfile {
        var p = self
        p.schemaVersion = requiredSchemaVersion
        return p
    }

    /// A post as it is read: the version has done its job (refusing a newer file) and is reset, so it never takes part in
    /// value equality.
    private var unstamped: PostProfile {
        var p = self
        p.schemaVersion = 1
        return p
    }

    /// Throws `SnapshotError.newerSchema` for a file from a newer LoftLine, so a store skips it instead of loading it
    /// with the fields this version does not know dropped.
    public static func fromJSON(_ data: Data) throws -> PostProfile {
        try SnapshotDecoding.decode(PostProfile.self, from: data, supported: currentSchemaVersion).checkingBounds().unstamped
    }

    /// A post read back from the copy a project carries (`snapshot()`); refused when newer or unreadable.
    public init(snapshot: JSONValue) throws {
        self = try SnapshotDecoding.decode(PostProfile.self, from: snapshot, supported: Self.currentSchemaVersion).checkingBounds()
            .unstamped
    }

    public func snapshot() throws -> JSONValue { try JSONValue(encoding: stamped) }

    /// A post is data from anywhere (a project from someone else, a file in the posts folder): the number of decimals it
    /// asks for is what every coordinate is formatted with, so an absurd one would exhaust memory at export. 0 to 12 covers
    /// every controller. The spin-up dwell is bounded too, so `{MILLISECONDS}` always prints a number.
    func checkingBounds() throws -> PostProfile {
        for (name, value) in [("decimals", decimals), ("feedDecimals", feedDecimals)] where !(0...12).contains(value) {
            throw SnapshotError.malformed("\(name) must be 0 to 12 (found \(value))")
        }
        guard (0...Self.maxDwellSeconds).contains(spindleDwellSeconds) else {
            throw SnapshotError.malformed("the spindle dwell must be 0 to \(Int(Self.maxDwellSeconds)) s (found \(spindleDwellSeconds))")
        }
        return self
    }

    /// The longest dwell a program may hold (spin-up or toolpath): an hour. Beyond it `{MILLISECONDS}` could print `INF`.
    public static let maxDwellSeconds = 3600.0

    /// The lowest spindle speed a program may run. `S` is written with no decimals and `%.0f` rounds half to even, so 0.5 and
    /// less print as `S0`, which GRBL, Buildbotics and the other RPM controllers read as a stopped spindle (#99 item 10); the
    /// floor is 1, not just above 0.5, since a speed below 1 RPM is no real speed. Judge it as `!(rpm >= minSpindleRPM)` so NaN
    /// fails too.
    public static let minSpindleRPM = 1.0

    /// The dwell template's values: `{SECONDS}` (3 s → `3`), `{MILLISECONDS}` (3 s → `3000`; whole, `%.0f`), for a
    /// controller whose `G4 P` is milliseconds (MASSO, NcStudio, UCCNC by default; #99 item 1), and `{DECIMAL_SECONDS}` (3 s →
    /// `3.000`, always a dot), for Syntec's `G4 X`, the one dwell word its manual does not leave to a machine setting (#110).
    public func dwellValues(seconds: Double) -> [String: String] {
        ["SECONDS": NumberFormat.compact(seconds), "MILLISECONDS": NumberFormat.fixed(seconds * 1000, decimals: 0),
         "DECIMAL_SECONDS": NumberFormat.fixed(seconds, decimals: 3)]
    }

    /// Whether a dwell of `seconds` is written: it must be positive and print as a non-zero number in the dwell template (below
    /// 0.0005 s every placeholder prints zero, which Syntec's X does not accept). The writer and the validator's toolpath check
    /// both ask this, so a dwell the program leaves out is never counted as one.
    public func writesDwell(seconds: Double) -> Bool {
        guard seconds > 0 else { return false }
        return dwellValues(seconds: seconds).filter { dwell.contains("{\($0.key)}") }.allSatisfy { (Double($0.value) ?? 1) != 0 }
    }

    /// One line per template line, printable text only: a line break inside one (a post read from JSON never passes the editor)
    /// would be counted as two lines by the parser and as one by the stop check, and would break the file's line endings; a tab,
    /// another control character or a non-ASCII one is read differently by different controllers. Checked before the dwell, so a
    /// broken dwell template is refused for it.
    public var lineBreakProblem: String? {
        let scalars = templateLines.flatMap(\.unicodeScalars)
        if scalars.contains(where: { $0 == "\r" || $0 == "\n" }) {
            return "A template line contains a line break: put each line on its own line."
        }
        if scalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) {
            return "A template line contains a tab or another control character: use spaces."
        }
        if scalars.contains(where: { !$0.isASCII }) {
            return "A template line contains a character outside plain ASCII, which controllers read differently: use plain ASCII."
        }
        return nil
    }

    private var templateLines: [String] {
        (prelude ?? []) + preamble + toolChange + [toolLengthOffset, spindleOn, dwell, spindleOff, rapid, linear, arcCW, arcCCW]
            + footer + (pause ?? [])
    }

    /// Why this post would write what its controller misreads, or nil. Checked by the builder like `dwellProblem`, so a copy
    /// read from a file, which never passes the editor, is covered. For every post:
    /// - an apostrophe post declares no controller for touch-plate probing (Mach4 and GRBL are not documented to read `'`).
    /// For a built-in family:
    /// - a family keeps its built-in's units words (a Syntec copy writing G20/G21 would be 25.4 times off on a 900M);
    /// - a family keeps `'` comments if its built-in writes them, and does not take them up if it does not;
    /// - ShopBot runs only the first G word on a line (`BuiltInPosts.oneGWordIDs`);
    /// - a Syntec, Haas or NcStudio tool length line (`BuiltInPosts.approachToolLengthIDs`) is `G43`, `H{T}` and
    ///   `Z{APPROACH_Z}`: it runs at the tool change's unknown X Y, before the climb to the approach height, and without G43 H
    ///   the new tool's length is not applied;
    /// - NcStudio (`BuiltInPosts.ncstudioIDs`) stays in millimeters (it reads F in mm/min) with arcs as lines (its I/J mode is a
    ///   controller setting).
    public var postProblem: String? {
        if let lineBreakProblem { return lineBreakProblem }
        if DialectChecks.isGRBL(self), templateLines.contains(where: { $0.utf8.contains(where: DialectChecks.grblRealtimeBytes.contains) }) {
            return "GRBL acts on '?', '~' and '!' as real-time commands, even in a comment: write template lines without them."
        }
        if templateLines.contains(where: { !GCodeParser.parse($0, comments: parserComments).nestedCommentLines.isEmpty }) {
            return "A template line has a \"(\" inside a ( … ) comment: comments do not nest, so the first \")\" ends it and the "
                + "rest of the line runs as code."
        }
        if commentStyle == .apostrophe, controller != nil {
            return "A post that writes ' comments cannot declare a controller for touch-plate tool changes: Mach4 and GRBL are "
                + "not documented to read them."
        }
        guard let family = BuiltInPosts.family(of: id), let builtIn = BuiltInPosts.profile(id: family) else { return nil }
        if (commentStyle == .apostrophe) != (builtIn.commentStyle == .apostrophe) {
            return builtIn.commentStyle == .apostrophe
                ? "This controller reads only ' comments: keep the comment style ' …."
                : "This controller is not documented to read ' comments: keep the comment style ( … ) or ; …."
        }
        if unitsCodes != builtIn.unitsCodes {
            return builtIn.unitsCodes == .g70g71
                ? "This controller reads G70/G71 for units (its manual lists no G20/G21): keep the units words G70/G71."
                : "This controller reads G20/G21 for units: keep the units words G20/G21."
        }
        if BuiltInPosts.oneGWordIDs.contains(family) {
            let lines = (prelude ?? []) + preamble + toolChange + (useToolLengthOffset ? [toolLengthOffset] : [])
                + [spindleOn, dwell] + footer + pauseLines
            if lines.contains(where: { GCodeParser.parse($0, comments: parserComments).blocks.contains { $0.values("G").count > 1 } }) {
                return "ShopBot runs only the first G word on a line: write one G word per line."
            }
        }
        if BuiltInPosts.ncstudioIDs.contains(family) {
            if units != .millimeter { return "NcStudio reads F in mm/min whatever G20 says: keep the post in millimeters." }
            if arcOutput != .linearize {
                return "NcStudio's I/J mode is a controller setting the program cannot set: keep arcs as lines."
            }
        }
        if useToolLengthOffset, BuiltInPosts.approachToolLengthIDs.contains(family) {
            let words = Set(toolLengthOffset.uppercased().split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init))
            if !words.isSuperset(of: ["G43", "H{T}", "Z{APPROACH_Z}"]) {
                return "The tool length line must be G0 G43 Z{APPROACH_Z} H{T}: it runs at the tool change's unknown X Y, before "
                    + "the climb to the approach height, and without G43 H the new tool's length is not applied."
            }
        }
        return nil
    }

    /// The dwell word and placeholder a dwell template writes (`G4 P{SECONDS}` → `P`, `SECONDS`), case, spacing and leading
    /// zeros ignored, either order; nil when it is not a G4 and one placeholder word.
    public static func dwellForm(_ template: String) -> (letter: Character, placeholder: String)? {
        let words = GCodeParser.asciiUppercased(template).split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        guard words.count == 2, let g = words.firstIndex(where: { $0.range(of: #"^G0*4$"#, options: .regularExpression) != nil })
        else { return nil }
        let word = words[1 - g]
        guard let m = word.range(of: #"^[A-Z]\{(SECONDS|MILLISECONDS|DECIMAL_SECONDS)\}$"#, options: .regularExpression) else {
            return nil
        }
        return (word.first!, String(word[word.index(word.startIndex, offsetBy: 2)..<word.index(before: m.upperBound)]))
    }

    /// Why this post would write user text (a tool, job, post or pause name) where its controller reads code, or a stop where it
    /// reads a comment, or nil (#125). The editor's own rule (`PostDraftReport.placeholderProblems`), checked by the builder
    /// like `dwellProblem`, since a post file or a project copy never passes the editor.
    public var placeholderProblem: String? {
        for (template, lines) in PostDraftReport.templateLines(self) {
            for line in lines {
                if let problem = PostDraftReport.placeholderProblems(line, template: template, label: template.label,
                                                                     style: commentStyle, unsafeOnly: true).first {
                    return problem
                }
            }
        }
        return nil
    }

    /// Why this post's dwell would be written in the wrong unit, or nil. The editor lists it; the builder refuses to post with
    /// it, since a post file or a project copy never passes the editor.
    public var dwellProblem: String? {
        if !(0...Self.maxDwellSeconds).contains(spindleDwellSeconds) {
            return "The spindle dwell must be 0 to \(Int(Self.maxDwellSeconds)) s."
        }
        let form = Self.dwellForm(dwell)
        // Syntec reads a whole X, or any P, in its smallest time unit: seconds with a dot go after X, and X takes only them.
        if dwell.contains("{DECIMAL_SECONDS}"), form?.letter != "X" {
            return "{DECIMAL_SECONDS} goes with X: write the dwell as G4 X{DECIMAL_SECONDS} (a P word is read in the "
                + "controller's own time unit)."
        }
        if form?.letter == "X", form?.placeholder != "DECIMAL_SECONDS" {
            return "A whole X dwell is read in the controller's smallest time unit: write the dwell as G4 X{DECIMAL_SECONDS}."
        }
        let millis = dwell.contains("{MILLISECONDS}")
        // A built-in family's dwell form is its own template's, both ways (#107, #108, #103, #110).
        if let family = BuiltInPosts.family(of: id), let builtIn = BuiltInPosts.profile(id: family),
           let own = Self.dwellForm(builtIn.dwell), form.map({ $0 != own }) ?? true {
            switch own.placeholder {
            case "MILLISECONDS":
                return "This controller reads G4 P in milliseconds: a dwell in seconds would last a thousandth as long."
            case "DECIMAL_SECONDS":
                return "This controller reads a whole P in its smallest time unit: write the dwell as G4 X{DECIMAL_SECONDS}."
            default:
                return millis
                    ? "This controller reads G4 P in seconds: a dwell in milliseconds would wait a thousand times too long."
                    : "This controller reads G4 P in seconds: write the dwell as G4 P{SECONDS}."
            }
        }
        guard form.map({ $0 != ("P", "SECONDS") }) ?? millis else { return nil }
        let others = (prelude ?? []) + preamble + toolChange + [toolLengthOffset, spindleOn] + footer + pauseLines
        if others.contains(where: { $0.contains("{SECONDS}") }) {
            return millis
                ? "A post that dwells in milliseconds cannot also write {SECONDS}: a G4 P{SECONDS} elsewhere would dwell milliseconds."
                : "A post whose dwell is not G4 P{SECONDS} cannot also write {SECONDS}: a G4 P{SECONDS} elsewhere would be read in "
                    + "another time unit."
        }
        if millis, controller == .grbl {
            return "This controller reads G4 P in seconds: a dwell in milliseconds would wait a thousand times too long."
        }
        return nil
    }
}

/// Machine travel envelope in the profile's units.
public struct MachineLimits: Codable, Hashable, Sendable {
    public var xTravel: Double
    public var yTravel: Double
    public var zTravel: Double
    /// Max allowed cut below the spoilboard surface (into the spoilboard), positive value.
    public var maxSpoilboardCut: Double

    public init(xTravel: Double, yTravel: Double, zTravel: Double, maxSpoilboardCut: Double) {
        self.xTravel = xTravel; self.yTravel = yTravel; self.zTravel = zTravel
        self.maxSpoilboardCut = maxSpoilboardCut
    }
}
