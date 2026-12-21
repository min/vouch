import Foundation
import VouchCore

/// A single atomic step produced by splitting a Swift `actor`'s `async` method at `await` points.
public struct ActorAtomicStep: Sendable {
    public let actionName: String
    public let fromLabel: String
    public let stmts: [SwiftStmt]
    public let nextLabel: String
}

/// Result of transforming an `actor`'s `async` method into pc-indexed atomic basic blocks
/// so concurrent tasks can interleave at every `await` suspension point (exposing reentrancy bugs).
public struct SplitActorMethod: Sendable {
    public let methodName: String
    public let steps: [ActorAtomicStep]
    /// Local variables whose values must survive across an `await` suspension point.
    public let persistedLocals: [String]
}

/// Splits `async` Swift actor methods across `await` suspension points into a flat
/// state-machine of atomic transitions keyed by `pc[t]`.
public struct ActorSplitter: Sendable {
    public init() {}

    /// `true` when any statement in `stmts` (including conditions, operands, and nested bodies) contains an `await`.
    public static func containsAwait(_ stmts: [SwiftStmt]) -> Bool {
        var found = false
        SwiftASTWalk.forEachExpr(in: stmts) { e in
            if case .awaitExpr = e { found = true }
        }
        if found { return true }
        return stmts.contains(where: stmtIsAwait)
    }

    private static func stmtIsAwait(_ stmt: SwiftStmt) -> Bool {
        switch stmt {
        case .awaitStmt:
            true
        case .if(_, let t, let e):
            t.contains(where: stmtIsAwait) || e.contains(where: stmtIsAwait)
        case .guard(_, let e):
            e.contains(where: stmtIsAwait)
        case .switch(_, let cases):
            cases.contains { $0.body.contains(where: stmtIsAwait) }
        case .either(let branches):
            branches.contains { $0.contains(where: stmtIsAwait) }
        default:
            false
        }
    }

    /// The synthetic enabling condition `assume(cond)`: the step is simply not enabled when `cond` is false.
    /// (Distinct from a source-level `guard ... else { return }`, which ENDS the call when the condition is false.)
    private static func assume(_ cond: SwiftExpr) -> SwiftStmt {
        .expr(.call(callee: .identifier("assume"), args: [SwiftCallArg(value: cond)], trailingClosure: nil))
    }

    private static func isChooseCall(_ expr: SwiftExpr) -> Bool {
        guard case .call(let callee, _, _) = expr else { return false }
        switch callee {
        case .identifier("choose"), .member(.identifier("TLA"), "choose"): return true
        default: return false
        }
    }

    private static func unsupportedAwait(_ method: SwiftFuncDecl, _ what: String) -> SwiftTranspileError {
        SwiftTranspileError(
            "await in unsupported position in '\(method.name)' (line \(method.location.line)): \(what). "
                + "Supported forms: `await f()`, `try await f()`, `_ = await f()`, `let x = await choose(in: ...)`, "
                + "`x = await choose(in: ...)`, `return await f()` — as statements, including inside "
                + "if/else, guard-else, switch-case and either bodies. Hoist the await into its own statement."
        )
    }

    /// Splits a method body into atomic steps between `await` points.
    ///
    /// Throws when an `await` appears somewhere the splitter cannot turn into a suspension point (e.g. nested in a
    /// larger expression or in a condition): treating such a method as atomic would hide every interleaving.
    public static func split(method: SwiftFuncDecl) throws -> SplitActorMethod {
        var counter = 0
        var steps: [ActorAtomicStep] = []
        var declaredLocals: Set<String> = []

        func freshLabel(_ hint: String) -> String {
            counter += 1
            let clean = hint.filter { $0.isLetter || $0.isNumber || $0 == "_" }
            return "\(method.name)_await_\(counter)_\(clean.isEmpty ? "pt" : clean)"
        }

        func collectLocals(_ stmts: [SwiftStmt]) {
            for s in stmts {
                switch s {
                case .varDecl(let name, _, _):
                    declaredLocals.insert(name)
                case .if(_, let t, let e):
                    collectLocals(t); collectLocals(e)
                case .guard(_, let e):
                    collectLocals(e)
                case .switch(_, let cases):
                    for c in cases {
                        collectLocals(c.body)
                    }
                case .either(let bs):
                    for b in bs {
                        collectLocals(b)
                    }
                default: break
                }
            }
        }

        func requireNoAwait(_ expr: SwiftExpr, _ what: String) throws {
            if SwiftASTWalk.containsAwait(expr) { throw unsupportedAwait(method, what) }
        }

        func requireModelledValue(_ inner: SwiftExpr) throws {
            // The value produced by an awaited call is only modelled for `choose(in:)`.
            try requireNoAwait(inner, "nested await inside `await \(SwiftASTWalk.describe(inner))`")
            guard isChooseCall(inner) else {
                throw SwiftTranspileError(
                    "The result of `await \(SwiftASTWalk.describe(inner))` is used in '\(method.name)' "
                        + "(line \(method.location.line)), but vouch has no model for what that call returns. "
                        + "Model the possible results explicitly with `await choose(in: <domain>)`."
                )
            }
        }

        func emitRegion(
            entryLabel: String,
            stmts: [SwiftStmt],
            exitLabel: String
        ) throws {
            // Recursively splits `stmts` starting at `entryLabel`, transitioning to `exitLabel` on completion.
            var currentLabel = entryLabel
            var buffer: [SwiftStmt] = []

            func suspend(hint: String) {
                // Ends the current atomic step at a suspension point and starts a new one on resume.
                let resumeLabel = freshLabel(hint)
                steps.append(
                    ActorAtomicStep(
                        actionName: "\(method.name)_step\(steps.count + 1)",
                        fromLabel: currentLabel,
                        stmts: buffer,
                        nextLabel: resumeLabel
                    )
                )
                buffer = []
                currentLabel = resumeLabel
            }

            func emitBranches(_ branches: [[SwiftStmt]], remaining: [SwiftStmt]) throws {
                // Branches BEFORE any await inside the alternatives, re-joining for the statements that follow.
                let joinLabel = remaining.isEmpty ? exitLabel : freshLabel("join")
                for branch in branches {
                    try emitRegion(entryLabel: currentLabel, stmts: buffer + branch, exitLabel: joinLabel)
                }
                if !remaining.isEmpty {
                    try emitRegion(entryLabel: joinLabel, stmts: remaining, exitLabel: exitLabel)
                }
            }

            for (idx, stmt) in stmts.enumerated() {
                let remaining = Array(stmts[(idx + 1)...])

                switch stmt {
                case .awaitStmt(let awaitLabel, let awaited):
                    try requireNoAwait(awaited, "nested await inside `await \(SwiftASTWalk.describe(awaited))`")
                    suspend(hint: awaitLabel)

                case .varDecl(let localName, let isLet, .awaitExpr(let inner)):
                    // `let x = await choose(in:)`: suspend, then bind the result on resume
                    try requireModelledValue(inner)
                    suspend(hint: localName)
                    buffer = [.varDecl(name: localName, isLet: isLet, value: inner)]

                case .assign(let target, let op, .awaitExpr(let inner)):
                    // `x = await choose(in:)`: suspend, then assign the result on resume
                    try requireNoAwait(target, "await inside an assignment target")
                    try requireModelledValue(inner)
                    suspend(hint: "assign")
                    buffer = [.assign(target: target, op: op, value: inner)]

                case .return(.some(.awaitExpr(let inner))):
                    // `return await f()`: suspend, then end the call (return values are not modelled)
                    try requireNoAwait(inner, "nested await inside `return await ...`")
                    suspend(hint: "return")
                    buffer = [.return(nil)]

                case .if(let cond, let thenBody, let elseBody) where containsAwait(thenBody) || containsAwait(elseBody):
                    try requireNoAwait(cond, "await inside an `if` condition")
                    try emitBranches(
                        [[assume(cond)] + thenBody, [assume(.unary("!", cond))] + elseBody],
                        remaining: remaining
                    )
                    return

                case .guard(let cond, let elseBody) where containsAwait(elseBody):
                    try requireNoAwait(cond, "await inside a `guard` condition")
                    // The else body always exits the call (Swift requires it), so it never reaches the join.
                    try emitBranches(
                        [[assume(.unary("!", cond))] + elseBody + [.return(nil)], [assume(cond)]],
                        remaining: remaining
                    )
                    return

                case .switch(let subject, let cases) where cases.contains(where: { containsAwait($0.body) }):
                    try requireNoAwait(subject, "await inside a `switch` subject")
                    var branches: [[SwiftStmt]] = []
                    var earlierMatches: [SwiftExpr] = []
                    for c in cases {
                        // A case is taken when it matches and no earlier case did (Swift takes the first match).
                        var conds = earlierMatches.map { SwiftExpr.unary("!", $0) }
                        if !c.isDefault {
                            let matches = c.patterns.map { SwiftExpr.binary("==", subject, $0) }
                            guard var anyMatch = matches.first else { continue }
                            for extra in matches.dropFirst() {
                                anyMatch = .binary("||", anyMatch, extra)
                            }
                            conds.append(anyMatch)
                            earlierMatches.append(anyMatch)
                        }
                        branches.append(conds.map(assume) + c.body)
                    }
                    try emitBranches(branches, remaining: remaining)
                    return

                case .either(let alternatives) where alternatives.contains(where: { containsAwait($0) }):
                    try emitBranches(alternatives, remaining: remaining)
                    return

                default:
                    // Any await left at this point is buried somewhere we cannot suspend at.
                    try SwiftASTWalk.forEachExpr(in: stmt) { e in
                        if case .awaitExpr(let inner) = e {
                            throw unsupportedAwait(method, "`await \(SwiftASTWalk.describe(inner))`")
                        }
                    }
                    buffer.append(stmt)
                }
            }

            steps.append(
                ActorAtomicStep(
                    actionName: "\(method.name)_step\(steps.count + 1)",
                    fromLabel: currentLabel,
                    stmts: buffer,
                    nextLabel: exitLabel
                )
            )
        }

        collectLocals(method.body)
        try emitRegion(entryLabel: "idle", stmts: method.body, exitLabel: "idle")

        return SplitActorMethod(
            methodName: method.name,
            steps: steps,
            persistedLocals: declaredLocals.sorted()
        )
    }
}
