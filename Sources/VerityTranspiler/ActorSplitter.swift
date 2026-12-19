import Foundation
import VerityCore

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

    public static func containsAwait(_ stmts: [SwiftStmt]) -> Bool {
        for stmt in stmts {
            switch stmt {
            case .awaitStmt:
                return true
            case .varDecl(_, _, let v):
                if exprContainsAwait(v) { return true }
            case .assign(_, _, let v):
                if exprContainsAwait(v) { return true }
            case .expr(let e):
                if exprContainsAwait(e) { return true }
            case .if(_, let t, let e):
                if containsAwait(t) || containsAwait(e) { return true }
            case .guard(_, let e):
                if containsAwait(e) { return true }
            case .switch(_, let cases):
                if cases.contains(where: { containsAwait($0.body) }) { return true }
            case .either(let branches):
                if branches.contains(where: { containsAwait($0) }) { return true }
            case .return(let e):
                if let e, exprContainsAwait(e) { return true }
            }
        }
        return false
    }

    private static func exprContainsAwait(_ expr: SwiftExpr) -> Bool {
        switch expr {
        case .awaitExpr: true
        case .unary(_, let e): exprContainsAwait(e)
        case .binary(_, let l, let r): exprContainsAwait(l) || exprContainsAwait(r)
        case .ternary(let c, let t, let e): exprContainsAwait(c) || exprContainsAwait(t) || exprContainsAwait(e)
        case .member(let b, _): exprContainsAwait(b)
        case .subscriptAccess(let b, let i): exprContainsAwait(b) || exprContainsAwait(i)
        case .call(let c, let args, _): exprContainsAwait(c) || args.contains { exprContainsAwait($0.value) }
        default: false
        }
    }

    /// Splits a method body into atomic steps between `await` points.
    public static func split(method: SwiftFuncDecl) -> SplitActorMethod {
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

        func emitRegion(
            entryLabel: String,
            stmts: [SwiftStmt],
            exitLabel: String
        ) {
            // Recursively splits `stmts` starting at `entryLabel`, transitioning to `exitLabel` on completion.
            var currentLabel = entryLabel
            var buffer: [SwiftStmt] = []

            for (idx, stmt) in stmts.enumerated() {
                let remaining = Array(stmts[(idx + 1)...])

                switch stmt {
                case .awaitStmt(let awaitLabel, _):
                    let resumeLabel = freshLabel(awaitLabel)
                    let stepName = "\(method.name)_step\(steps.count + 1)"
                    steps.append(
                        ActorAtomicStep(
                            actionName: stepName,
                            fromLabel: currentLabel,
                            stmts: buffer,
                            nextLabel: resumeLabel
                        )
                    )
                    buffer = []
                    currentLabel = resumeLabel

                case .varDecl(let localName, let isLet, .awaitExpr(let inner)):
                    // Split `let x = await foo()` into pre-await step and post-await resume
                    let resumeLabel = freshLabel(localName)
                    let stepName = "\(method.name)_step\(steps.count + 1)"
                    steps.append(
                        ActorAtomicStep(
                            actionName: stepName,
                            fromLabel: currentLabel,
                            stmts: buffer,
                            nextLabel: resumeLabel
                        )
                    )
                    buffer = [.varDecl(name: localName, isLet: isLet, value: inner)]
                    currentLabel = resumeLabel

                case .if(let cond, let thenBody, let elseBody) where containsAwait(thenBody) || containsAwait(elseBody):
                    // Branch BEFORE any await inside then/else, joining at `joinLabel` (or `exitLabel` if nothing
                    // follows)
                    let joinLabel = remaining.isEmpty ? exitLabel : freshLabel("after_if")

                    // Then branch: guard `cond`, then run `thenBody` -> `joinLabel`
                    let thenGuard = SwiftStmt.guard(condition: cond, elseBody: [.return(nil)])
                    emitRegion(entryLabel: currentLabel, stmts: buffer + [thenGuard] + thenBody, exitLabel: joinLabel)

                    // Else branch: guard `!cond`, then run `elseBody` -> `joinLabel`
                    let elseGuard = SwiftStmt.guard(condition: .unary("!", cond), elseBody: [.return(nil)])
                    emitRegion(entryLabel: currentLabel, stmts: buffer + [elseGuard] + elseBody, exitLabel: joinLabel)

                    // Emit remaining statements starting from `joinLabel`
                    if !remaining.isEmpty {
                        emitRegion(entryLabel: joinLabel, stmts: remaining, exitLabel: exitLabel)
                    }
                    return

                default:
                    buffer.append(stmt)
                }
            }

            let stepName = "\(method.name)_step\(steps.count + 1)"
            steps.append(
                ActorAtomicStep(
                    actionName: stepName,
                    fromLabel: currentLabel,
                    stmts: buffer,
                    nextLabel: exitLabel
                )
            )
        }

        collectLocals(method.body)
        emitRegion(entryLabel: "idle", stmts: method.body, exitLabel: "idle")

        return SplitActorMethod(
            methodName: method.name,
            steps: steps,
            persistedLocals: declaredLocals.sorted()
        )
    }
}
