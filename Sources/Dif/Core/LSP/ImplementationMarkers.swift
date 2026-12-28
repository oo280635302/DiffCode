import Foundation

/// GoLand-style gutter marker for a Go declaration that takes part in an interface relationship:
/// a method or concrete type that implements an interface (`implements`, I↑), or an interface / interface
/// method that something implements (`implementedBy`, I↓). Clicking it resolves `textDocument/implementation`
/// at `(line, column)`.
struct ImplementationMarker: Equatable, Sendable {
    enum Direction: Equatable, Sendable {
        case implements
        case implementedBy
    }

    let direction: Direction
    let kind: GoImplementationCandidate.Kind
    /// 0-based line of the declaration on the right (live) side.
    let line: Int
    /// 0-based UTF-16 column of the declared name.
    let column: Int
    let name: String
    /// How many locations `textDocument/implementation` returned.
    let count: Int
    /// The line's text when the marker was computed; a marker whose line no longer reads the same is not drawn.
    let lineText: String
}

/// A Go declaration worth asking `textDocument/implementation` about.
struct GoImplementationCandidate: Equatable, Sendable {
    enum Kind: String, Equatable, Sendable {
        /// `func (r T) Name(` — a method on a concrete type; answers are the interface methods it implements.
        case method
        /// `type T struct {…}` / `type T int` — answers are the interfaces it implements.
        case concreteType
        /// `type I interface {…}` with at least one element — answers are its implementations.
        case interfaceType
        /// `Name(…)` inside an interface body — answers are the concrete methods implementing it.
        case interfaceMethod
    }

    let kind: Kind
    let line: Int
    let column: Int
    let name: String
    /// For `interfaceMethod`, the interface it belongs to (part of the cache signature).
    let container: String?
    let lineText: String

    var direction: ImplementationMarker.Direction {
        switch kind {
        case .method, .concreteType: return .implements
        case .interfaceType, .interfaceMethod: return .implementedBy
        }
    }

    /// Stable identity across edits elsewhere in the file: the same declaration text keeps its cached answer
    /// even when it moves to another line.
    var signature: String {
        "\(kind.rawValue)|\(container ?? "")|\(lineText)"
    }
}

/// Finds the Go declarations GoLand decorates with implementation gutter icons. A small line scanner over
/// gofmt-shaped source (top-level `func` / `type` at column 0, `type (…)` groups), with comments and string
/// literals blanked out first so braces and keywords inside them never count.
enum GoImplementationScanner {
    static func candidates(in lines: [String]) -> [GoImplementationCandidate] {
        var result: [GoImplementationCandidate] = []
        var sanitizer = Sanitizer()

        struct OpenInterface {
            let name: String
            let candidateIndex: Int
            var depth: Int
            var members: Int
        }
        var openInterface: OpenInterface?
        var inTypeGroup = false
        var typeGroupParenDepth = 0
        var typeGroupBraceDepth = 0

        for (lineIndex, rawLine) in lines.enumerated() {
            let s = sanitizer.sanitize(Array(rawLine.utf16))
            let n = s.count
            let first = skipSpaces(s, 0)

            if var iface = openInterface {
                if iface.depth == 1, first < n, s[first] != Ch.rbrace {
                    iface.members += 1
                    if let end = identEnd(s, first) {
                        let next = skipSpaces(s, end)
                        if next < n, s[next] == Ch.lparen {
                            result.append(GoImplementationCandidate(
                                kind: .interfaceMethod, line: lineIndex, column: first,
                                name: string(s, first, end), container: iface.name, lineText: rawLine))
                        }
                    }
                }
                iface.depth += braceDelta(s, from: 0)
                if iface.depth <= 0 {
                    if iface.members == 0 { result.remove(at: iface.candidateIndex) }
                    openInterface = nil
                } else {
                    openInterface = iface
                }
                continue
            }

            if inTypeGroup {
                if typeGroupBraceDepth == 0 {
                    if first < n, s[first] == Ch.rparen {
                        inTypeGroup = false
                        continue
                    }
                    if identEnd(s, first) != nil {
                        let spec = typeSpec(s, nameStart: first, line: lineIndex, rawLine: rawLine)
                        if let candidate = spec.candidate {
                            result.append(candidate)
                            if let depth = spec.openInterfaceDepth {
                                openInterface = OpenInterface(name: candidate.name, candidateIndex: result.count - 1,
                                                              depth: depth, members: 0)
                                continue
                            }
                        }
                    }
                }
                typeGroupBraceDepth = max(0, typeGroupBraceDepth + braceDelta(s, from: 0))
                typeGroupParenDepth += parenDelta(s, from: 0)
                if typeGroupBraceDepth == 0, typeGroupParenDepth <= 0 { inTypeGroup = false }
                continue
            }

            // Only top-level declarations: gofmt puts them at column 0.
            guard first == 0 else { continue }
            if keyword(s, 0, "func") {
                var j = skipSpaces(s, 4)
                guard j < n, s[j] == Ch.lparen, let close = matching(s, open: j) else { continue }
                j = skipSpaces(s, close + 1)
                guard let end = identEnd(s, j) else { continue }
                let after = skipSpaces(s, end)
                guard after < n, s[after] == Ch.lparen || s[after] == Ch.lbracket else { continue }
                result.append(GoImplementationCandidate(
                    kind: .method, line: lineIndex, column: j, name: string(s, j, end), container: nil, lineText: rawLine))
            } else if keyword(s, 0, "type") {
                let j = skipSpaces(s, 4)
                guard j < n else { continue }
                if s[j] == Ch.lparen {
                    inTypeGroup = true
                    typeGroupParenDepth = parenDelta(s, from: j)
                    typeGroupBraceDepth = 0
                    if typeGroupParenDepth <= 0 { inTypeGroup = false }
                    continue
                }
                guard identEnd(s, j) != nil else { continue }
                let spec = typeSpec(s, nameStart: j, line: lineIndex, rawLine: rawLine)
                if let candidate = spec.candidate {
                    result.append(candidate)
                    if let depth = spec.openInterfaceDepth {
                        openInterface = OpenInterface(name: candidate.name, candidateIndex: result.count - 1,
                                                      depth: depth, members: 0)
                    }
                }
            }
        }
        return result
    }

    // MARK: - Type specs

    private static func typeSpec(
        _ s: [UInt16], nameStart: Int, line: Int, rawLine: String
    ) -> (candidate: GoImplementationCandidate?, openInterfaceDepth: Int?) {
        let n = s.count
        guard let nameEnd = identEnd(s, nameStart) else { return (nil, nil) }
        let name = string(s, nameStart, nameEnd)
        var j = skipSpaces(s, nameEnd)
        // Type parameters `[T any, K comparable]` (not an array type like `[4]byte` or `[]T`).
        if j < n, s[j] == Ch.lbracket, isTypeParameterList(s, open: j), let close = matching(s, open: j) {
            j = skipSpaces(s, close + 1)
        }
        guard j < n, s[j] != Ch.equals else { return (nil, nil) } // alias
        if keyword(s, j, "interface") {
            let brace = skipSpaces(s, j + 9)
            guard brace < n, s[brace] == Ch.lbrace else { return (nil, nil) }
            let depth = braceDelta(s, from: brace)
            let candidate = GoImplementationCandidate(
                kind: .interfaceType, line: line, column: nameStart, name: name, container: nil, lineText: rawLine)
            if depth > 0 { return (candidate, depth) }
            // One-line body: `interface{}` decorates nothing, `interface{ M() }` does.
            let inner = s[(brace + 1)..<n].prefix { $0 != Ch.rbrace }
            return (inner.contains { $0 != Ch.space && $0 != Ch.tab } ? candidate : nil, nil)
        }
        return (GoImplementationCandidate(
            kind: .concreteType, line: line, column: nameStart, name: name, container: nil, lineText: rawLine), nil)
    }

    private static func isTypeParameterList(_ s: [UInt16], open: Int) -> Bool {
        let start = skipSpaces(s, open + 1)
        guard let end = identEnd(s, start) else { return false }
        let next = skipSpaces(s, end)
        guard next < s.count else { return false }
        // `[T any]`, `[K comparable, V any]`, `[T, U any]`; but `[N]int` / `[pkg.N]T` are array types.
        return next > end || s[next] == Ch.comma
    }

    // MARK: - Lexing helpers

    private enum Ch {
        static let space: UInt16 = 0x20, tab: UInt16 = 0x09
        static let lparen: UInt16 = 0x28, rparen: UInt16 = 0x29
        static let lbracket: UInt16 = 0x5B, rbracket: UInt16 = 0x5D
        static let lbrace: UInt16 = 0x7B, rbrace: UInt16 = 0x7D
        static let equals: UInt16 = 0x3D, comma: UInt16 = 0x2C
    }

    private static func isIdentStart(_ c: UInt16) -> Bool {
        (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || c == 0x5F || c >= 0x80
    }

    private static func isIdentPart(_ c: UInt16) -> Bool {
        isIdentStart(c) || (c >= 0x30 && c <= 0x39)
    }

    private static func skipSpaces(_ s: [UInt16], _ from: Int) -> Int {
        var i = from
        while i < s.count, s[i] == Ch.space || s[i] == Ch.tab { i += 1 }
        return i
    }

    private static func identEnd(_ s: [UInt16], _ from: Int) -> Int? {
        guard from < s.count, isIdentStart(s[from]) else { return nil }
        var i = from + 1
        while i < s.count, isIdentPart(s[i]) { i += 1 }
        return i
    }

    private static func keyword(_ s: [UInt16], _ at: Int, _ word: String) -> Bool {
        let w = Array(word.utf16)
        guard at + w.count <= s.count, Array(s[at..<(at + w.count)]) == w else { return false }
        let after = at + w.count
        return after >= s.count || !isIdentPart(s[after])
    }

    private static func string(_ s: [UInt16], _ from: Int, _ to: Int) -> String {
        String(decoding: s[from..<to], as: UTF16.self)
    }

    /// Index of the bracket closing the one at `open` (parens and brackets nest), on the same line.
    private static func matching(_ s: [UInt16], open: Int) -> Int? {
        var depth = 0
        var i = open
        while i < s.count {
            switch s[i] {
            case Ch.lparen, Ch.lbracket: depth += 1
            case Ch.rparen, Ch.rbracket:
                depth -= 1
                if depth == 0 { return i }
            default: break
            }
            i += 1
        }
        return nil
    }

    private static func braceDelta(_ s: [UInt16], from: Int) -> Int {
        var d = 0
        for i in from..<s.count {
            if s[i] == Ch.lbrace { d += 1 } else if s[i] == Ch.rbrace { d -= 1 }
        }
        return d
    }

    private static func parenDelta(_ s: [UInt16], from: Int) -> Int {
        var d = 0
        for i in from..<s.count {
            if s[i] == Ch.lparen { d += 1 } else if s[i] == Ch.rparen { d -= 1 }
        }
        return d
    }

    /// Blanks comments and string / rune / raw-string literals with spaces (UTF-16 offsets stay put),
    /// carrying block comments and raw strings across lines.
    private struct Sanitizer {
        var inBlockComment = false
        var inRawString = false

        mutating func sanitize(_ line: [UInt16]) -> [UInt16] {
            var s = line
            let n = s.count
            var i = 0
            while i < n {
                if inBlockComment {
                    if s[i] == 0x2A, i + 1 < n, s[i + 1] == 0x2F {
                        s[i] = Ch.space; s[i + 1] = Ch.space
                        inBlockComment = false
                        i += 2
                    } else {
                        s[i] = Ch.space
                        i += 1
                    }
                    continue
                }
                if inRawString {
                    if s[i] == 0x60 { inRawString = false }
                    s[i] = Ch.space
                    i += 1
                    continue
                }
                let c = s[i]
                if c == 0x2F, i + 1 < n, s[i + 1] == 0x2F {
                    for k in i..<n { s[k] = Ch.space }
                    break
                }
                if c == 0x2F, i + 1 < n, s[i + 1] == 0x2A {
                    s[i] = Ch.space; s[i + 1] = Ch.space
                    inBlockComment = true
                    i += 2
                    continue
                }
                if c == 0x60 {
                    s[i] = Ch.space
                    inRawString = true
                    i += 1
                    continue
                }
                if c == 0x22 || c == 0x27 {
                    let quote = c
                    s[i] = Ch.space
                    i += 1
                    while i < n {
                        let d = s[i]
                        s[i] = Ch.space
                        i += 1
                        if d == 0x5C, i < n { s[i] = Ch.space; i += 1; continue }
                        if d == quote { break }
                    }
                    continue
                }
                i += 1
            }
            return s
        }
    }
}
