import Foundation

/// Read-only traversal helpers over the parsed Swift subset, used to validate a spec BEFORE lowering so that
/// constructs the transpiler cannot model are rejected instead of being silently dropped.
enum SwiftASTWalk {
    /// Visits every expression (including sub-expressions and closure bodies) reachable from `stmts`.
    static func forEachExpr(in stmts: [SwiftStmt], _ visit: (SwiftExpr) throws -> Void) rethrows {
        for stmt in stmts {
            try forEachExpr(in: stmt, visit)
        }
    }

    static func forEachExpr(in stmt: SwiftStmt, _ visit: (SwiftExpr) throws -> Void) rethrows {
        switch stmt {
        case .varDecl(_, _, let value):
            try forEachExpr(in: value, visit)
        case .assign(let target, _, let value):
            try forEachExpr(in: target, visit)
            try forEachExpr(in: value, visit)
        case .expr(let e):
            try forEachExpr(in: e, visit)
        case .if(let cond, let thenBody, let elseBody):
            try forEachExpr(in: cond, visit)
            try forEachExpr(in: thenBody, visit)
            try forEachExpr(in: elseBody, visit)
        case .guard(let cond, let elseBody):
            try forEachExpr(in: cond, visit)
            try forEachExpr(in: elseBody, visit)
        case .switch(let subject, let cases):
            try forEachExpr(in: subject, visit)
            for c in cases {
                for pattern in c.patterns {
                    try forEachExpr(in: pattern, visit)
                }
                try forEachExpr(in: c.body, visit)
            }
        case .return(let e):
            if let e { try forEachExpr(in: e, visit) }
        case .awaitStmt(_, let e):
            try forEachExpr(in: e, visit)
        case .either(let branches):
            for branch in branches {
                try forEachExpr(in: branch, visit)
            }
        }
    }

    static func forEachExpr(in expr: SwiftExpr, _ visit: (SwiftExpr) throws -> Void) rethrows {
        try visit(expr)
        switch expr {
        case .bool, .int, .string, .nilLiteral, .identifier, .dotCase:
            break
        case .array(let elems), .tuple(let elems):
            for e in elems {
                try forEachExpr(in: e, visit)
            }
        case .dictionary(let entries):
            for entry in entries {
                try forEachExpr(in: entry.key, visit)
                try forEachExpr(in: entry.value, visit)
            }
        case .unary(_, let operand):
            try forEachExpr(in: operand, visit)
        case .binary(_, let lhs, let rhs):
            try forEachExpr(in: lhs, visit)
            try forEachExpr(in: rhs, visit)
        case .ternary(let c, let t, let e):
            try forEachExpr(in: c, visit)
            try forEachExpr(in: t, visit)
            try forEachExpr(in: e, visit)
        case .member(let base, _):
            try forEachExpr(in: base, visit)
        case .subscriptAccess(let base, let index):
            try forEachExpr(in: base, visit)
            try forEachExpr(in: index, visit)
        case .call(let callee, let args, let trailing):
            try forEachExpr(in: callee, visit)
            for arg in args {
                try forEachExpr(in: arg.value, visit)
            }
            if let trailing { try forEachExpr(in: trailing.body, visit) }
        case .awaitExpr(let inner):
            try forEachExpr(in: inner, visit)
        case .closure(let closure):
            try forEachExpr(in: closure.body, visit)
        }
    }

    /// `true` when `expr` contains an `await` anywhere (including nested calls, operands, and closures).
    static func containsAwait(_ expr: SwiftExpr) -> Bool {
        var found = false
        forEachExpr(in: expr) { e in
            if case .awaitExpr = e { found = true }
        }
        return found
    }

    /// Short human-readable rendering of an expression for diagnostics.
    static func describe(_ expr: SwiftExpr) -> String {
        switch expr {
        case .bool(let b): return b ? "true" : "false"
        case .int(let i): return String(i)
        case .string(let s): return "\"\(s)\""
        case .nilLiteral: return "nil"
        case .identifier(let n): return n
        case .dotCase(let c): return ".\(c)"
        case .array: return "[...]"
        case .dictionary: return "[...: ...]"
        case .tuple: return "(...)"
        case .unary(let op, let e): return "\(op)\(describe(e))"
        case .binary(let op, let l, let r): return "\(describe(l)) \(op) \(describe(r))"
        case .ternary: return "... ? ... : ..."
        case .member(let base, let m): return "\(describe(base)).\(m)"
        case .subscriptAccess(let base, _): return "\(describe(base))[...]"
        case .call(let callee, let args, let trailing):
            let argText = args.isEmpty ? "" : "..."
            return "\(describe(callee))(\(argText))\(trailing == nil ? "" : " { ... }")"
        case .awaitExpr(let inner): return "await \(describe(inner))"
        case .closure: return "{ ... }"
        }
    }
}
