import Foundation

public enum TLATokenKind: Equatable, Sendable {
    // Module delimiters
    case moduleStart // ----
    case moduleEnd // ====

    // Keywords
    case kwModule
    case kwExtends
    case kwConstant
    case kwConstants
    case kwVariable
    case kwVariables
    case kwAssume
    case kwLocal
    case kwIf
    case kwThen
    case kwElse
    case kwCase
    case kwOther
    case kwLet
    case kwIn
    case kwChoose
    case kwUnchanged
    case kwDomain
    case kwSubset
    case kwUnion
    case kwExcept
    case kwEnabled
    case kwTrue
    case kwFalse
    case kwWF // WF_
    case kwSF // SF_

    // Literals & Identifiers
    case ident(String)
    case int(Int)
    case string(String)

    // Operators
    case defEq // ==
    case land // /\
    case lor // \/
    case lnot // ~ or \lnot or \neg
    case implies // =>
    case iff // <=>
    case leadsTo // ~>
    case always // []
    case eventually // <>
    case forall // \A
    case exists // \E
    case opIn // \in
    case opNotIn // \notin
    case subseteq // \subseteq
    case cup // \cup
    case cap // \cap
    case setMinus // \
    case cartesian // \X or \times
    case concat // \o or \circ
    case div // \div
    case dotDot // ..
    case mapsTo // |->
    case arrow // ->
    case mapTo // :>
    case mergeFunc // @@
    case eq // =
    case neq // # or /=
    case lt // <
    case lte // <= or =<
    case gt // >
    case gte // >=
    case plus // +
    case minus // -
    case star // *
    case percent // %
    case caret // ^
    case prime // '
    case at // @
    case bang // !
    case underscore // _

    // Delimiters
    case lparen // (
    case rparen // )
    case lbracket // [
    case rbracket // ]
    case lbrace // {
    case rbrace // }
    case langle // <<
    case rangle // >>
    case comma // ,
    case colon // :
    case dot // .
    case boxBar // [] (handled as always, or case separator)
    case caseSep // [] when inside CASE (parser handles .always as separator)

    case eof
}

public struct TLAToken: Equatable, Sendable {
    public let kind: TLATokenKind
    public let text: String
    public let location: SourceLocation

    public init(kind: TLATokenKind, text: String, location: SourceLocation) {
        self.kind = kind
        self.text = text
        self.location = location
    }
}

public struct TLALexError: Error, CustomStringConvertible, Sendable {
    public let message: String
    public let location: SourceLocation

    public var description: String {
        "TLA+ lex error at \(location): \(message)"
    }
}

public struct TLALexer: Sendable {
    private let chars: [Character]
    private var index: Int = 0
    private var line: Int = 1
    private var column: Int = 1

    public init(_ source: String) {
        chars = Array(source)
    }

    private var isAtEnd: Bool {
        index >= chars.count
    }

    private func peek(_ offset: Int = 0) -> Character? {
        let pos = index + offset
        return pos < chars.count ? chars[pos] : nil
    }

    @discardableResult
    private mutating func advance() -> Character {
        let ch = chars[index]
        index += 1
        if ch == "\n" {
            line += 1
            column = 1
        } else {
            column += 1
        }
        return ch
    }

    private mutating func skipWhitespaceAndComments() {
        while let ch = peek() {
            if ch == " " || ch == "\t" || ch == "\r" || ch == "\n" {
                advance()
            } else if ch == "\\", peek(1) == "*" {
                // Line comment \* ...
                while let c = peek(), c != "\n" {
                    advance()
                }
            } else if ch == "(", peek(1) == "*" {
                // Block comment (* ... *) with nesting
                advance(); advance()
                var depth = 1
                while !isAtEnd, depth > 0 {
                    if peek() == "(", peek(1) == "*" {
                        advance(); advance()
                        depth += 1
                    } else if peek() == "*", peek(1) == ")" {
                        advance(); advance()
                        depth -= 1
                    } else {
                        advance()
                    }
                }
            } else {
                break
            }
        }
    }

    public mutating func tokenize() throws -> [TLAToken] {
        var tokens: [TLAToken] = []
        while true {
            skipWhitespaceAndComments()
            let loc = SourceLocation(line: line, column: column)
            guard let ch = peek() else {
                tokens.append(TLAToken(kind: .eof, text: "", location: loc))
                return tokens
            }

            // Module start ---- (4+ dashes)
            if ch == "-" && peek(1) == "-" && peek(2) == "-" && peek(3) == "-" {
                var text = ""
                while peek() == "-" {
                    text.append(advance())
                }
                tokens.append(TLAToken(kind: .moduleStart, text: text, location: loc))
                continue
            }

            // Module end ==== (4+ equals)
            if ch == "=" && peek(1) == "=" && peek(2) == "=" && peek(3) == "=" {
                var text = ""
                while peek() == "=" {
                    text.append(advance())
                }
                tokens.append(TLAToken(kind: .moduleEnd, text: text, location: loc))
                continue
            }

            // Strings
            if ch == "\"" {
                advance()
                var value = ""
                while let c = peek(), c != "\"" {
                    if c == "\\" {
                        advance()
                        guard let esc = peek() else {
                            throw TLALexError(message: "Unterminated escape in string literal", location: loc)
                        }
                        advance()
                        switch esc {
                        case "n": value.append("\n")
                        case "t": value.append("\t")
                        case "r": value.append("\r")
                        case "\"": value.append("\"")
                        case "\\": value.append("\\")
                        default: value.append(esc)
                        }
                    } else {
                        value.append(advance())
                    }
                }
                guard peek() == "\"" else {
                    throw TLALexError(message: "Unterminated string literal", location: loc)
                }
                advance()
                tokens.append(TLAToken(kind: .string(value), text: "\"\(value)\"", location: loc))
                continue
            }

            // Numbers
            if ch.isNumber {
                var text = ""
                while let c = peek(), c.isNumber {
                    text.append(advance())
                }
                guard let val = Int(text) else {
                    throw TLALexError(message: "Invalid integer literal '\(text)'", location: loc)
                }
                tokens.append(TLAToken(kind: .int(val), text: text, location: loc))
                continue
            }

            // Identifiers & Keywords (including WF_ and SF_)
            if ch.isLetter || ch == "_" {
                if (ch == "W" || ch == "S") && peek(1) == "F" && peek(2) == "_" {
                    let prefix = String([advance(), advance(), advance()])
                    let kind: TLATokenKind = prefix == "WF_" ? .kwWF : .kwSF
                    tokens.append(TLAToken(kind: kind, text: prefix, location: loc))
                    continue
                }
                var text = ""
                while let c = peek(), c.isLetter || c.isNumber || c == "_" {
                    text.append(advance())
                }
                let kind = keywordKind(text) ?? .ident(text)
                tokens.append(TLAToken(kind: kind, text: text, location: loc))
                continue
            }

            // Backslash operators: \/, \in, \notin, \subseteq, \cup, \cap, \A, \E, \X, \o, \div, \lnot, \neg, \
            if ch == "\\" {
                if peek(1) == "/" {
                    advance(); advance()
                    tokens.append(TLAToken(kind: .lor, text: "\\/", location: loc))
                    continue
                }
                if let next = peek(1), next.isLetter {
                    advance()
                    var word = ""
                    while let c = peek(), c.isLetter {
                        word.append(advance())
                    }
                    let full = "\\\(word)"
                    switch word {
                    case "in": tokens.append(TLAToken(kind: .opIn, text: full, location: loc))
                    case "notin": tokens.append(TLAToken(kind: .opNotIn, text: full, location: loc))
                    case "subseteq": tokens.append(TLAToken(kind: .subseteq, text: full, location: loc))
                    case "cup", "union": tokens.append(TLAToken(kind: .cup, text: full, location: loc))
                    case "cap", "intersect": tokens.append(TLAToken(kind: .cap, text: full, location: loc))
                    case "A", "forall": tokens.append(TLAToken(kind: .forall, text: full, location: loc))
                    case "E", "exists": tokens.append(TLAToken(kind: .exists, text: full, location: loc))
                    case "X", "times": tokens.append(TLAToken(kind: .cartesian, text: full, location: loc))
                    case "o", "circ": tokens.append(TLAToken(kind: .concat, text: full, location: loc))
                    case "div": tokens.append(TLAToken(kind: .div, text: full, location: loc))
                    case "lnot", "neg": tokens.append(TLAToken(kind: .lnot, text: full, location: loc))
                    case "land": tokens.append(TLAToken(kind: .land, text: full, location: loc))
                    case "lor": tokens.append(TLAToken(kind: .lor, text: full, location: loc))
                    case "leq": tokens.append(TLAToken(kind: .lte, text: full, location: loc))
                    case "geq": tokens.append(TLAToken(kind: .gte, text: full, location: loc))
                    default:
                        throw TLALexError(message: "Unknown backslash operator '\(full)'", location: loc)
                    }
                    continue
                }
                advance()
                tokens.append(TLAToken(kind: .setMinus, text: "\\", location: loc))
                continue
            }

            // Multi-character operators
            if ch == "/", peek(1) == "\\" {
                advance(); advance()
                tokens.append(TLAToken(kind: .land, text: "/\\", location: loc))
                continue
            }
            if ch == "/", peek(1) == "=" {
                advance(); advance()
                tokens.append(TLAToken(kind: .neq, text: "/=", location: loc))
                continue
            }
            if ch == "<", peek(1) == "=", peek(2) == ">" {
                advance(); advance(); advance()
                tokens.append(TLAToken(kind: .iff, text: "<=>", location: loc))
                continue
            }
            if ch == "|", peek(1) == "-", peek(2) == ">" {
                advance(); advance(); advance()
                tokens.append(TLAToken(kind: .mapsTo, text: "|->", location: loc))
                continue
            }
            if ch == "=", peek(1) == "=" {
                advance(); advance()
                tokens.append(TLAToken(kind: .defEq, text: "==", location: loc))
                continue
            }
            if ch == "=", peek(1) == ">" {
                advance(); advance()
                tokens.append(TLAToken(kind: .implies, text: "=>", location: loc))
                continue
            }
            if ch == "~", peek(1) == ">" {
                advance(); advance()
                tokens.append(TLAToken(kind: .leadsTo, text: "~>", location: loc))
                continue
            }
            if ch == "-", peek(1) == ">" {
                advance(); advance()
                tokens.append(TLAToken(kind: .arrow, text: "->", location: loc))
                continue
            }
            if ch == "[", peek(1) == "]" {
                advance(); advance()
                tokens.append(TLAToken(kind: .always, text: "[]", location: loc))
                continue
            }
            if ch == "<", peek(1) == ">" {
                advance(); advance()
                tokens.append(TLAToken(kind: .eventually, text: "<>", location: loc))
                continue
            }
            if ch == "<", peek(1) == "<" {
                advance(); advance()
                tokens.append(TLAToken(kind: .langle, text: "<<", location: loc))
                continue
            }
            if ch == ">", peek(1) == ">" {
                advance(); advance()
                tokens.append(TLAToken(kind: .rangle, text: ">>", location: loc))
                continue
            }
            if ch == "<", peek(1) == "=" {
                advance(); advance()
                tokens.append(TLAToken(kind: .lte, text: "<=", location: loc))
                continue
            }
            if ch == "=", peek(1) == "<" {
                advance(); advance()
                tokens.append(TLAToken(kind: .lte, text: "=<", location: loc))
                continue
            }
            if ch == ">", peek(1) == "=" {
                advance(); advance()
                tokens.append(TLAToken(kind: .gte, text: ">=", location: loc))
                continue
            }
            if ch == ".", peek(1) == "." {
                advance(); advance()
                tokens.append(TLAToken(kind: .dotDot, text: "..", location: loc))
                continue
            }
            if ch == ":", peek(1) == ">" {
                advance(); advance()
                tokens.append(TLAToken(kind: .mapTo, text: ":>", location: loc))
                continue
            }
            if ch == "@", peek(1) == "@" {
                advance(); advance()
                tokens.append(TLAToken(kind: .mergeFunc, text: "@@", location: loc))
                continue
            }

            // Single-character tokens
            advance()
            switch ch {
            case "~": tokens.append(TLAToken(kind: .lnot, text: "~", location: loc))
            case "=": tokens.append(TLAToken(kind: .eq, text: "=", location: loc))
            case "#": tokens.append(TLAToken(kind: .neq, text: "#", location: loc))
            case "<": tokens.append(TLAToken(kind: .lt, text: "<", location: loc))
            case ">": tokens.append(TLAToken(kind: .gt, text: ">", location: loc))
            case "+": tokens.append(TLAToken(kind: .plus, text: "+", location: loc))
            case "-": tokens.append(TLAToken(kind: .minus, text: "-", location: loc))
            case "*": tokens.append(TLAToken(kind: .star, text: "*", location: loc))
            case "%": tokens.append(TLAToken(kind: .percent, text: "%", location: loc))
            case "^": tokens.append(TLAToken(kind: .caret, text: "^", location: loc))
            case "'": tokens.append(TLAToken(kind: .prime, text: "'", location: loc))
            case "@": tokens.append(TLAToken(kind: .at, text: "@", location: loc))
            case "!": tokens.append(TLAToken(kind: .bang, text: "!", location: loc))
            case "(": tokens.append(TLAToken(kind: .lparen, text: "(", location: loc))
            case ")": tokens.append(TLAToken(kind: .rparen, text: ")", location: loc))
            case "[": tokens.append(TLAToken(kind: .lbracket, text: "[", location: loc))
            case "]": tokens.append(TLAToken(kind: .rbracket, text: "]", location: loc))
            case "{": tokens.append(TLAToken(kind: .lbrace, text: "{", location: loc))
            case "}": tokens.append(TLAToken(kind: .rbrace, text: "}", location: loc))
            case ",": tokens.append(TLAToken(kind: .comma, text: ",", location: loc))
            case ":": tokens.append(TLAToken(kind: .colon, text: ":", location: loc))
            case ".": tokens.append(TLAToken(kind: .dot, text: ".", location: loc))
            default:
                throw TLALexError(message: "Unexpected character '\(ch)'", location: loc)
            }
        }
    }

    private func keywordKind(_ word: String) -> TLATokenKind? {
        switch word {
        case "MODULE": .kwModule
        case "EXTENDS": .kwExtends
        case "CONSTANT": .kwConstant
        case "CONSTANTS": .kwConstants
        case "VARIABLE": .kwVariable
        case "VARIABLES": .kwVariables
        case "ASSUME", "ASSUMPTION", "AXIOM": .kwAssume
        case "LOCAL": .kwLocal
        case "IF": .kwIf
        case "THEN": .kwThen
        case "ELSE": .kwElse
        case "CASE": .kwCase
        case "OTHER": .kwOther
        case "LET": .kwLet
        case "IN": .kwIn
        case "CHOOSE": .kwChoose
        case "UNCHANGED": .kwUnchanged
        case "DOMAIN": .kwDomain
        case "SUBSET": .kwSubset
        case "UNION": .kwUnion
        case "EXCEPT": .kwExcept
        case "ENABLED": .kwEnabled
        case "TRUE": .kwTrue
        case "FALSE": .kwFalse
        default: nil
        }
    }
}
