import Foundation

public struct TLAParseError: Error, CustomStringConvertible, Sendable {
    public let message: String
    public let location: SourceLocation

    public var description: String {
        "TLA+ parse error at \(location): \(message)"
    }
}

/// Recursive-descent + Pratt parser for TLA+ modules and expressions,
/// including column-aligned bulleted `/\` and `\/` conjunction/disjunction lists.
public struct TLAParser: Sendable {
    private let tokens: [TLAToken]
    private var pos: Int = 0
    /// Stack of active bulleted list columns for TLA+ indentation-sensitive `/\` and `\/`.
    private var bulletColumns: [Int] = []

    public init(tokens: [TLAToken]) {
        self.tokens = tokens
    }

    public static func parseModule(_ source: String) throws -> TLAModule {
        var lexer = TLALexer(source)
        let tokens = try lexer.tokenize()
        var parser = Self(tokens: tokens)
        return try parser.parseModule()
    }

    public static func parseExpression(_ source: String) throws -> TLAExpr {
        var lexer = TLALexer(source)
        let tokens = try lexer.tokenize()
        var parser = Self(tokens: tokens)
        let expr = try parser.parseExpr()
        if parser.current.kind != .eof {
            throw TLAParseError(
                message: "Unexpected trailing token '\(parser.current.text)'", location: parser.current.location
            )
        }
        return expr
    }

    private static let eofFallback = TLAToken(kind: .eof, text: "", location: SourceLocation(line: 1, column: 1))

    private var current: TLAToken {
        pos < tokens.count ? tokens[pos] : (tokens.last ?? Self.eofFallback)
    }

    private func peek(_ offset: Int = 1) -> TLAToken {
        let idx = pos + offset
        return idx < tokens.count ? tokens[idx] : (tokens.last ?? Self.eofFallback)
    }

    @discardableResult
    private mutating func advance() -> TLAToken {
        let tok = current
        if pos < tokens.count - 1 {
            pos += 1
        }
        return tok
    }

    @discardableResult
    private mutating func expect(_ kind: TLATokenKind, _ message: String? = nil) throws -> TLAToken {
        if current.kind == kind {
            return advance()
        }
        throw TLAParseError(
            message: message ?? "Expected \(kind), got '\(current.text)'",
            location: current.location
        )
    }

    private mutating func expectIdent(_ context: String = "identifier") throws -> String {
        if case .ident(let name) = current.kind {
            advance()
            return name
        }
        throw TLAParseError(message: "Expected \(context), got '\(current.text)'", location: current.location)
    }

    private var minAllowedColumn: Int {
        bulletColumns.last ?? 0
    }

    // MARK: - Module Parsing

    public mutating func parseModule() throws -> TLAModule {
        // Skip anything before ---- MODULE (standard TLA+ ignores prose before module header)
        while current.kind != .moduleStart, current.kind != .eof {
            advance()
        }
        try expect(.moduleStart, "Expected '----' module header")
        try expect(.kwModule, "Expected 'MODULE' keyword")
        let moduleName = try expectIdent("module name")
        try expect(.moduleStart, "Expected closing '----' in module header")

        var extends: [String] = []
        var constants: [String] = []
        var variables: [String] = []
        var definitions: [TLADefinition] = []
        var assumptions: [TLAExpr] = []

        while current.kind != .moduleEnd, current.kind != .eof {
            switch current.kind {
            case .moduleStart:
                // Horizontal separator `----` inside a module is allowed as visual divider
                advance()
            case .kwExtends:
                advance()
                try extends.append(contentsOf: parseIdentList())
            case .kwConstant, .kwConstants:
                advance()
                try constants.append(contentsOf: parseIdentList())
            case .kwVariable, .kwVariables:
                advance()
                try variables.append(contentsOf: parseIdentList())
            case .kwAssume:
                advance()
                try assumptions.append(parseExpr())
            case .kwLocal:
                advance()
                try definitions.append(parseDefinition(isLocal: true))
            case .ident:
                try definitions.append(parseDefinition(isLocal: false))
            default:
                throw TLAParseError(
                    message: "Unexpected token '\(current.text)' at top level of module",
                    location: current.location
                )
            }
        }

        if current.kind == .moduleEnd {
            advance()
        }

        return TLAModule(
            name: moduleName,
            extends: extends,
            constants: constants,
            variables: variables,
            definitions: definitions,
            assumptions: assumptions
        )
    }

    private mutating func parseIdentList() throws -> [String] {
        var result: [String] = try [expectIdent()]
        while current.kind == .comma {
            advance()
            try result.append(expectIdent())
        }
        return result
    }

    private mutating func parseDefinition(isLocal: Bool) throws -> TLADefinition {
        let loc = current.location
        let name = try expectIdent("definition name")
        var params: [String] = []
        if current.kind == .lparen {
            advance()
            if current.kind != .rparen {
                params = try parseIdentList()
            }
            try expect(.rparen)
        }
        try expect(.defEq, "Expected '==' in definition of '\(name)'")
        let body = try parseExpr()
        return TLADefinition(name: name, params: params, body: body, isLocal: isLocal, location: loc)
    }

    // MARK: - Expression Parsing

    public mutating func parseExpr(minPrecedence: Int = 1) throws -> TLAExpr {
        // Bulleted conjunction / disjunction list:
        //   /\ e1
        //   /\ e2
        if current.kind == .land || current.kind == .lor {
            return try parseBulletedList()
        }

        var lhs = try parsePrefix()

        while true {
            // Stop infix parsing if the next token violates an active bullet column
            if current.location.column <= minAllowedColumn && isLikelyBulletEnd() {
                break
            }
            // Stop if we hit a new top-level definition (`Name ==` or `Name(x) ==`)
            if isStartOfDefinition() {
                break
            }

            // Postfix indexing f[x], field access r.f, and prime x'
            if current.kind == .lbracket {
                advance()
                let args = try parseExprList(until: .rbracket)
                try expect(.rbracket)
                lhs = .index(lhs, args)
                continue
            }
            if current.kind == .dot {
                advance()
                let fieldName = try expectIdent("record field name")
                lhs = .field(lhs, fieldName)
                continue
            }
            if current.kind == .prime {
                advance()
                if case .identifier(let name) = lhs {
                    lhs = .primed(name)
                } else {
                    throw TLAParseError(
                        message: "Prime (') is only supported on variable identifiers", location: current.location
                    )
                }
                continue
            }

            guard let info = infixOperator(current.kind), info.prec >= minPrecedence else {
                break
            }

            // If we are inside a bulleted list and this `/\` or `\/` is at the bullet column, it's the next bullet
            // item, not an infix op!
            if current.kind == .land || current.kind == .lor,
               let activeCol = bulletColumns.last,
               current.location.column <= activeCol {
                break
            }

            advance()
            let nextMin = info.rightAssoc ? info.prec : info.prec + 1
            let rhs = try parseExpr(minPrecedence: nextMin)
            lhs = .binary(info.op, lhs, rhs)
        }

        return lhs
    }

    private func isLikelyBulletEnd() -> Bool {
        switch current.kind {
        case .land, .lor, .moduleEnd, .moduleStart, .eof, .kwIn, .kwElse, .kwThen, .kwOther:
            true
        default:
            false
        }
    }

    private func isStartOfDefinition() -> Bool {
        guard case .ident = current.kind else { return false }
        if peek(1).kind == .defEq { return true }
        if peek(1).kind == .lparen {
            // Look ahead for `ident(a, b) ==`
            var offset = 2
            while true {
                let tok = peek(offset)
                if tok.kind == .eof { return false }
                if tok.kind == .rparen {
                    return peek(offset + 1).kind == .defEq
                }
                if case .ident = tok.kind {
                    offset += 1
                } else if tok.kind == .comma {
                    offset += 1
                } else {
                    return false
                }
            }
        }
        return false
    }

    private mutating func parseBulletedList() throws -> TLAExpr {
        let kind = current.kind
        let col = current.location.column
        var items: [TLAExpr] = []

        bulletColumns.append(col)
        defer { bulletColumns.removeLast() }

        while current.kind == kind, current.location.column == col {
            advance()
            try items.append(parseExpr())
        }

        if items.count == 1 {
            return items[0]
        }
        return kind == .land ? .conj(items) : .disj(items)
    }

    private mutating func parsePrefix() throws -> TLAExpr {
        let tok = current
        switch tok.kind {
        case .kwTrue:
            advance()
            return .bool(true)
        case .kwFalse:
            advance()
            return .bool(false)
        case .int(let n):
            advance()
            return .int(n)
        case .string(let s):
            advance()
            return .string(s)
        case .at:
            advance()
            return .at
        case .lnot:
            advance()
            return try .unary(.not, parseExpr(minPrecedence: 14))
        case .minus:
            advance()
            // In TLA+, unary `-` binds looser than `*`, `\div`, `%`, `^` (prec 12–13) and tighter than `+`, `-` (11).
            return try .unary(.negate, parseExpr(minPrecedence: 12))
        case .kwDomain:
            advance()
            return try .unary(.domain, parseExpr(minPrecedence: 14))
        case .kwSubset:
            advance()
            return try .unary(.subset, parseExpr(minPrecedence: 14))
        case .kwUnion:
            advance()
            return try .unary(.union, parseExpr(minPrecedence: 14))
        case .kwEnabled:
            advance()
            return try .unary(.enabled, parseExpr(minPrecedence: 14))
        case .always:
            advance()
            return try .unary(.always, parseExpr(minPrecedence: 14))
        case .eventually:
            advance()
            return try .unary(.eventually, parseExpr(minPrecedence: 14))
        case .kwUnchanged:
            advance()
            return try parseUnchanged()
        case .kwWF, .kwSF:
            let isWeak = tok.kind == .kwWF
            advance()
            let vars = try parseSubscriptExpr()
            try expect(.lparen, "Expected '(' after \(isWeak ? "WF_" : "SF_") subscript")
            let action = try parseExpr()
            try expect(.rparen)
            return isWeak ? .weakFairness(vars: vars, action: action) : .strongFairness(vars: vars, action: action)
        case .kwIf:
            return try parseIfThenElse()
        case .kwCase:
            return try parseCase()
        case .kwLet:
            return try parseLetIn()
        case .forall:
            return try parseQuantifier(isForall: true)
        case .exists:
            return try parseQuantifier(isForall: false)
        case .kwChoose:
            return try parseChoose()
        case .lparen:
            advance()
            // Reset bullet column barrier inside explicit parentheses
            bulletColumns.append(0)
            defer { bulletColumns.removeLast() }
            let expr = try parseExpr()
            try expect(.rparen)
            // `(A \X B) \X C` is a set of pairs-with-a-pair, unlike the flat n-ary `A \X B \X C`. Keep the grouping
            // visible to the evaluator with an empty LET wrapper (formatted back as plain parentheses).
            if case .binary(.cartesian, _, _) = expr {
                return .letIn(definitions: [], body: expr)
            }
            return expr
        case .lbrace:
            return try parseSetExpr()
        case .langle:
            advance()
            bulletColumns.append(0)
            defer { bulletColumns.removeLast() }
            if current.kind == .rangle {
                advance()
                return .tuple([])
            }
            let elems = try parseExprList(until: .rangle)
            try expect(.rangle)
            // Check for `<<A>>_v` or `<<A>>_<<x, y>>` action expression
            if elems.count == 1, case .ident(let sub) = current.kind, sub.hasPrefix("_") {
                advance()
                let varName = String(sub.dropFirst())
                if varName.isEmpty {
                    let vars = try parseSubscriptExpr()
                    return .angleAction(action: elems[0], vars: vars)
                }
                return .angleAction(action: elems[0], vars: .identifier(varName))
            }
            return .tuple(elems)
        case .lbracket:
            return try parseBracketExpr()
        case .ident(let name):
            advance()
            // Operator application: Op(arg1, arg2)
            if current.kind == .lparen {
                advance()
                bulletColumns.append(0)
                defer { bulletColumns.removeLast() }
                let args = current.kind == .rparen ? [] : try parseExprList(until: .rparen)
                try expect(.rparen)
                return .apply(.identifier(name), args)
            }
            return .identifier(name)
        default:
            throw TLAParseError(message: "Unexpected token '\(tok.text)' in expression", location: tok.location)
        }
    }

    private mutating func parseSubscriptExpr() throws -> TLAExpr {
        if current.kind == .langle {
            advance()
            let elems = try parseExprList(until: .rangle)
            try expect(.rangle)
            return .tuple(elems)
        }
        let name = try expectIdent("subscript variable")
        return .identifier(name)
    }

    private mutating func parseUnchanged() throws -> TLAExpr {
        if current.kind == .langle {
            advance()
            var names: [String] = []
            if current.kind != .rangle {
                try names.append(expectIdent("variable name"))
                while current.kind == .comma {
                    advance()
                    try names.append(expectIdent("variable name"))
                }
            }
            try expect(.rangle)
            return .unchanged(names)
        } else {
            let name = try expectIdent("variable name")
            return .unchanged([name])
        }
    }

    private mutating func parseIfThenElse() throws -> TLAExpr {
        try expect(.kwIf)
        let cond = try parseExpr()
        try expect(.kwThen, "Expected 'THEN' in IF expression")
        let thenBranch = try parseExpr()
        try expect(.kwElse, "Expected 'ELSE' in IF expression")
        let elseBranch = try parseExpr()
        return .ifThenElse(condition: cond, thenBranch: thenBranch, elseBranch: elseBranch)
    }

    private mutating func parseCase() throws -> TLAExpr {
        try expect(.kwCase)
        var arms: [TLACaseArm] = []
        var other: TLAExpr?

        while true {
            if current.kind == .kwOther {
                advance()
                try expect(.arrow, "Expected '->' after OTHER")
                other = try parseExpr()
                break
            }
            let cond = try parseExpr()
            try expect(.arrow, "Expected '->' in CASE arm")
            let body = try parseExpr()
            arms.append(TLACaseArm(condition: cond, body: body))

            if current.kind == .always {
                // `[]` is used as the CASE arm separator in TLA+
                advance()
                continue
            }
            break
        }
        return .case(arms: arms, other: other)
    }

    private mutating func parseLetIn() throws -> TLAExpr {
        try expect(.kwLet)
        var defs: [TLADefinition] = []
        do {
            bulletColumns.append(0)
            defer { bulletColumns.removeLast() }
            while current.kind != .kwIn, current.kind != .eof {
                try defs.append(parseDefinition(isLocal: true))
            }
            try expect(.kwIn, "Expected 'IN' after LET definitions")
        }
        let body = try parseExpr()
        return .letIn(definitions: defs, body: body)
    }

    private mutating func parseQuantifier(isForall: Bool) throws -> TLAExpr {
        advance() // \A or \E
        let bounds = try parseQuantifierBounds()
        try expect(.colon, "Expected ':' after quantifier bindings")
        let body = try parseExpr()
        return isForall ? .forall(bounds: bounds, body: body) : .exists(bounds: bounds, body: body)
    }

    private mutating func parseQuantifierBounds() throws -> [TLAQuantifierBound] {
        var bounds: [TLAQuantifierBound] = []
        while true {
            var names = try [expectIdent("bound variable")]
            while current.kind == .comma {
                // Distinguish `x, y \in S` from `x \in S, y \in T`
                if peek(1).kind == .ident("") || isIdentToken(peek(1)) {
                    // Check if there is an `\in` after the current name or later
                    if isNextCommaPartOfSameBound() {
                        advance()
                        try names.append(expectIdent("bound variable"))
                    } else {
                        break
                    }
                } else {
                    break
                }
            }
            try expect(.opIn, "Expected '\\in' in quantifier binding")
            let domain = try parseExpr(minPrecedence: 5)
            bounds.append(TLAQuantifierBound(names: names, domain: domain))
            if current.kind == .comma {
                advance()
                continue
            }
            break
        }
        return bounds
    }

    private func isIdentToken(_ tok: TLAToken) -> Bool {
        if case .ident = tok.kind { return true }
        return false
    }

    private func isNextCommaPartOfSameBound() -> Bool {
        // Scan forward: if we see `, ident ... \in` before seeing `\in`, it's same bound
        var offset = 0
        while true {
            let tok = peek(offset)
            if tok.kind == .comma {
                offset += 1
                if isIdentToken(peek(offset)) {
                    offset += 1
                } else {
                    return false
                }
            } else if tok.kind == .opIn {
                return true
            } else {
                return false
            }
        }
    }

    private mutating func parseChoose() throws -> TLAExpr {
        try expect(.kwChoose)
        let variable = try expectIdent("CHOOSE variable")
        var domain: TLAExpr?
        if current.kind == .opIn {
            advance()
            domain = try parseExpr(minPrecedence: 5)
        }
        try expect(.colon, "Expected ':' in CHOOSE expression")
        let predicate = try parseExpr()
        return .choose(variable: variable, domain: domain, predicate: predicate)
    }

    private mutating func parseSetExpr() throws -> TLAExpr {
        try expect(.lbrace)
        bulletColumns.append(0)
        defer { bulletColumns.removeLast() }

        if current.kind == .rbrace {
            advance()
            return .setLiteral([])
        }

        // Check for set filter: `{x \in S : P}`
        if case .ident(let varName) = current.kind, peek(1).kind == .opIn {
            let savedPos = pos
            advance() // ident
            advance() // \in
            let domain = try parseExpr()
            if current.kind == .colon {
                advance()
                let pred = try parseExpr()
                try expect(.rbrace)
                return .setFilter(variable: varName, domain: domain, predicate: pred)
            }
            // Otherwise backtrack (it could be `{x \in S}` a singleton boolean set)
            pos = savedPos
        }

        let first = try parseExpr()

        // Check for set map: `{e : x \in S}`
        if current.kind == .colon {
            advance()
            let bounds = try parseQuantifierBounds()
            try expect(.rbrace)
            return .setMap(expr: first, bounds: bounds)
        }

        var elems = [first]
        while current.kind == .comma {
            advance()
            try elems.append(parseExpr())
        }
        try expect(.rbrace)
        return .setLiteral(elems)
    }

    private mutating func parseBracketExpr() throws -> TLAExpr {
        try expect(.lbracket)
        bulletColumns.append(0)
        defer { bulletColumns.removeLast() }

        // 1. Record literal `[a |-> e1, b |-> e2]`
        if case .ident(let firstKey) = current.kind, peek(1).kind == .mapsTo {
            var fields: [TLARecordField] = []
            advance(); advance()
            try fields.append(TLARecordField(firstKey, parseExpr()))
            while current.kind == .comma {
                advance()
                let k = try expectIdent("record field")
                try expect(.mapsTo)
                try fields.append(TLARecordField(k, parseExpr()))
            }
            try expect(.rbracket)
            return .recordLiteral(fields)
        }

        // 2. Record set `[a : S, b : T]`
        if case .ident(let firstKey) = current.kind, peek(1).kind == .colon {
            var fields: [TLARecordField] = []
            advance(); advance()
            try fields.append(TLARecordField(firstKey, parseExpr()))
            while current.kind == .comma {
                advance()
                let k = try expectIdent("record field")
                try expect(.colon)
                try fields.append(TLARecordField(k, parseExpr()))
            }
            try expect(.rbracket)
            return .recordSet(fields)
        }

        // 3. Function literal `[x \in S |-> body]` or `[x, y \in S |-> body]`
        if case .ident = current.kind, peek(1).kind == .opIn || peek(1).kind == .comma {
            let savedPos = pos
            if let bounds = try? parseQuantifierBounds(), current.kind == .mapsTo {
                advance()
                let body = try parseExpr()
                try expect(.rbracket)
                return .funcLiteral(bounds: bounds, body: body)
            }
            pos = savedPos
        }

        // Parse leading expression for:
        // 4. `[f EXCEPT ![k] = v, ...]`
        // 5. `[S -> T]`
        // 6. `[A]_v`
        let expr = try parseExpr()

        if current.kind == .kwExcept {
            advance()
            var updates: [TLAExceptUpdate] = []
            while true {
                try expect(.bang, "Expected '!' in EXCEPT clause")
                var path: [TLAExceptPathElement] = []
                while current.kind == .lbracket || current.kind == .dot {
                    if current.kind == .lbracket {
                        advance()
                        let idxs = try parseExprList(until: .rbracket)
                        try expect(.rbracket)
                        path.append(.index(idxs))
                    } else {
                        advance()
                        let f = try expectIdent("field name")
                        path.append(.field(f))
                    }
                }
                try expect(.eq, "Expected '=' in EXCEPT update")
                let val = try parseExpr()
                updates.append(TLAExceptUpdate(path: path, value: val))
                if current.kind == .comma {
                    advance()
                    continue
                }
                break
            }
            try expect(.rbracket)
            return .except(base: expr, updates: updates)
        }

        if current.kind == .arrow {
            advance()
            let codomain = try parseExpr()
            try expect(.rbracket)
            return .funcSet(domain: expr, codomain: codomain)
        }

        try expect(.rbracket)
        // Check for `[A]_v` or `[A]_<<x, y>>`
        if case .ident(let sub) = current.kind, sub.hasPrefix("_") {
            advance()
            let varName = String(sub.dropFirst())
            if varName.isEmpty {
                let vars = try parseSubscriptExpr()
                return .stutterAction(action: expr, vars: vars)
            }
            return .stutterAction(action: expr, vars: .identifier(varName))
        }
        throw TLAParseError(
            message: "Unexpected bracket expression; expected EXCEPT, ->, or _vars subscript",
            location: current.location
        )
    }

    private mutating func parseExprList(until endKind: TLATokenKind) throws -> [TLAExpr] {
        var exprs: [TLAExpr] = []
        if current.kind == endKind { return exprs }
        try exprs.append(parseExpr())
        while current.kind == .comma {
            advance()
            try exprs.append(parseExpr())
        }
        return exprs
    }

    private struct InfixOpInfo {
        let op: TLABinaryOp
        let prec: Int
        let rightAssoc: Bool
    }

    private func infixOperator(_ kind: TLATokenKind) -> InfixOpInfo? {
        switch kind {
        case .leadsTo: InfixOpInfo(op: .leadsTo, prec: 1, rightAssoc: false)
        case .implies: InfixOpInfo(op: .implies, prec: 2, rightAssoc: true)
        case .iff: InfixOpInfo(op: .iff, prec: 2, rightAssoc: false)
        case .lor: InfixOpInfo(op: .or, prec: 3, rightAssoc: false)
        case .land: InfixOpInfo(op: .and, prec: 4, rightAssoc: false)
        case .eq: InfixOpInfo(op: .eq, prec: 5, rightAssoc: false)
        case .neq: InfixOpInfo(op: .neq, prec: 5, rightAssoc: false)
        case .lt: InfixOpInfo(op: .lt, prec: 5, rightAssoc: false)
        case .lte: InfixOpInfo(op: .lte, prec: 5, rightAssoc: false)
        case .gt: InfixOpInfo(op: .gt, prec: 5, rightAssoc: false)
        case .gte: InfixOpInfo(op: .gte, prec: 5, rightAssoc: false)
        case .opIn: InfixOpInfo(op: .in, prec: 5, rightAssoc: false)
        case .opNotIn: InfixOpInfo(op: .notIn, prec: 5, rightAssoc: false)
        case .subseteq: InfixOpInfo(op: .subseteq, prec: 5, rightAssoc: false)
        case .mergeFunc: InfixOpInfo(op: .mergeFunc, prec: 6, rightAssoc: false)
        case .mapTo: InfixOpInfo(op: .mapTo, prec: 7, rightAssoc: false)
        case .cup: InfixOpInfo(op: .cup, prec: 8, rightAssoc: false)
        case .cap: InfixOpInfo(op: .cap, prec: 8, rightAssoc: false)
        case .setMinus: InfixOpInfo(op: .setMinus, prec: 8, rightAssoc: false)
        case .dotDot: InfixOpInfo(op: .dotDot, prec: 9, rightAssoc: false)
        case .cartesian: InfixOpInfo(op: .cartesian, prec: 10, rightAssoc: false)
        case .concat: InfixOpInfo(op: .concat, prec: 10, rightAssoc: false)
        case .plus: InfixOpInfo(op: .add, prec: 11, rightAssoc: false)
        case .minus: InfixOpInfo(op: .sub, prec: 11, rightAssoc: false)
        case .star: InfixOpInfo(op: .mul, prec: 12, rightAssoc: false)
        case .div: InfixOpInfo(op: .div, prec: 12, rightAssoc: false)
        case .percent: InfixOpInfo(op: .mod, prec: 12, rightAssoc: false)
        case .caret: InfixOpInfo(op: .pow, prec: 13, rightAssoc: true)
        default: nil
        }
    }
}
