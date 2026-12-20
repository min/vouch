import Foundation
import VerityCore

public enum SwiftTokenKind: Equatable, Sendable {
    // Keywords
    case kwImport, kwStruct, kwClass, kwActor, kwEnum, kwCase, kwDefault
    case kwVar, kwLet, kwFunc, kwMutating, kwAsync, kwAwait, kwThrows, kwTry
    case kwPublic, kwPrivate, kwInternal, kwFileprivate, kwStatic, kwNonisolated
    case kwIf, kwElse, kwGuard, kwSwitch, kwReturn, kwIn, kwFor, kwWhile
    case kwTrue, kwFalse, kwNil, kwSelf

    // Literals & Identifiers
    case ident(String)
    case int(Int)
    case string(String)

    // Operators & Punctuation
    case at // @
    case arrow // ->
    case closedRange // ...
    case halfOpenRange // ..<
    case eqEq // ==
    case notEq // !=
    case lte // <=
    case gte // >=
    case andAnd // &&
    case orOr // ||
    case plusEq // +=
    case minusEq // -=
    case starEq // *=
    case eq // =
    case lt // <
    case gt // >
    case plus // +
    case minus // -
    case star // *
    case slash // /
    case percent // %
    case bang // !
    case question // ?
    case lparen // (
    case rparen // )
    case lbrace // {
    case rbrace // }
    case lbracket // [
    case rbracket // ]
    case comma // ,
    case colon // :
    case semicolon // ;
    case dot // .

    case eof
}

public struct SwiftToken: Equatable, Sendable {
    public let kind: SwiftTokenKind
    public let text: String
    public let location: SourceLocation
    public let precededByNewline: Bool

    public init(kind: SwiftTokenKind, text: String, location: SourceLocation, precededByNewline: Bool) {
        self.kind = kind
        self.text = text
        self.location = location
        self.precededByNewline = precededByNewline
    }
}

public struct SwiftLexError: Error, CustomStringConvertible, Sendable {
    public let message: String
    public let location: SourceLocation

    public var description: String {
        "Swift lex error at \(location): \(message)"
    }
}

public struct SwiftLexer: Sendable {
    private let chars: [Character]
    private var index: Int = 0
    private var line: Int = 1
    private var column: Int = 1

    public init(_ source: String) {
        chars = Array(source)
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

    private mutating func skipTrivia() -> Bool {
        var sawNewline = false
        while let ch = peek() {
            if ch == "\n" {
                sawNewline = true
                advance()
            } else if ch == " " || ch == "\t" || ch == "\r" {
                advance()
            } else if ch == "/", peek(1) == "/" {
                while let c = peek(), c != "\n" {
                    advance()
                }
            } else if ch == "/", peek(1) == "*" {
                advance(); advance()
                var depth = 1
                while index < chars.count, depth > 0 {
                    if peek() == "/", peek(1) == "*" {
                        advance(); advance(); depth += 1
                    } else if peek() == "*", peek(1) == "/" {
                        advance(); advance(); depth -= 1
                    } else {
                        if peek() == "\n" { sawNewline = true }
                        advance()
                    }
                }
            } else {
                break
            }
        }
        return sawNewline
    }

    public mutating func tokenize() throws -> [SwiftToken] {
        var tokens: [SwiftToken] = []
        while true {
            let hadNewline = skipTrivia()
            let loc = SourceLocation(line: line, column: column)
            guard let ch = peek() else {
                tokens.append(SwiftToken(kind: .eof, text: "", location: loc, precededByNewline: hadNewline))
                return tokens
            }

            // String literal
            if ch == "\"" {
                advance()
                var value = ""
                while let c = peek(), c != "\"" {
                    if c == "\\" {
                        advance()
                        guard let esc = peek() else {
                            throw SwiftLexError(message: "Unterminated escape in string", location: loc)
                        }
                        advance()
                        switch esc {
                        case "n": value.append("\n")
                        case "t": value.append("\t")
                        case "r": value.append("\r")
                        case "\"": value.append("\"")
                        case "\\": value.append("\\")
                        case "(":
                            // Silently turning "v\(x)" into the literal "v(x)" would change what the spec means.
                            throw SwiftLexError(
                                message: "String interpolation \\(...) is not supported by the verification subset",
                                location: loc
                            )
                        default: value.append(esc)
                        }
                    } else {
                        value.append(advance())
                    }
                }
                guard peek() == "\"" else {
                    throw SwiftLexError(message: "Unterminated string literal", location: loc)
                }
                advance()
                tokens.append(
                    SwiftToken(kind: .string(value), text: "\"\(value)\"", location: loc, precededByNewline: hadNewline)
                )
                continue
            }

            // Numbers
            if ch.isNumber {
                var raw = ""
                while let c = peek(), c.isNumber || c == "_" {
                    let ch2 = advance()
                    if ch2 != "_" { raw.append(ch2) }
                }
                guard let val = Int(raw) else {
                    throw SwiftLexError(message: "Invalid integer literal '\(raw)'", location: loc)
                }
                tokens.append(SwiftToken(kind: .int(val), text: raw, location: loc, precededByNewline: hadNewline))
                continue
            }

            // Identifiers & Keywords
            if ch.isLetter || ch == "_" {
                var word = ""
                while let c = peek(), c.isLetter || c.isNumber || c == "_" {
                    word.append(advance())
                }
                let kind = keywordKind(word) ?? .ident(word)
                tokens.append(SwiftToken(kind: kind, text: word, location: loc, precededByNewline: hadNewline))
                continue
            }

            // Multi-char operators
            if ch == ".", peek(1) == ".", peek(2) == "." {
                advance(); advance(); advance()
                tokens.append(SwiftToken(kind: .closedRange, text: "...", location: loc, precededByNewline: hadNewline))
                continue
            }
            if ch == ".", peek(1) == ".", peek(2) == "<" {
                advance(); advance(); advance()
                tokens.append(
                    SwiftToken(kind: .halfOpenRange, text: "..<", location: loc, precededByNewline: hadNewline)
                )
                continue
            }
            if ch == "-", peek(1) == ">" {
                advance(); advance()
                tokens.append(SwiftToken(kind: .arrow, text: "->", location: loc, precededByNewline: hadNewline))
                continue
            }
            if ch == "=", peek(1) == "=" {
                advance(); advance()
                tokens.append(SwiftToken(kind: .eqEq, text: "==", location: loc, precededByNewline: hadNewline))
                continue
            }
            if ch == "!", peek(1) == "=" {
                advance(); advance()
                tokens.append(SwiftToken(kind: .notEq, text: "!=", location: loc, precededByNewline: hadNewline))
                continue
            }
            if ch == "<", peek(1) == "=" {
                advance(); advance()
                tokens.append(SwiftToken(kind: .lte, text: "<=", location: loc, precededByNewline: hadNewline))
                continue
            }
            if ch == ">", peek(1) == "=" {
                advance(); advance()
                tokens.append(SwiftToken(kind: .gte, text: ">=", location: loc, precededByNewline: hadNewline))
                continue
            }
            if ch == "&", peek(1) == "&" {
                advance(); advance()
                tokens.append(SwiftToken(kind: .andAnd, text: "&&", location: loc, precededByNewline: hadNewline))
                continue
            }
            if ch == "|", peek(1) == "|" {
                advance(); advance()
                tokens.append(SwiftToken(kind: .orOr, text: "||", location: loc, precededByNewline: hadNewline))
                continue
            }
            if ch == "+", peek(1) == "=" {
                advance(); advance()
                tokens.append(SwiftToken(kind: .plusEq, text: "+=", location: loc, precededByNewline: hadNewline))
                continue
            }
            if ch == "-", peek(1) == "=" {
                advance(); advance()
                tokens.append(SwiftToken(kind: .minusEq, text: "-=", location: loc, precededByNewline: hadNewline))
                continue
            }
            if ch == "*", peek(1) == "=" {
                advance(); advance()
                tokens.append(SwiftToken(kind: .starEq, text: "*=", location: loc, precededByNewline: hadNewline))
                continue
            }

            // Single-char tokens
            advance()
            let kind: SwiftTokenKind
            switch ch {
            case "@": kind = .at
            case "=": kind = .eq
            case "<": kind = .lt
            case ">": kind = .gt
            case "+": kind = .plus
            case "-": kind = .minus
            case "*": kind = .star
            case "/": kind = .slash
            case "%": kind = .percent
            case "!": kind = .bang
            case "?": kind = .question
            case "(": kind = .lparen
            case ")": kind = .rparen
            case "{": kind = .lbrace
            case "}": kind = .rbrace
            case "[": kind = .lbracket
            case "]": kind = .rbracket
            case ",": kind = .comma
            case ":": kind = .colon
            case ";": kind = .semicolon
            case ".": kind = .dot
            default:
                throw SwiftLexError(message: "Unexpected character '\(ch)'", location: loc)
            }
            tokens.append(SwiftToken(kind: kind, text: String(ch), location: loc, precededByNewline: hadNewline))
        }
    }

    private func keywordKind(_ word: String) -> SwiftTokenKind? {
        switch word {
        case "import": .kwImport
        case "struct": .kwStruct
        case "class": .kwClass
        case "actor": .kwActor
        case "enum": .kwEnum
        case "case": .kwCase
        case "default": .kwDefault
        case "var": .kwVar
        case "let": .kwLet
        case "func": .kwFunc
        case "mutating": .kwMutating
        case "async": .kwAsync
        case "await": .kwAwait
        case "throws": .kwThrows
        case "try": .kwTry
        case "public": .kwPublic
        case "private": .kwPrivate
        case "internal": .kwInternal
        case "fileprivate": .kwFileprivate
        case "static": .kwStatic
        case "nonisolated": .kwNonisolated
        case "if": .kwIf
        case "else": .kwElse
        case "guard": .kwGuard
        case "switch": .kwSwitch
        case "return": .kwReturn
        case "in": .kwIn
        case "for": .kwFor
        case "while": .kwWhile
        case "true": .kwTrue
        case "false": .kwFalse
        case "nil": .kwNil
        case "self": .kwSelf
        default: nil
        }
    }
}
