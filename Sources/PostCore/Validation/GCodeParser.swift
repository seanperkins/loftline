import Foundation

/// One parsed G-code block (line): address words in order, comments removed.
public struct GCodeBlock: Hashable, Sendable {
    public struct Word: Hashable, Sendable {
        public var letter: Character
        public var value: Double
    }

    /// 1-based physical line number in the source text.
    public var line: Int
    public var words: [Word]

    public func values(_ letter: Character) -> [Double] { words.filter { $0.letter == letter }.map(\.value) }
    public func value(_ letter: Character) -> Double? { words.last { $0.letter == letter }?.value }
    public func has(_ letter: Character, _ code: Double) -> Bool {
        words.contains { $0.letter == letter && abs($0.value - code) < 1e-9 }
    }
}

/// Minimal RS-274 tokenizer: strips comments (as `Comments` says) and `%` lines, and splits address words (letter + signed
/// decimal). Unparseable text is reported. A block-delete line (`/…`) is parsed like any other, since the controller runs it
/// whenever Block Delete is off (#120), and its line is listed in `blockDeleteLines`.
public enum GCodeParser {
    /// Which comments a program's controller reads. No default: a caller that has a post passes its `parserComments`.
    public enum Comments: Sendable {
        /// `( … )`, and `;` outside parentheses to the end of the line.
        case standard
        /// `'` to the end of the line, and no other comment (NcStudio, #109): `(`, `)` and `;` are text.
        case apostrophe
        /// All three, for a program whose controller is unknown (the file preview): `'` and `;` open a comment outside
        /// parentheses, and the first of them ends the code.
        case any
    }

    public struct Result: Sendable {
        public var blocks: [GCodeBlock]
        /// (line, text) of fragments that are not valid words.
        public var garbage: [(line: Int, text: String)]
        /// Lines that start with `/` (block delete): parsed as code, since they run when Block Delete is off.
        public var blockDeleteLines: [Int] = []
        /// Lines with a `(` inside a comment: comments do not nest (RS274NGC 3.3.4, GRBL `protocol.c`), so `((note)M1` runs M1.
        public var nestedCommentLines: [Int] = []
    }

    /// The physical lines of `text`: LF, CRLF and a bare CR each end one, as a controller reading the stream does. Scanned by
    /// Unicode scalar, as every scan here is: a combining mark after a `\r` (or a `)`) must not hide it in one Character.
    public static func lines(_ text: String) -> [Substring] {
        let scalars = text.unicodeScalars
        var out: [Substring] = []
        var start = scalars.startIndex, i = start
        while i < scalars.endIndex {
            let s = scalars[i]
            guard s == "\n" || s == "\r" else { i = scalars.index(after: i); continue }
            out.append(Substring(scalars[start..<i]))
            i = scalars.index(after: i)
            if s == "\r", i < scalars.endIndex, scalars[i] == "\n" { i = scalars.index(after: i) }
            start = i
        }
        out.append(Substring(scalars[start...]))
        return out
    }

    /// `s` without leading and trailing ASCII spaces and tabs: a no-break space is not blank to a controller.
    static func trimmedASCII(_ s: Substring) -> Substring {
        let u = s.unicodeScalars
        guard let first = u.firstIndex(where: { $0 != " " && $0 != "\t" }),
              let last = u.lastIndex(where: { $0 != " " && $0 != "\t" }) else { return "" }
        return Substring(u[first...last])
    }

    /// Where a block-delete `/` would stand: after an `N`, its ASCII digits and spaces (`N10 /M5`, which a numbering post writes).
    static func afterLineNumber(_ s: Substring) -> Substring {
        guard let n = s.unicodeScalars.first, n == "N" || n == "n" else { return s }
        return Substring(s.unicodeScalars.dropFirst().drop { ("0"..."9").contains($0) }.drop { $0 == " " || $0 == "\t" })
    }

    /// Only `a` to `z` change: Unicode case mapping would read `ſ` as S and `ı` as I.
    static func asciiUppercased(_ s: some StringProtocol) -> String {
        String(String.UnicodeScalarView(s.unicodeScalars.map { ("a"..."z").contains($0) ? Unicode.Scalar($0.value - 32)! : $0 }))
    }

    static func stripComments(_ raw: Substring, comments: Comments) -> (code: String, nested: Bool) {
        let parentheses = comments != .apostrophe
        let endOfLine: Set<Unicode.Scalar> = switch comments {
        case .standard: [";"]
        case .apostrophe: ["'"]
        case .any: [";", "'"]
        }
        var body = String.UnicodeScalarView()
        var inParen = false, nested = false
        for ch in raw.unicodeScalars {
            if inParen {
                if ch == ")" { inParen = false } else if ch == "(" { nested = true }
                continue
            }
            if endOfLine.contains(ch) { break }
            if parentheses, ch == "(" { inParen = true; continue }
            if parentheses, ch == ")" { continue }
            body.append(ch)
        }
        return (String(body), nested)
    }

    public static func parse(_ text: String, comments: Comments) -> Result {
        var blocks: [GCodeBlock] = []
        var garbage: [(Int, String)] = []
        var blockDeleteLines: [Int] = []
        var nestedCommentLines: [Int] = []
        var lineNo = 0
        for raw in lines(text) {
            lineNo += 1
            let (body, nested) = stripComments(raw, comments: comments)
            if nested { nestedCommentLines.append(lineNo) }
            var trimmed = trimmedASCII(Substring(body))
            let unnumbered = afterLineNumber(trimmed)
            if unnumbered.unicodeScalars.first == "/" {
                blockDeleteLines.append(lineNo)
                let number = String(trimmed.unicodeScalars[..<unnumbered.startIndex])
                trimmed = trimmedASCII(Substring(number + " " + String(unnumbered.unicodeScalars.dropFirst())))
            }
            if trimmed.isEmpty || trimmed == "%" { continue }
            var words: [GCodeBlock.Word] = []
            // Spaces and tabs mean nothing anywhere in a line (RS274NGC 3.3.1, GRBL `protocol.c`): `M0 1` is M01.
            let chars = Array(asciiUppercased(trimmed).unicodeScalars.filter { $0 != " " && $0 != "\t" })
            var i = 0
            while i < chars.count {
                let c = chars[i]
                guard ("A"..."Z").contains(c) else {
                    garbage.append((lineNo, String(c))); i += 1; continue
                }
                var j = i + 1
                var num = ""
                while j < chars.count, ("0"..."9").contains(chars[j]) || chars[j] == "." || chars[j] == "-" || chars[j] == "+" {
                    num.unicodeScalars.append(chars[j]); j += 1
                }
                if let v = Double(num) {
                    words.append(.init(letter: Character(c), value: v))
                } else {
                    garbage.append((lineNo, String(c) + num))
                }
                i = j
            }
            if !words.isEmpty { blocks.append(GCodeBlock(line: lineNo, words: words)) }
        }
        return Result(blocks: blocks, garbage: garbage, blockDeleteLines: blockDeleteLines,
                      nestedCommentLines: nestedCommentLines)
    }
}
