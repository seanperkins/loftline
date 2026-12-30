import CAMCore
import Foundation

/// Built-in controllers' own limits, checked at export beside `ToolChangeZ`, by built-in family (`BuiltInPosts.family(of:)`), so
/// an edited or duplicated copy keeps them: coolant on a controller without it (#105, #114), MASSO's tool numbers and its lack
/// of G43 (#107), UCCNC's profile units (#108), Centroid's dwell range (#103), Haas's longest dwell, T0 on Syntec and Haas
/// (#110, #111), and NcStudio's missing M7 and H00-H07 (#109).
public enum DialectChecks {
    public static let uccncUnitsWarningPrefix = "UCCNC takes units from its profile"
    public static let centroidDwellWarningPrefix = "CNC12 reads G4 P in seconds"
    public static let grblSettingsWarningPrefix = "GRBL scales S against $30"
    public static let grblAbsoluteArcsMessage =
        "GRBL rejects G90.1 (absolute arc centres; it accepts only incremental I/J, G91.1): switch Arcs to Incremental I J or Lines."
    public static let grblArcPrecisionWarningPrefix = "GRBL arc precision is too coarse"
    static let massoIDs: Set<String> = [BuiltInPosts.massoG3Inch.id, BuiltInPosts.massoG3MM.id]
    static let uccncIDs: Set<String> = [BuiltInPosts.uccncInch.id, BuiltInPosts.uccncMM.id]
    static let centroidIDs: Set<String> = [BuiltInPosts.centroidInch.id, BuiltInPosts.centroidMM.id]
    static let grblIDs: Set<String> = [BuiltInPosts.genericGRBLInch.id, BuiltInPosts.genericGRBLMM.id]
    static let carbideIDs: Set<String> = [BuiltInPosts.carbideMotionInch.id, BuiltInPosts.carbideMotionMM.id]
    static let mach4IDs: Set<String> = [BuiltInPosts.avidMach4Inch.id, BuiltInPosts.avidMach4MM.id]
    static let linuxCNCIDs: Set<String> = [BuiltInPosts.linuxCNCInch.id, BuiltInPosts.linuxCNCMM.id,
                                           BuiltInPosts.onefinityBBInch.id, BuiltInPosts.onefinityBBMM.id]
    /// GRBL serial receive buffer limit (comments stripped before counting per GRBL `protocol.c`, #99 item 5).
    static let grblMaxCodeLineLength = 80
    /// RS274NGC / LinuxCNC / Mach3 / Mach4 raw line buffer limit (#99 item 5).
    static let rs274MaxLineLength = 256
    /// CNC12's documented dwell range, seconds.
    static let centroidDwell = 0.01...327.67
    static let haasIDs: Set<String> = [BuiltInPosts.haasInch.id, BuiltInPosts.haasMM.id]
    /// Haas's programming workbook's G04 maximum, seconds.
    static let haasMaxDwell = 1000.0

    /// True for the built-in GRBL family (including copies) and any custom post declaring `.grbl`.
    static func isGRBL(_ profile: PostProfile) -> Bool {
        profile.controller == .grbl || BuiltInPosts.family(of: profile.id).map(grblIDs.contains) == true
    }

    /// True for Mach4/LinuxCNC-family posts (including Buildbotics and copies) and any custom post declaring `.mach4`.
    static func isRS274LineLengthFamily(_ profile: PostProfile) -> Bool {
        if profile.controller == .mach4 { return true }
        guard let family = BuiltInPosts.family(of: profile.id) else { return false }
        return mach4IDs.contains(family) || linuxCNCIDs.contains(family)
    }

    /// Warning when a GRBL post's coordinate precision is below GRBL's Error 33 arc threshold (3 decimals mm / 4 inch; #99 item 8).
    static func grblArcPrecisionMessage(for profile: PostProfile, requireArcOutputEnabled: Bool = true) -> String? {
        guard isGRBL(profile) else { return nil }
        if requireArcOutputEnabled, profile.arcOutput == .linearize { return nil }
        let minDecimals = profile.units == .inch ? 4 : 3
        guard profile.decimals < minDecimals else { return nil }
        let unit = profile.units == .inch ? "inch" : "mm"
        let plural = profile.decimals == 1 ? "" : "s"
        return "\(grblArcPrecisionWarningPrefix) (\(profile.decimals) decimal\(plural) in \(unit); "
            + "GRBL needs at least \(minDecimals) to avoid Error 33 on arcs): "
            + "raise Decimals to \(minDecimals) or switch Arcs to Lines."
    }

    /// Error message when a controller without an Optional Stop switch receives `M1` (#99 item 6).
    static func unsupportedOptionalStopMessage(for profile: PostProfile) -> String {
        if isGRBL(profile) {
            return "GRBL ignores M1 (optional stop) and will not pause the machine: use M0."
        }
        if let family = BuiltInPosts.family(of: profile.id) {
            if carbideIDs.contains(family) {
                return "Carbide Motion treats M1 as Sleep rather than a standard optional stop and may not pause the machine: use M0."
            }
            if massoIDs.contains(family) {
                return "MASSO has no documented Optional Stop switch for M1 and may not pause the machine: use M0."
            }
            if uccncIDs.contains(family) {
                return "UCCNC has no documented Optional Stop switch for M1 and may not pause the machine: use M0."
            }
            if BuiltInPosts.ncstudioIDs.contains(family) {
                return "NcStudio has no documented Optional Stop switch for M1 and may not pause the machine: use M0."
            }
        }
        return "This controller does not support M1 as a switchable optional stop and may not pause the machine: use M0."
    }

    public static func issues(toolpaths: [Toolpath], profile: PostProfile) -> [GCodeIssue] {
        let family = BuiltInPosts.family(of: profile.id)
        // Only toolpaths that post: one with no moves is left out of the program (`ProgramBuilder`).
        let posting = toolpaths.filter { !$0.moves.isEmpty }
        var out: [GCodeIssue] = []
        func error(_ s: String) { out.append(GCodeIssue(severity: .error, message: s)) }
        func unique(_ names: [String]) -> String {
            var seen = Set<String>()
            return names.filter { seen.insert($0).inserted }.joined(separator: ", ")
        }

        // GRBL arc safety (#99 item 8): covers the built-in GRBL family, copies, and custom posts declaring `.grbl`.
        if isGRBL(profile) {
            if profile.arcOutput == .absoluteIJ { error(grblAbsoluteArcsMessage) }
            if let message = grblArcPrecisionMessage(for: profile) {
                out.append(GCodeIssue(severity: .warning, message: message))
            }
        }

        guard let family else { return out }

        if let reason = BuiltInPosts.noCoolantReasons[family] {
            let cooled = posting.filter { $0.coolant != nil }.map(\.name)
            if !cooled.isEmpty { error("\(reason): turn coolant off for \(unique(cooled)).") }
        }
        if let reason = BuiltInPosts.noMistReasons[family] {
            let misted = posting.filter { $0.coolant == .mist }.map(\.name)
            if !misted.isEmpty { error("\(reason): use Air (M8) or turn coolant off for \(unique(misted)).") }
        }
        if BuiltInPosts.ncstudioIDs.contains(family), profile.useToolLengthOffset {
            // H00 applies no length, and the manual lists H00 to H07.
            let wrong = posting.map(\.tool.number).filter { !(1...7).contains($0) }
            if !wrong.isEmpty {
                error("NcStudio's G43 takes H00 to H07, and H00 applies no length: renumber \(unique(wrong.map { "T\($0)" })).")
            }
        }
        if massoIDs.contains(family) {
            // MASSO gives T0 to the dry-run laser and numbers past 100 to other heads.
            let wrong = posting.map(\.tool.number).filter { !(1...100).contains($0) }
            if !wrong.isEmpty {
                error("MASSO selects the main spindle's tools with T1 to T100 (T0 is the laser, higher numbers other heads): "
                      + "renumber \(unique(wrong.map { "T\($0)" })).")
            }
            if profile.useToolLengthOffset, BuiltInPosts.noToolLengthOffsetIDs.contains(family) {
                error("MASSO has no G43, and it skips a line with a word it does not know: turn Tool Length Offset off.")
            }
        }
        if BuiltInPosts.noToolZeroIDs.contains(family), posting.contains(where: { $0.tool.number == 0 }) {
            let names = posting.filter { $0.tool.number == 0 }.map(\.name)
            error("T0 selects no tool and G43 H0 applies no length offset on this controller: renumber T0 for \(unique(names)).")
        }
        if uccncIDs.contains(family) {
            let units = profile.units == .inch ? "inches" : "millimetres"
            out.append(GCodeIssue(severity: .warning, message: "\(uccncUnitsWarningPrefix) and may ignore G20/G21: set the profile to "
                                                              + "\(units) before running this program, and leave \"Measure dwell in "
                                                              + "seconds\" off (LoftLine writes G4 P in milliseconds)."))
        }
        // Settings a program cannot set (#99 item 13): Centroid's Parameter 2 bit 2 makes P milliseconds, so the 3 s spin-up
        // would last 3 ms; GRBL scales S against $30, and laser mode ($32=1) turns the spindle off on every G0.
        if centroidIDs.contains(family) {
            out.append(GCodeIssue(severity: .warning, message: "\(centroidDwellWarningPrefix) unless Parameter 2 bit 2 is set: check "
                                                              + "that it is clear, or every dwell lasts a thousandth as long (a 3 s "
                                                              + "spin-up, 3 ms)."))
        }
        if grblIDs.contains(family) {
            // The Max RPM is the machine's when it sets one, else the post's default: say which value must match, not that
            // it is the spindle's.
            out.append(GCodeIssue(severity: .warning, message: "\(grblSettingsWarningPrefix), and in laser mode ($32=1) it switches the "
                                                              + "spindle output off on every G0, so the next cut starts with no spin-up: "
                                                              + "$30 must equal this program's Max RPM, "
                                                              + "\(NumberFormat.fixed(profile.maxRPM, decimals: 0)) (set your spindle's top "
                                                              + "speed on a copy of the machine), and $32 must be 0."))
        }
        if centroidIDs.contains(family) {
            let outside = posting.filter { tp in
                tp.moves.contains { if case .dwell(let s) = $0 { return s > 0 && !centroidDwell.contains(s) }; return false }
            }.map(\.name)
            let spinUp = profile.spindleDwellSeconds
            let names = outside + (spinUp > 0 && !centroidDwell.contains(spinUp) ? ["the spindle start (the post's dwell)"] : [])
            if !names.isEmpty {
                error("CNC12 documents dwells of 0.01 to 327.67 s: change the dwell of \(unique(names)).")
            }
        }
        if haasIDs.contains(family) {
            let over = posting.filter { tp in
                tp.moves.contains { if case .dwell(let s) = $0 { return s > haasMaxDwell }; return false }
            }.map(\.name)
            let names = over + (profile.spindleDwellSeconds > haasMaxDwell ? ["the spindle start (the post's dwell)"] : [])
            if !names.isEmpty {
                error("Haas documents dwells of up to 1000 s: change the dwell of \(unique(names)).")
            }
        }
        return out
    }
}
