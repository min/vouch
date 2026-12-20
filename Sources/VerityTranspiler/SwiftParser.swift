import Foundation
import VerityCore

public struct SwiftParseError: Error, CustomStringConvertible, Sendable {
    public let message: String
    public let location: SourceLocation

    public var description: String {
        "Swift parse error at \(location): \(message)"
    }
}

/// Recursive-descent parser for the Swift formal-verification subset
/// (top-level vars/funcs, structs, actors, enums, async/await, guard/if/switch, closures, choose/either).
public struct SwiftParser: Sendable {
    private let tokens: [SwiftToken]
    private var pos: Int = 0
    private var allowTrailingClosure: Bool = true

    public init(tokens: [SwiftToken]) {
        self.tokens = tokens
    }

    public static func parse(_ source: String, moduleName: String = "Spec") throws -> SwiftSpecFile {
        var lexer = SwiftLexer(source)
        let tokens = try lexer.tokenize()
        var parser = Self(tokens: tokens)
        return try parser.parseFile(moduleName: moduleName)
    }

    private static let eofFallback = SwiftToken(
        kind: .eof, text: "", location: SourceLocation(line: 1, column: 1), precededByNewline: false
    )

    private var current: SwiftToken {
        pos < tokens.count ? tokens[pos] : (tokens.last ?? Self.eofFallback)
    }

    private func peek(_ offset: Int = 1) -> SwiftToken {
        let idx = pos + offset
        return idx < tokens.count ? tokens[idx] : (tokens.last ?? Self.eofFallback)
    }

    @discardableResult
    private mutating func advance() -> SwiftToken {
        let t = current
        if pos < tokens.count - 1 { pos += 1 }
        return t
    }

    @discardableResult
    private mutating func expect(_ kind: SwiftTokenKind, _ msg: String? = nil) throws -> SwiftToken {
        if current.kind == kind { return advance() }
        throw SwiftParseError(message: msg ?? "Expected \(kind), got '\(current.text)'", location: current.location)
    }

    private mutating func expectIdent(_ context: String = "identifier") throws -> String {
        if case .ident(let n) = current.kind {
            advance()
            return n
        }
        throw SwiftParseError(message: "Expected \(context), got '\(current.text)'", location: current.location)
    }

    private mutating func skipModifiers() -> (isMutating: Bool, isStatic: Bool) {
        var isMutating = false
        var isStatic = false
        while true {
            switch current.kind {
            case .kwPublic, .kwPrivate, .kwInternal, .kwFileprivate, .kwNonisolated:
                advance()
            case .kwMutating:
                isMutating = true
                advance()
            case .kwStatic:
                isStatic = true
                advance()
            default:
                return (isMutating, isStatic)
            }
        }
    }

    private mutating func parseAttributes() throws -> [SwiftAttribute] {
        var attrs: [SwiftAttribute] = []
        while current.kind == .at {
            advance()
            let name = try expectIdent("attribute name")
            var args: [SwiftExpr] = []
            if current.kind == .lparen {
                advance()
                if current.kind != .rparen {
                    try args.append(parseExpr())
                    while current.kind == .comma {
                        advance()
                        try args.append(parseExpr())
                    }
                }
                try expect(.rparen)
            }
            attrs.append(SwiftAttribute(name: name, args: args))
        }
        return attrs
    }

    // MARK: - Top-Level File Parsing

    public mutating func parseFile(moduleName: String) throws -> SwiftSpecFile {
        var file = SwiftSpecFile(moduleName: moduleName)

        while current.kind != .eof {
            if current.kind == .semicolon { advance(); continue }
            if current.kind == .kwImport {
                advance()
                _ = try expectIdent("module name")
                while current.kind == .dot {
                    advance()
                    _ = try expectIdent("submodule name")
                }
                continue
            }

            let attrs = try parseAttributes()
            let (isMutating, _) = skipModifiers()

            switch current.kind {
            case .kwEnum:
                try file.enums.append(parseEnumDecl())
            case .kwStruct, .kwClass, .kwActor:
                try file.types.append(parseTypeDecl(attributes: attrs))
            case .kwVar, .kwLet:
                let member = try parseVarOrComputedDecl(attributes: attrs)
                switch member {
                case .stored(let v): file.topLevelVars.append(v)
                case .computed(let c):
                    // Represent top-level computed var as zero-arg func returning its body
                    file.topLevelFuncs.append(
                        SwiftFuncDecl(
                            name: c.name,
                            params: [],
                            returnType: c.typeName,
                            isMutating: false,
                            isAsync: false,
                            body: c.body,
                            attributes: c.attributes,
                            location: c.location
                        )
                    )
                }
            case .kwFunc:
                try file.topLevelFuncs.append(parseFuncDecl(isMutating: isMutating, attributes: attrs))
            default:
                throw SwiftParseError(
                    message: "Unexpected token '\(current.text)' at top level",
                    location: current.location
                )
            }
        }
        return file
    }

    private mutating func parseEnumDecl() throws -> SwiftEnumDecl {
        try expect(.kwEnum)
        let name = try expectIdent("enum name")
        // Optional inheritance `: String, Hashable`
        if current.kind == .colon {
            advance()
            skipTypeListUntilBrace()
        }
        try expect(.lbrace)
        var cases: [String] = []
        while current.kind != .rbrace, current.kind != .eof {
            if current.kind == .kwCase {
                advance()
                try cases.append(expectIdent("enum case"))
                while current.kind == .comma {
                    advance()
                    try cases.append(expectIdent("enum case"))
                }
            } else {
                advance()
            }
        }
        try expect(.rbrace)
        return SwiftEnumDecl(name: name, cases: cases)
    }

    private mutating func skipTypeListUntilBrace() {
        while current.kind != .lbrace, current.kind != .eof {
            advance()
        }
    }

    private mutating func parseTypeDecl(attributes: [SwiftAttribute]) throws -> SwiftTypeDecl {
        let kind: SwiftTypeKind
        switch current.kind {
        case .kwStruct: kind = .struct
        case .kwClass: kind = .class
        case .kwActor: kind = .actor
        default:
            throw SwiftParseError(message: "Expected struct/class/actor", location: current.location)
        }
        advance()
        let name = try expectIdent("type name")
        if current.kind == .colon {
            advance()
            skipTypeListUntilBrace()
        }
        try expect(.lbrace)

        var vars: [SwiftVarDecl] = []
        var computedVars: [SwiftComputedVarDecl] = []
        var funcs: [SwiftFuncDecl] = []
        var nestedEnums: [SwiftEnumDecl] = []

        while current.kind != .rbrace, current.kind != .eof {
            if current.kind == .semicolon { advance(); continue }
            let memberAttrs = try parseAttributes()
            let (isMutating, _) = skipModifiers()

            switch current.kind {
            case .kwEnum:
                try nestedEnums.append(parseEnumDecl())
            case .kwVar, .kwLet:
                let member = try parseVarOrComputedDecl(attributes: memberAttrs)
                switch member {
                case .stored(let v): vars.append(v)
                case .computed(let c): computedVars.append(c)
                }
            case .kwFunc:
                try funcs.append(parseFuncDecl(isMutating: isMutating, attributes: memberAttrs))
            default:
                throw SwiftParseError(
                    message: "Unexpected token '\(current.text)' inside \(kind.rawValue) '\(name)'",
                    location: current.location
                )
            }
        }

        try expect(.rbrace)
        return SwiftTypeDecl(
            kind: kind,
            name: name,
            attributes: attributes,
            vars: vars,
            computedVars: computedVars,
            funcs: funcs,
            nestedEnums: nestedEnums
        )
    }

    private enum VarMember {
        case stored(SwiftVarDecl)
        case computed(SwiftComputedVarDecl)
    }

    private mutating func parseVarOrComputedDecl(attributes: [SwiftAttribute]) throws -> VarMember {
        let loc = current.location
        let isLet = current.kind == .kwLet
        advance()
        let name = try expectIdent("variable name")

        var typeName: String?
        if current.kind == .colon {
            advance()
            typeName = try parseTypeName()
        }

        // Computed property `{ ... }`
        if !isLet, current.kind == .lbrace {
            let body = try parseBlock()
            return .computed(
                SwiftComputedVarDecl(
                    name: name,
                    typeName: typeName ?? "Bool",
                    body: body,
                    attributes: attributes,
                    location: loc
                )
            )
        }

        var initializer: SwiftExpr?
        if current.kind == .eq {
            advance()
            initializer = try parseExpr()
        }
        return .stored(
            SwiftVarDecl(
                name: name,
                isLet: isLet,
                typeName: typeName,
                initializer: initializer,
                attributes: attributes,
                location: loc
            )
        )
    }

    private mutating func parseTypeName() throws -> String {
        var result = ""
        if current.kind == .lbracket {
            advance()
            let inner = try parseTypeName()
            if current.kind == .colon {
                advance()
                let valType = try parseTypeName()
                try expect(.rbracket)
                result = "[\(inner): \(valType)]"
            } else {
                try expect(.rbracket)
                result = "[\(inner)]"
            }
        } else {
            result = try expectIdent("type name")
            if current.kind == .lt {
                advance()
                var generics: [String] = try [parseTypeName()]
                while current.kind == .comma {
                    advance()
                    try generics.append(parseTypeName())
                }
                try expect(.gt)
                result += "<\(generics.joined(separator: ", "))>"
            }
        }
        if current.kind == .question {
            advance()
            result += "?"
        }
        return result
    }

    private mutating func parseFuncDecl(isMutating: Bool, attributes: [SwiftAttribute]) throws -> SwiftFuncDecl {
        let loc = current.location
        try expect(.kwFunc)
        let name = try expectIdent("function name")
        try expect(.lparen)
        var params: [SwiftParam] = []
        if current.kind != .rparen {
            try params.append(parseParam())
            while current.kind == .comma {
                advance()
                try params.append(parseParam())
            }
        }
        try expect(.rparen)

        var isAsync = false
        while current.kind == .kwAsync || current.kind == .kwThrows {
            if current.kind == .kwAsync { isAsync = true }
            advance()
        }

        var returnType: String?
        if current.kind == .arrow {
            advance()
            returnType = try parseTypeName()
        }

        let body = try parseBlock()
        return SwiftFuncDecl(
            name: name,
            params: params,
            returnType: returnType,
            isMutating: isMutating,
            isAsync: isAsync,
            body: body,
            attributes: attributes,
            location: loc
        )
    }

    private mutating func parseParam() throws -> SwiftParam {
        let first = try expectIdent("parameter name")
        var label: String? = first
        var name = first
        if case .ident(let internalName) = current.kind {
            advance()
            label = first == "_" ? nil : first
            name = internalName
        }
        var typeName: String?
        if current.kind == .colon {
            advance()
            typeName = try parseTypeName()
        }
        return SwiftParam(label: label, name: name, typeName: typeName)
    }

    // MARK: - Statement Parsing

    private mutating func parseBlock() throws -> [SwiftStmt] {
        try expect(.lbrace)
        var stmts: [SwiftStmt] = []
        while current.kind != .rbrace, current.kind != .eof {
            if current.kind == .semicolon { advance(); continue }
            try stmts.append(parseStmt())
        }
        try expect(.rbrace)
        return stmts
    }

    private mutating func parseStmt() throws -> SwiftStmt {
        switch current.kind {
        case .kwLet, .kwVar:
            let isLet = current.kind == .kwLet
            advance()
            let name = try expectIdent("local variable")
            if current.kind == .colon {
                advance()
                _ = try parseTypeName()
            }
            try expect(.eq, "Expected '=' in local declaration")
            let val = try parseExpr()
            return .varDecl(name: name, isLet: isLet, value: val)

        case .kwIf:
            return try parseIfStmt()

        case .kwGuard:
            advance()
            let cond = try parseConditionList()
            try expect(.kwElse, "Expected 'else' in guard statement")
            let elseBody = try parseBlock()
            return .guard(condition: cond, elseBody: elseBody)

        case .kwSwitch:
            return try parseSwitchStmt()

        case .kwReturn:
            advance()
            if current.kind == .rbrace || current.kind == .semicolon || current.precededByNewline {
                return .return(nil)
            }
            return try .return(parseExpr())

        case .kwAwait:
            advance()
            let e = try parseExpr()
            return .awaitStmt(label: describeAwaitExpr(e), expr: e)

        default:
            // Check for `either({ ... }, { ... })` non-deterministic choice statement
            if case .ident("either") = current.kind, peek(1).kind == .lparen {
                return try parseEitherStmt()
            }
            if let controlFlow = try parseUnmodelledControlFlow() {
                return controlFlow
            }

            let lhs = try parseExpr()
            switch current.kind {
            case .eq:
                advance()
                let value = try parseExpr()
                // `_ = expr` discards the value: keep only the evaluation (`_ = await f()` is a plain suspension).
                if case .identifier("_") = lhs {
                    if case .awaitExpr(let inner) = value {
                        return .awaitStmt(label: describeAwaitExpr(inner), expr: inner)
                    }
                    return .expr(value)
                }
                return .assign(target: lhs, op: .assign, value: value)
            case .plusEq:
                advance()
                return try .assign(target: lhs, op: .addAssign, value: parseExpr())
            case .minusEq:
                advance()
                return try .assign(target: lhs, op: .subAssign, value: parseExpr())
            case .starEq:
                advance()
                return try .assign(target: lhs, op: .mulAssign, value: parseExpr())
            default:
                if case .awaitExpr(let inner) = lhs {
                    return .awaitStmt(label: describeAwaitExpr(inner), expr: inner)
                }
                return .expr(lhs)
            }
        }
    }

    /// Handles control-flow keywords that are not part of the lexer's keyword set.
    ///
    /// `throw` ends the current call exactly like `return` (state mutated so far is kept). Everything else here has
    /// no sound translation, so it is rejected with a location instead of being parsed as a no-op identifier.
    private mutating func parseUnmodelledControlFlow() throws -> SwiftStmt? {
        guard case .ident(let word) = current.kind else { return nil }
        let loc = current.location
        let next = peek(1)
        switch word {
        case "throw" where !next.precededByNewline && next.kind != .rbrace && next.kind != .eof:
            advance()
            let thrown = try parseExpr()
            if SwiftASTWalk.containsAwait(thrown) {
                throw SwiftParseError(message: "'await' inside a 'throw' expression is not supported", location: loc)
            }
            return .return(nil)
        case "break", "continue", "fallthrough":
            guard next.precededByNewline || next.kind == .rbrace || next.kind == .semicolon || next.kind == .eof else { return nil }
            throw SwiftParseError(
                message: "'\(word)' is not supported by the verification subset "
                    + "(only a trailing 'break' at the end of a switch case is accepted)",
                location: loc
            )
        case "do", "defer", "repeat":
            guard next.kind == .lbrace else { return nil }
            throw SwiftParseError(
                message: "'\(word) { ... }' blocks are not supported by the verification subset; "
                    + "inline the statements (use 'try' without do/catch, and model error paths with 'either')",
                location: loc
            )
        default:
            return nil
        }
    }

    /// Parses the statements of one `case`/`default` body, accepting (and dropping) a trailing `break`.
    private mutating func parseSwitchCaseBody() throws -> [SwiftStmt] {
        var body: [SwiftStmt] = []
        while current.kind != .kwCase, current.kind != .kwDefault, current.kind != .rbrace, current.kind != .eof {
            if current.kind == .semicolon { advance(); continue }
            if case .ident("break") = current.kind {
                let next = peek(1).kind
                if next == .kwCase || next == .kwDefault || next == .rbrace {
                    advance()
                    continue
                }
            }
            try body.append(parseStmt())
        }
        return body
    }

    private mutating func parseEitherStmt() throws -> SwiftStmt {
        advance() // `either`
        try expect(.lparen)
        var branches: [[SwiftStmt]] = []
        while current.kind != .rparen, current.kind != .eof {
            let closure = try parseClosure()
            branches.append(closure.body)
            if current.kind == .comma {
                advance()
                continue
            }
            break
        }
        try expect(.rparen)
        return .either(branches)
    }

    private mutating func parseConditionList() throws -> SwiftExpr {
        let prev = allowTrailingClosure
        allowTrailingClosure = false
        defer { allowTrailingClosure = prev }

        var cond = try parseExpr()
        while current.kind == .comma {
            advance()
            let rhs = try parseExpr()
            cond = .binary("&&", cond, rhs)
        }
        return cond
    }

    private mutating func parseIfStmt() throws -> SwiftStmt {
        try expect(.kwIf)
        let cond = try parseConditionList()

        let thenBody = try parseBlock()
        var elseBody: [SwiftStmt] = []
        if current.kind == .kwElse {
            advance()
            if current.kind == .kwIf {
                elseBody = try [parseIfStmt()]
            } else {
                elseBody = try parseBlock()
            }
        }
        return .if(condition: cond, thenBody: thenBody, elseBody: elseBody)
    }

    private mutating func parseSwitchStmt() throws -> SwiftStmt {
        try expect(.kwSwitch)
        let prev = allowTrailingClosure
        allowTrailingClosure = false
        let subject = try parseExpr()
        allowTrailingClosure = prev
        try expect(.lbrace)

        var cases: [SwiftSwitchCase] = []
        while current.kind != .rbrace, current.kind != .eof {
            if current.kind == .kwCase {
                advance()
                var patterns = try [parseExpr()]
                while current.kind == .comma {
                    advance()
                    try patterns.append(parseExpr())
                }
                try expect(.colon)
                let body = try parseSwitchCaseBody()
                cases.append(SwiftSwitchCase(patterns: patterns, isDefault: false, body: body))
            } else if current.kind == .kwDefault {
                advance()
                try expect(.colon)
                let body = try parseSwitchCaseBody()
                cases.append(SwiftSwitchCase(patterns: [], isDefault: true, body: body))
            } else {
                throw SwiftParseError(message: "Expected 'case' or 'default' in switch", location: current.location)
            }
        }
        try expect(.rbrace)
        return .switch(subject: subject, cases: cases)
    }

    private func describeAwaitExpr(_ expr: SwiftExpr) -> String {
        switch expr {
        case .call(let callee, _, _):
            if case .identifier(let n) = callee { return n }
            if case .member(_, let m) = callee { return m }
            return "await"
        case .identifier(let n):
            return n
        default:
            return "await"
        }
    }

    // MARK: - Expression Parsing (Pratt)

    public mutating func parseExpr(minPrec: Int = 1) throws -> SwiftExpr {
        var lhs = try parsePrefix()

        while true {
            // Postfix: member `.foo`, subscript `[i]`, call `(...)`, trailing closure `{ ... }`
            if current.kind == .dot, !current.precededByNewline {
                advance()
                let member = try expectIdent("member name")
                lhs = .member(lhs, member)
                continue
            }
            if current.kind == .lbracket, !current.precededByNewline {
                advance()
                let idx = try parseExpr()
                try expect(.rbracket)
                lhs = .subscriptAccess(lhs, idx)
                continue
            }
            if current.kind == .lparen, !current.precededByNewline {
                advance()
                let args = try parseCallArgs()
                try expect(.rparen)
                var trailing: SwiftClosure?
                if allowTrailingClosure, current.kind == .lbrace, !current.precededByNewline {
                    trailing = try parseClosure()
                }
                lhs = .call(callee: lhs, args: args, trailingClosure: trailing)
                continue
            }
            if allowTrailingClosure, current.kind == .lbrace, !current.precededByNewline {
                let trailing = try parseClosure()
                lhs = .call(callee: lhs, args: [], trailingClosure: trailing)
                continue
            }

            // Ternary `cond ? a : b`
            if current.kind == .question, minPrec <= 2 {
                advance()
                let thenE = try parseExpr()
                try expect(.colon, "Expected ':' in ternary expression")
                let elseE = try parseExpr(minPrec: 2)
                lhs = .ternary(condition: lhs, thenExpr: thenE, elseExpr: elseE)
                continue
            }

            // Binary operators
            guard let (op, prec) = infixOp(current.kind), prec >= minPrec else {
                break
            }
            // Don't consume unary `-` on a new line as binary subtraction
            if current.precededByNewline, current.kind == .minus || current.kind == .plus {
                break
            }
            advance()
            let rhs = try parseExpr(minPrec: prec + 1)
            lhs = .binary(op, lhs, rhs)
        }

        return lhs
    }

    private mutating func parsePrefix() throws -> SwiftExpr {
        switch current.kind {
        case .kwTrue:
            advance(); return .bool(true)
        case .kwFalse:
            advance(); return .bool(false)
        case .kwNil:
            advance(); return .nilLiteral
        case .int(let n):
            advance(); return .int(n)
        case .string(let s):
            advance(); return .string(s)
        case .kwSelf:
            advance(); return .identifier("self")
        case .ident(let n):
            advance(); return .identifier(n)
        case .dot:
            advance()
            let caseName = try expectIdent("enum case")
            return .dotCase(caseName)
        case .bang:
            advance(); return try .unary("!", parseExpr(minPrec: 12))
        case .minus:
            advance(); return try .unary("-", parseExpr(minPrec: 12))
        case .kwTry:
            advance(); return try parsePrefix()
        case .kwAwait:
            advance(); return try .awaitExpr(parseExpr(minPrec: 11))
        case .lparen:
            advance()
            let prev = allowTrailingClosure
            allowTrailingClosure = true
            defer { allowTrailingClosure = prev }
            if current.kind == .rparen {
                advance(); return .tuple([])
            }
            let first = try parseExpr()
            if current.kind == .comma {
                var elems = [first]
                while current.kind == .comma {
                    advance()
                    try elems.append(parseExpr())
                }
                try expect(.rparen)
                return .tuple(elems)
            }
            try expect(.rparen)
            return first
        case .lbracket:
            return try parseBracketLiteral()
        case .lbrace:
            return try .closure(parseClosure())
        default:
            throw SwiftParseError(
                message: "Unexpected token '\(current.text)' in expression", location: current.location
            )
        }
    }

    private mutating func parseBracketLiteral() throws -> SwiftExpr {
        try expect(.lbracket)
        if current.kind == .rbracket {
            advance(); return .array([])
        }
        if current.kind == .colon {
            advance()
            try expect(.rbracket)
            return .dictionary([])
        }
        let first = try parseExpr()
        if current.kind == .colon {
            advance()
            let firstVal = try parseExpr()
            var pairs = [SwiftDictEntry(first, firstVal)]
            while current.kind == .comma {
                advance()
                if current.kind == .rbracket { break }
                let k = try parseExpr()
                try expect(.colon)
                let v = try parseExpr()
                pairs.append(SwiftDictEntry(k, v))
            }
            try expect(.rbracket)
            return .dictionary(pairs)
        }
        var elems = [first]
        while current.kind == .comma {
            advance()
            if current.kind == .rbracket { break }
            try elems.append(parseExpr())
        }
        try expect(.rbracket)
        return .array(elems)
    }

    private mutating func parseCallArgs() throws -> [SwiftCallArg] {
        var args: [SwiftCallArg] = []
        if current.kind == .rparen { return args }
        while true {
            var label: String?
            if isArgumentLabelToken(current.kind), peek(1).kind == .colon {
                label = current.text
                advance(); advance()
            }
            let val = try parseExpr()
            args.append(SwiftCallArg(label: label, value: val))
            if current.kind == .comma {
                advance()
                continue
            }
            break
        }
        return args
    }

    private func isArgumentLabelToken(_ kind: SwiftTokenKind) -> Bool {
        switch kind {
        case .ident, .kwIn, .kwFor, .kwDefault, .kwCase, .kwGuard, .kwIf, .kwElse, .kwWhile, .kwSwitch, .kwReturn,
             .kwVar, .kwLet, .kwFunc, .kwStruct, .kwClass, .kwActor, .kwEnum:
            true
        default:
            false
        }
    }

    private mutating func parseClosure() throws -> SwiftClosure {
        try expect(.lbrace)
        var params: [String] = []
        // Check for `{ x in ... }` or `{ x, y in ... }`
        let saved = pos
        if case .ident(let p1) = current.kind {
            var candidate = [p1]
            advance()
            while current.kind == .comma {
                advance()
                if case .ident(let p) = current.kind {
                    candidate.append(p)
                    advance()
                } else {
                    candidate = []
                    break
                }
            }
            if !candidate.isEmpty, current.kind == .kwIn {
                advance()
                params = candidate
            } else {
                pos = saved
            }
        }

        var stmts: [SwiftStmt] = []
        while current.kind != .rbrace, current.kind != .eof {
            if current.kind == .semicolon { advance(); continue }
            try stmts.append(parseStmt())
        }
        try expect(.rbrace)
        return SwiftClosure(params: params, body: stmts)
    }

    private func infixOp(_ kind: SwiftTokenKind) -> (String, Int)? {
        switch kind {
        case .orOr: ("||", 3)
        case .andAnd: ("&&", 4)
        case .eqEq: ("==", 5)
        case .notEq: ("!=", 5)
        case .lt: ("<", 5)
        case .lte: ("<=", 5)
        case .gt: (">", 5)
        case .gte: (">=", 5)
        case .closedRange: ("...", 6)
        case .halfOpenRange: ("..<", 6)
        case .plus: ("+", 7)
        case .minus: ("-", 7)
        case .star: ("*", 8)
        case .slash: ("/", 8)
        case .percent: ("%", 8)
        default: nil
        }
    }
}
