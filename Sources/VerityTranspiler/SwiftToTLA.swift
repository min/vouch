import Foundation
import VerityCore

public struct SwiftTranspileError: Error, CustomStringConvertible, Sendable {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }

    public var description: String {
        "Swift-to-TLA+ transpile error: \(message)"
    }
}

public struct TranspileOptions: Sendable {
    /// Number of concurrent tasks modeled for `actor` specifications (overridable via `@Tasks(N)`).
    public var defaultActorTasks: Int
    /// Whether to automatically attach weak fairness `WF_vars(Next)` when liveness properties exist.
    public var defaultWeakFairness: Bool

    public init(defaultActorTasks: Int = 2, defaultWeakFairness: Bool = true) {
        self.defaultActorTasks = defaultActorTasks
        self.defaultWeakFairness = defaultWeakFairness
    }
}

public struct TranspileOutput: Sendable {
    public let module: TLAModule
    public let config: TLAConfig
    public let tlaSource: String
    public let cfgSource: String

    public init(module: TLAModule, config: TLAConfig) {
        self.module = module
        self.config = config
        tlaSource = TLAFormatter.format(module: module)
        cfgSource = TLAFormatter.format(config: config)
    }
}

/// Compiles a parsed Swift state machine / top-level spec / actor into a standard `TLAModule` + `TLAConfig`.
public struct SwiftToTLATranspiler: Sendable {
    public let options: TranspileOptions

    public init(options: TranspileOptions = TranspileOptions()) {
        self.options = options
    }

    public func transpile(source: String, moduleName: String = "Spec") throws -> TranspileOutput {
        let file = try SwiftParser.parse(source, moduleName: moduleName)
        return try transpile(file: file)
    }

    public func transpile(file: SwiftSpecFile) throws -> TranspileOutput {
        // Determine primary target: first actor/struct if present, otherwise top-level spec
        if let primaryType = file.types.first {
            try transpileType(primaryType, fileEnums: file.enums)
        } else {
            try transpileTopLevel(file)
        }
    }

    // MARK: - Top-Level Spec (`var`, `func`, `func -> Bool`)

    private func transpileTopLevel(_ file: SwiftSpecFile) throws -> TranspileOutput {
        let ctx = LoweringContext(
            enumCases: collectEnumCases(file.enums),
            stateVars: file.topLevelVars.filter { !$0.isLet }.map(\.name),
            constNames: file.topLevelVars.filter(\.isLet).map(\.name),
            taskVarName: nil,
            persistedLocals: []
        )

        var definitions: [TLADefinition] = []
        var invariants: [String] = []
        var properties: [String] = []
        var actionNames: [String] = []
        var fairActions: [(kind: FairnessKind, name: String)] = []

        // Emit `let` constants as TLA+ definitions
        for v in file.topLevelVars where v.isLet {
            guard let initExpr = v.initializer else {
                throw SwiftTranspileError("Constant '\(v.name)' requires an initializer")
            }
            try definitions.append(
                TLADefinition(name: v.name, body: ctx.lowerExpr(initExpr, env: ctx.identityStateEnv()))
            )
        }

        // Emit `Init`
        let initConj = try file.topLevelVars.filter { !$0.isLet }.map { v -> TLAExpr in
            guard let initExpr = v.initializer else {
                throw SwiftTranspileError("State variable '\(v.name)' requires an initial value")
            }
            return try .binary(.eq, .identifier(v.name), ctx.lowerExpr(initExpr, env: ctx.identityStateEnv()))
        }
        definitions.append(TLADefinition(name: "Init", body: initConj.count == 1 ? initConj[0] : .conj(initConj)))

        // Classify functions into invariants, liveness properties, helpers, and actions
        for fn in file.topLevelFuncs {
            if isLivenessFunc(fn) {
                let expr = try lowerPredicateBody(fn.body, ctx: ctx)
                definitions.append(TLADefinition(name: fn.name, body: expr))
                properties.append(fn.name)
            } else if isInvariantFunc(fn) {
                let expr = try lowerPredicateBody(fn.body, ctx: ctx)
                definitions.append(TLADefinition(name: fn.name, body: expr))
                invariants.append(fn.name)
            } else {
                let actionExpr = try lowerActionBody(fn.body, ctx: ctx)
                definitions.append(TLADefinition(name: fn.name, body: actionExpr))
                actionNames.append(fn.name)
                if hasAttr(fn.attributes, "Fair") {
                    fairActions.append((.weak, fn.name))
                } else if hasAttr(fn.attributes, "StrongFair") {
                    fairActions.append((.strong, fn.name))
                }
            }
        }

        return try finalizeModule(
            name: sanitizeModuleName(file.moduleName),
            stateVars: ctx.stateVars,
            definitions: definitions,
            actionExprs: actionNames.map { .identifier($0) },
            invariants: invariants,
            properties: properties,
            fairActions: fairActions.map { ($0.kind, .identifier($0.name)) },
            checkDeadlock: true
        )
    }

    // MARK: - Struct / Actor Type Spec

    private func transpileType(_ decl: SwiftTypeDecl, fileEnums: [SwiftEnumDecl]) throws -> TranspileOutput {
        let allEnums = fileEnums + decl.nestedEnums
        let enumCases = collectEnumCases(allEnums)
        let isActor = decl.kind == .actor
        let checkDeadlock = !hasAttr(decl.attributes, "NoDeadlock")

        // Determine concurrent task count for actors
        var taskCount = options.defaultActorTasks
        if let taskAttr = decl.attributes.first(where: { $0.name == "Tasks" }),
           case .int(let n) = taskAttr.args.first, n >= 1 {
            taskCount = n
        }

        // Check if any actor method is async with await suspension points
        let asyncMethods =
            isActor ? decl.funcs.filter { $0.isAsync && !isInvariantFunc($0) && !isLivenessFunc($0) } : []
        let usesConcurrency = isActor && !asyncMethods.isEmpty

        var splitMethods: [SplitActorMethod] = []
        var persistedLocals: [String] = []
        if usesConcurrency {
            var localSet: Set<String> = []
            for m in asyncMethods {
                let split = ActorSplitter.split(method: m)
                splitMethods.append(split)
                localSet.formUnion(split.persistedLocals)
            }
            persistedLocals = localSet.sorted()
        }

        var stateVars = decl.vars.filter { !$0.isLet }.map(\.name)
        let constVars = decl.vars.filter(\.isLet)
        if usesConcurrency {
            stateVars.append("pc")
            for loc in persistedLocals {
                stateVars.append("local_\(loc)")
            }
        }

        let ctx = LoweringContext(
            enumCases: enumCases,
            stateVars: stateVars,
            constNames: constVars.map(\.name) + (usesConcurrency ? ["Tasks"] : []),
            taskVarName: usesConcurrency ? "t" : nil,
            persistedLocals: Set(persistedLocals)
        )

        var definitions: [TLADefinition] = []
        var invariants: [String] = []
        var properties: [String] = []
        var nextDisjuncts: [TLAExpr] = []
        var fairActions: [(kind: FairnessKind, expr: TLAExpr)] = []

        if usesConcurrency {
            definitions.append(
                TLADefinition(
                    name: "Tasks",
                    body: .binary(.dotDot, .int(1), .int(taskCount))
                )
            )
        }

        // Constants
        for c in constVars {
            guard let initExpr = c.initializer else {
                throw SwiftTranspileError("Constant '\(c.name)' requires an initializer")
            }
            try definitions.append(
                TLADefinition(name: c.name, body: ctx.lowerExpr(initExpr, env: ctx.identityStateEnv()))
            )
        }

        // Init
        var initConj: [TLAExpr] = []
        for v in decl.vars where !v.isLet {
            guard let initExpr = v.initializer else {
                throw SwiftTranspileError("Stored property '\(v.name)' requires an initial value")
            }
            try initConj.append(.binary(.eq, .identifier(v.name), ctx.lowerExpr(initExpr, env: ctx.identityStateEnv())))
        }
        if usesConcurrency {
            initConj.append(
                .binary(
                    .eq, .identifier("pc"),
                    .funcLiteral(
                        bounds: [TLAQuantifierBound(names: ["t"], domain: .identifier("Tasks"))],
                        body: .string("idle")
                    )
                )
            )
            for loc in persistedLocals {
                initConj.append(
                    .binary(
                        .eq, .identifier("local_\(loc)"),
                        .funcLiteral(
                            bounds: [TLAQuantifierBound(names: ["t"], domain: .identifier("Tasks"))],
                            body: .string("__nil__")
                        )
                    )
                )
            }
        }
        definitions.append(TLADefinition(name: "Init", body: initConj.count == 1 ? initConj[0] : .conj(initConj)))

        // Computed properties -> invariants or liveness properties
        for comp in decl.computedVars {
            let expr = try lowerPredicateBody(comp.body, ctx: ctx)
            definitions.append(TLADefinition(name: comp.name, body: expr))
            if hasAttr(comp.attributes, "Liveness") || exprContainsTemporal(expr) {
                properties.append(comp.name)
            } else {
                invariants.append(comp.name)
            }
        }

        // Methods
        let splitByName = Dictionary(uniqueKeysWithValues: splitMethods.map { ($0.methodName, $0) })

        for fn in decl.funcs {
            if isLivenessFunc(fn) {
                let expr = try lowerPredicateBody(fn.body, ctx: ctx)
                definitions.append(TLADefinition(name: fn.name, body: expr))
                properties.append(fn.name)
                continue
            }
            if isInvariantFunc(fn) {
                let expr = try lowerPredicateBody(fn.body, ctx: ctx)
                definitions.append(TLADefinition(name: fn.name, body: expr))
                invariants.append(fn.name)
                continue
            }

            if let split = splitByName[fn.name] {
                // Emit one parameterized TLA+ action per atomic step of this async actor method
                var stepCalls: [TLAExpr] = []
                for step in split.steps {
                    let stepExpr = try lowerActorStep(step, ctx: ctx)
                    definitions.append(TLADefinition(name: step.actionName, params: ["t"], body: stepExpr))
                    stepCalls.append(.apply(.identifier(step.actionName), [.identifier("t")]))
                }
                let combinedStep = stepCalls.count == 1 ? stepCalls[0] : .disj(stepCalls)
                let existsAction = TLAExpr.exists(
                    bounds: [TLAQuantifierBound(names: ["t"], domain: .identifier("Tasks"))],
                    body: combinedStep
                )
                nextDisjuncts.append(existsAction)
                if hasAttr(fn.attributes, "Fair") {
                    for call in stepCalls {
                        fairActions.append(
                            (
                                .weak,
                                .exists(
                                    bounds: [TLAQuantifierBound(names: ["t"], domain: .identifier("Tasks"))], body: call
                                )
                            )
                        )
                    }
                } else if hasAttr(fn.attributes, "StrongFair") {
                    for call in stepCalls {
                        fairActions.append(
                            (
                                .strong,
                                .exists(
                                    bounds: [TLAQuantifierBound(names: ["t"], domain: .identifier("Tasks"))], body: call
                                )
                            )
                        )
                    }
                }
            } else {
                let actionExpr = try lowerActionBody(fn.body, ctx: ctx)
                definitions.append(TLADefinition(name: fn.name, body: actionExpr))
                nextDisjuncts.append(.identifier(fn.name))
                if hasAttr(fn.attributes, "Fair") {
                    fairActions.append((.weak, .identifier(fn.name)))
                } else if hasAttr(fn.attributes, "StrongFair") {
                    fairActions.append((.strong, .identifier(fn.name)))
                }
            }
        }

        return try finalizeModule(
            name: sanitizeModuleName(decl.name),
            stateVars: stateVars,
            definitions: definitions,
            actionExprs: nextDisjuncts,
            invariants: invariants,
            properties: properties,
            fairActions: fairActions,
            checkDeadlock: checkDeadlock
        )
    }

    private func finalizeModule(
        name: String,
        stateVars: [String],
        definitions: [TLADefinition],
        actionExprs: [TLAExpr],
        invariants: [String],
        properties: [String],
        fairActions: [(kind: FairnessKind, expr: TLAExpr)],
        checkDeadlock: Bool
    ) throws -> TranspileOutput {
        guard !stateVars.isEmpty else {
            throw SwiftTranspileError("Specification '\(name)' declares no mutable state variables")
        }
        guard !actionExprs.isEmpty else {
            throw SwiftTranspileError("Specification '\(name)' declares no action functions")
        }

        var defs = definitions
        let varsTuple = TLAExpr.tuple(stateVars.map { .identifier($0) })
        defs.append(TLADefinition(name: "vars", body: varsTuple))

        let nextBody = actionExprs.count == 1 ? actionExprs[0] : .disj(actionExprs)
        defs.append(TLADefinition(name: "Next", body: nextBody))

        var specConj: [TLAExpr] = [
            .identifier("Init"),
            .unary(.always, .stutterAction(action: .identifier("Next"), vars: .identifier("vars"))),
        ]
        if !fairActions.isEmpty {
            for (kind, expr) in fairActions {
                switch kind {
                case .weak: specConj.append(.weakFairness(vars: .identifier("vars"), action: expr))
                case .strong: specConj.append(.strongFairness(vars: .identifier("vars"), action: expr))
                }
            }
        } else if !properties.isEmpty, options.defaultWeakFairness {
            specConj.append(.weakFairness(vars: .identifier("vars"), action: .identifier("Next")))
        }
        defs.append(TLADefinition(name: "Spec", body: .conj(specConj)))

        let module = TLAModule(
            name: name,
            extends: ["Integers", "Sequences", "FiniteSets", "TLC"],
            constants: [],
            variables: stateVars,
            definitions: defs
        )
        let config = TLAConfig(
            specification: "Spec",
            invariants: invariants,
            properties: properties,
            checkDeadlock: checkDeadlock
        )
        return TranspileOutput(module: module, config: config)
    }

    // MARK: - Symbolic Action & Predicate Lowering

    private struct SymbolicPath {
        var stateEnv: [String: TLAExpr]
        var localEnv: [String: TLAExpr]
        var guards: [TLAExpr]
        var choices: [(name: String, domain: TLAExpr)]
        var returned: Bool = false
    }

    private func lowerActionBody(_ stmts: [SwiftStmt], ctx: LoweringContext) throws -> TLAExpr {
        let initial = SymbolicPath(
            stateEnv: ctx.identityStateEnv(),
            localEnv: [:],
            guards: [],
            choices: []
        )
        let paths = try executeStatements(stmts, paths: [initial], ctx: ctx)
        let branchExprs = paths.map { pathToActionExpr($0, ctx: ctx) }
        if branchExprs.isEmpty { return .bool(false) }
        return branchExprs.count == 1 ? branchExprs[0] : .disj(branchExprs)
    }

    private func lowerActorStep(_ step: ActorAtomicStep, ctx: LoweringContext) throws -> TLAExpr {
        var initial = SymbolicPath(
            stateEnv: ctx.identityStateEnv(),
            localEnv: [:],
            guards: [.binary(.eq, .index(.identifier("pc"), [.identifier("t")]), .string(step.fromLabel))],
            choices: []
        )
        // Load persisted locals from `local_<x>[t]`
        for loc in ctx.persistedLocals {
            initial.localEnv[loc] = .index(.identifier("local_\(loc)"), [.identifier("t")])
        }

        let paths = try executeStatements(step.stmts, paths: [initial], ctx: ctx)
        let branchExprs = paths.map { path -> TLAExpr in
            var copy = path
            let destLabel = copy.returned ? "idle" : step.nextLabel
            copy.stateEnv["pc"] = .except(
                base: copy.stateEnv["pc"] ?? .identifier("pc"),
                updates: [TLAExceptUpdate(path: [.index([.identifier("t")])], value: .string(destLabel))]
            )
            return pathToActionExpr(copy, ctx: ctx)
        }
        if branchExprs.isEmpty { return .bool(false) }
        return branchExprs.count == 1 ? branchExprs[0] : .disj(branchExprs)
    }

    private func pathToActionExpr(_ path: SymbolicPath, ctx: LoweringContext) -> TLAExpr {
        var conjuncts = path.guards
        var unchangedVars: [String] = []

        for v in ctx.stateVars {
            let expr = path.stateEnv[v] ?? .identifier(v)
            if expr == .identifier(v) {
                unchangedVars.append(v)
            } else {
                conjuncts.append(.binary(.eq, .primed(v), expr))
            }
        }

        if !unchangedVars.isEmpty {
            conjuncts.append(.unchanged(unchangedVars))
        }

        var body: TLAExpr = conjuncts.isEmpty ? .bool(true) : (conjuncts.count == 1 ? conjuncts[0] : .conj(conjuncts))

        // Wrap in `\E x \in dom : ...` for any `choose` bindings (outermost first)
        for choice in path.choices.reversed() {
            body = .exists(
                bounds: [TLAQuantifierBound(names: [choice.name], domain: choice.domain)],
                body: body
            )
        }
        return body
    }

    private func executeStatements(
        _ stmts: [SwiftStmt],
        paths: [SymbolicPath],
        ctx: LoweringContext
    ) throws -> [SymbolicPath] {
        var current = paths

        for stmt in stmts {
            var nextPaths: [SymbolicPath] = []
            for path in current {
                if path.returned {
                    nextPaths.append(path)
                    continue
                }
                let env = mergedEnv(path)

                switch stmt {
                case .varDecl(let name, _, let valExpr):
                    if let domain = try extractChooseDomain(valExpr, env: env, ctx: ctx) {
                        var copy = path
                        copy.choices.append((name: name, domain: domain))
                        copy.localEnv[name] = .identifier(name)
                        if ctx.persistedLocals.contains(name) {
                            let base = copy.stateEnv["local_\(name)"] ?? .identifier("local_\(name)")
                            copy.stateEnv["local_\(name)"] = .except(
                                base: base,
                                updates: [TLAExceptUpdate(path: [.index([.identifier("t")])], value: .identifier(name))]
                            )
                        }
                        nextPaths.append(copy)
                    } else {
                        let lowered = try ctx.lowerExpr(valExpr, env: env)
                        var copy = path
                        copy.localEnv[name] = lowered
                        if ctx.persistedLocals.contains(name) {
                            let base = copy.stateEnv["local_\(name)"] ?? .identifier("local_\(name)")
                            copy.stateEnv["local_\(name)"] = .except(
                                base: base,
                                updates: [TLAExceptUpdate(path: [.index([.identifier("t")])], value: lowered)]
                            )
                        }
                        nextPaths.append(copy)
                    }

                case .assign(let target, let op, let valExpr):
                    var copy = path
                    let rhsExpr: TLAExpr
                    if let domain = try extractChooseDomain(valExpr, env: env, ctx: ctx) {
                        let fresh = "__choice_\(copy.choices.count + 1)"
                        copy.choices.append((name: fresh, domain: domain))
                        rhsExpr = .identifier(fresh)
                    } else {
                        rhsExpr = try ctx.lowerExpr(valExpr, env: env)
                    }
                    try applyAssignment(target: target, op: op, rhs: rhsExpr, path: &copy, env: env, ctx: ctx)
                    nextPaths.append(copy)

                case .guard(let cond, let elseBody):
                    let c = try ctx.lowerExpr(cond, env: env)
                    var okPath = path
                    okPath.guards.append(c)
                    nextPaths.append(okPath)

                    // If the else body mutates state before returning, also explore it as a branch;
                    // if it's just `return`, treat `guard` as a clean TLA+ enabling condition (action disabled when
                    // false).
                    let onlyReturn = elseBody.allSatisfy { stmt in
                        if case .return = stmt { return true }
                        return false
                    }
                    if !onlyReturn {
                        var elsePath = path
                        elsePath.guards.append(.unary(.not, c))
                        let res = try executeStatements(elseBody, paths: [elsePath], ctx: ctx)
                        nextPaths.append(contentsOf: res)
                    }

                case .if(let cond, let thenBody, let elseBody):
                    let c = try ctx.lowerExpr(cond, env: env)
                    var thenPath = path
                    thenPath.guards.append(c)
                    try nextPaths.append(contentsOf: executeStatements(thenBody, paths: [thenPath], ctx: ctx))

                    var elsePath = path
                    elsePath.guards.append(.unary(.not, c))
                    if elseBody.isEmpty {
                        nextPaths.append(elsePath)
                    } else {
                        try nextPaths.append(contentsOf: executeStatements(elseBody, paths: [elsePath], ctx: ctx))
                    }

                case .switch(let subject, let cases):
                    let subjExpr = try ctx.lowerExpr(subject, env: env)
                    var priorConds: [TLAExpr] = []
                    for c in cases {
                        var casePath = path
                        if c.isDefault {
                            for prev in priorConds {
                                casePath.guards.append(.unary(.not, prev))
                            }
                        } else {
                            let matchConds = try c.patterns.map { pat -> TLAExpr in
                                try .binary(.eq, subjExpr, ctx.lowerExpr(pat, env: env))
                            }
                            let armCond = matchConds.count == 1 ? matchConds[0] : .disj(matchConds)
                            casePath.guards.append(armCond)
                            priorConds.append(armCond)
                        }
                        try nextPaths.append(contentsOf: executeStatements(c.body, paths: [casePath], ctx: ctx))
                    }

                case .either(let branches):
                    for branch in branches {
                        try nextPaths.append(contentsOf: executeStatements(branch, paths: [path], ctx: ctx))
                    }

                case .return:
                    var copy = path
                    copy.returned = true
                    nextPaths.append(copy)

                case .expr(let e):
                    // Support mutating method calls like `arr.append(x)`, `set.insert(x)`, `set.remove(x)`,
                    // `assume(cond)`
                    var copy = path
                    if try applyMutatingCall(e, path: &copy, env: env, ctx: ctx) {
                        nextPaths.append(copy)
                    } else {
                        // Pure expression statement (e.g. `await` placeholder or no-op helper)
                        nextPaths.append(copy)
                    }

                case .awaitStmt:
                    nextPaths.append(path)
                }
            }
            current = nextPaths
        }
        return current
    }

    private func applyAssignment(
        target: SwiftExpr,
        op: SwiftAssignOp,
        rhs: TLAExpr,
        path: inout SymbolicPath,
        env: [String: TLAExpr],
        ctx: LoweringContext
    ) throws {
        switch target {
        case .identifier(let name):
            let currentExpr = env[name] ?? .identifier(name)
            let updated = combineAssign(op: op, lhs: currentExpr, rhs: rhs)
            if ctx.stateVars.contains(name) {
                path.stateEnv[name] = updated
            } else {
                path.localEnv[name] = updated
                if ctx.persistedLocals.contains(name) {
                    let base = path.stateEnv["local_\(name)"] ?? .identifier("local_\(name)")
                    path.stateEnv["local_\(name)"] = .except(
                        base: base,
                        updates: [TLAExceptUpdate(path: [.index([.identifier("t")])], value: updated)]
                    )
                }
            }

        case .member(.identifier("self"), let prop):
            try applyAssignment(target: .identifier(prop), op: op, rhs: rhs, path: &path, env: env, ctx: ctx)

        case .subscriptAccess(let baseExpr, let idxExpr):
            guard case .identifier(let name) = baseExpr else {
                throw SwiftTranspileError("Subscript assignment only supported on variable identifiers")
            }
            let keyExpr = try ctx.lowerExpr(idxExpr, env: env)
            let curBase = env[name] ?? .identifier(name)
            let newVal: TLAExpr
            if op == .assign {
                newVal = rhs
            } else {
                let curElem = TLAExpr.index(curBase, [keyExpr])
                newVal = combineAssign(op: op, lhs: curElem, rhs: rhs)
            }
            // Use `(k :> v) @@ dict` so inserting a new dictionary key works cleanly as well as updating!
            let merged = TLAExpr.binary(.mergeFunc, .binary(.mapTo, keyExpr, newVal), curBase)
            if ctx.stateVars.contains(name) {
                path.stateEnv[name] = merged
            } else {
                path.localEnv[name] = merged
            }

        default:
            throw SwiftTranspileError("Unsupported assignment target")
        }
    }

    private func combineAssign(op: SwiftAssignOp, lhs: TLAExpr, rhs: TLAExpr) -> TLAExpr {
        switch op {
        case .assign: rhs
        case .addAssign: .binary(.add, lhs, rhs)
        case .subAssign: .binary(.sub, lhs, rhs)
        case .mulAssign: .binary(.mul, lhs, rhs)
        }
    }

    private func applyMutatingCall(
        _ expr: SwiftExpr,
        path: inout SymbolicPath,
        env: [String: TLAExpr],
        ctx: LoweringContext
    ) throws -> Bool {
        guard case .call(let callee, let args, _) = expr else { return false }

        // `assume(cond)`
        if case .identifier("assume") = callee, let first = args.first {
            try path.guards.append(ctx.lowerExpr(first.value, env: env))
            return true
        }

        // `varName.append(x)`, `varName.insert(x)`, `varName.remove(x)`, `varName.removeFirst()`
        if case .member(.identifier(let varName), let method) = callee, ctx.stateVars.contains(varName) {
            let cur = env[varName] ?? .identifier(varName)
            switch method {
            case "append":
                guard let arg = args.first else { return false }
                let val = try ctx.lowerExpr(arg.value, env: env)
                path.stateEnv[varName] = .apply(.identifier("Append"), [cur, val])
                return true
            case "removeFirst":
                path.guards.append(.binary(.gt, .apply(.identifier("Len"), [cur]), .int(0)))
                path.stateEnv[varName] = .apply(.identifier("Tail"), [cur])
                return true
            case "insert":
                guard let arg = args.first else { return false }
                let val = try ctx.lowerExpr(arg.value, env: env)
                path.stateEnv[varName] = .binary(.cup, cur, .setLiteral([val]))
                return true
            case "remove":
                guard let arg = args.first else { return false }
                let val = try ctx.lowerExpr(arg.value, env: env)
                path.stateEnv[varName] = .binary(.setMinus, cur, .setLiteral([val]))
                return true
            default:
                return false
            }
        }
        return false
    }

    private func extractChooseDomain(
        _ expr: SwiftExpr,
        env: [String: TLAExpr],
        ctx: LoweringContext
    ) throws -> TLAExpr? {
        guard case .call(let callee, let args, _) = expr else { return nil }
        let isChoose = switch callee {
        case .identifier("choose"): true
        case .member(.identifier("TLA"), "choose"): true
        default: false
        }
        guard isChoose, let first = args.first else { return nil }
        return try ctx.lowerExpr(first.value, env: env)
    }

    private func mergedEnv(_ path: SymbolicPath) -> [String: TLAExpr] {
        var env = path.stateEnv
        for (k, v) in path.localEnv {
            env[k] = v
        }
        return env
    }

    // MARK: - Predicate / Invariant / Liveness Lowering

    private func lowerPredicateBody(_ stmts: [SwiftStmt], ctx: LoweringContext) throws -> TLAExpr {
        var env = ctx.identityStateEnv()
        for stmt in stmts {
            switch stmt {
            case .varDecl(let name, _, let val):
                env[name] = try ctx.lowerExpr(val, env: env)
            case .return(let expr):
                guard let expr else { throw SwiftTranspileError("Invariant/property must return a boolean expression") }
                return try ctx.lowerExpr(expr, env: env)
            case .expr(let e):
                return try ctx.lowerExpr(e, env: env)
            default:
                throw SwiftTranspileError("Unsupported statement in invariant/property body")
            }
        }
        throw SwiftTranspileError("Empty invariant/property body")
    }

    // MARK: - Classification Helpers

    private func hasAttr(_ attrs: [SwiftAttribute], _ name: String) -> Bool {
        attrs.contains { $0.name == name }
    }

    private func isLivenessFunc(_ fn: SwiftFuncDecl) -> Bool {
        if hasAttr(fn.attributes, "Liveness") { return true }
        if fn.name.hasPrefix("liveness") || fn.name.hasPrefix("eventually") { return true }
        // Inspect single expression for temporal helpers
        if fn.body.count == 1 {
            let expr: SwiftExpr? = switch fn.body[0] {
            case .expr(let e): e
            case .return(let e): e
            default: nil
            }
            if let expr, swiftExprContainsTemporal(expr) { return true }
        }
        return false
    }

    private func isInvariantFunc(_ fn: SwiftFuncDecl) -> Bool {
        if hasAttr(fn.attributes, "Invariant") { return true }
        if hasAttr(fn.attributes, "Action") { return false }
        if fn.isMutating || fn.isAsync { return false }
        return fn.returnType == "Bool"
    }

    private func swiftExprContainsTemporal(_ expr: SwiftExpr) -> Bool {
        switch expr {
        case .call(let callee, let args, _):
            if case .identifier(let n) = callee,
               ["always", "eventually", "leadsTo", "alwaysEventually", "eventuallyAlways"].contains(n) {
                return true
            }
            return args.contains { swiftExprContainsTemporal($0.value) }
        case .binary(_, let l, let r):
            return swiftExprContainsTemporal(l) || swiftExprContainsTemporal(r)
        default:
            return false
        }
    }

    private func exprContainsTemporal(_ expr: TLAExpr) -> Bool {
        switch expr {
        case .unary(.always, _), .unary(.eventually, _), .binary(.leadsTo, _, _):
            true
        case .forall(_, let body):
            exprContainsTemporal(body)
        case .binary(_, let l, let r):
            exprContainsTemporal(l) || exprContainsTemporal(r)
        default:
            false
        }
    }

    private func collectEnumCases(_ enums: [SwiftEnumDecl]) -> Set<String> {
        var set: Set<String> = []
        for e in enums {
            for c in e.cases {
                set.insert(c)
            }
        }
        return set
    }

    private func sanitizeModuleName(_ name: String) -> String {
        let cleaned = name.filter { $0.isLetter || $0.isNumber || $0 == "_" }
        return cleaned.isEmpty ? "Spec" : cleaned
    }
}

/// Lowers pure Swift expressions into `TLAExpr`.
private struct LoweringContext {
    let enumCases: Set<String>
    let stateVars: [String]
    let constNames: [String]
    let taskVarName: String?
    let persistedLocals: Set<String>

    func identityStateEnv() -> [String: TLAExpr] {
        var dict: [String: TLAExpr] = [:]
        for v in stateVars {
            dict[v] = .identifier(v)
        }
        return dict
    }

    func lowerExpr(_ expr: SwiftExpr, env: [String: TLAExpr]) throws -> TLAExpr {
        switch expr {
        case .bool(let b): return .bool(b)

        case .int(let i): return .int(i)

        case .string(let s): return .string(s)

        case .nilLiteral: return .string("__nil__")

        case .dotCase(let c): return .string(c)

        case .identifier(let name):
            if let mapped = env[name] { return mapped }
            return .identifier(name)

        case .array(let elems):
            return try .tuple(elems.map { try lowerExpr($0, env: env) })

        case .dictionary(let pairs):
            var acc: TLAExpr?
            for entry in pairs {
                let mapped = try TLAExpr.binary(
                    .mapTo, lowerExpr(entry.key, env: env), lowerExpr(entry.value, env: env)
                )
                acc = acc.map { .binary(.mergeFunc, $0, mapped) } ?? mapped
            }
            return acc ?? .tuple([])

        case .tuple(let elems):
            return try .tuple(elems.map { try lowerExpr($0, env: env) })

        case .unary(let op, let operand):
            let sub = try lowerExpr(operand, env: env)
            switch op {
            case "!": return .unary(.not, sub)
            case "-": return .unary(.negate, sub)
            default: throw SwiftTranspileError("Unsupported unary operator '\(op)'")
            }

        case .binary(let op, let lhs, let rhs):
            let l = try lowerExpr(lhs, env: env)
            let r = try lowerExpr(rhs, env: env)
            switch op {
            case "&&": return .binary(.and, l, r)
            case "||": return .binary(.or, l, r)
            case "==": return .binary(.eq, l, r)
            case "!=": return .binary(.neq, l, r)
            case "<": return .binary(.lt, l, r)
            case "<=": return .binary(.lte, l, r)
            case ">": return .binary(.gt, l, r)
            case ">=": return .binary(.gte, l, r)
            case "+": return .binary(.add, l, r)
            case "-": return .binary(.sub, l, r)
            case "*": return .binary(.mul, l, r)
            case "/": return .binary(.div, l, r)
            case "%": return .binary(.mod, l, r)
            case "...": return .binary(.dotDot, l, r)
            case "..<": return .binary(.dotDot, l, .binary(.sub, r, .int(1)))
            default: throw SwiftTranspileError("Unsupported binary operator '\(op)'")
            }

        case .ternary(let c, let t, let e):
            return try .ifThenElse(
                condition: lowerExpr(c, env: env),
                thenBranch: lowerExpr(t, env: env),
                elseBranch: lowerExpr(e, env: env)
            )

        case .member(let base, let member):
            // `self.foo` -> `foo`
            if case .identifier("self") = base {
                return env[member] ?? .identifier(member)
            }
            // `EnumType.caseName` -> `"caseName"`
            if enumCases.contains(member) {
                return .string(member)
            }
            let b = try lowerExpr(base, env: env)
            switch member {
            case "count":
                // Works for sequences (`Len`) if array or sets (`Cardinality`) — use Len for sequences and Cardinality
                // for sets via helper
                return .apply(.identifier("Cardinality"), [b])
            case "isEmpty":
                return .binary(.eq, b, .setLiteral([]))
            case "first":
                return .apply(.identifier("Head"), [b])
            default:
                return .field(b, member)
            }

        case .subscriptAccess(let base, let idx):
            return try .index(lowerExpr(base, env: env), [lowerExpr(idx, env: env)])

        case .call(let callee, let args, let trailing):
            return try lowerCall(callee: callee, args: args, trailing: trailing, env: env)

        case .awaitExpr(let inner):
            return try lowerExpr(inner, env: env)

        case .closure:
            throw SwiftTranspileError("Standalone closures are only supported inside quantifiers or either()")
        }
    }

    private func lowerCall(
        callee: SwiftExpr,
        args: [SwiftCallArg],
        trailing: SwiftClosure?,
        env: [String: TLAExpr]
    ) throws -> TLAExpr {
        // Set([...]) constructor
        if case .identifier("Set") = callee {
            if args.isEmpty { return .setLiteral([]) }
            if case .array(let elems) = args[0].value {
                return try .setLiteral(elems.map { try lowerExpr($0, env: env) })
            }
            return try lowerExpr(args[0].value, env: env)
        }

        // Temporal & logical helpers
        if case .identifier(let name) = callee {
            switch name {
            case "always":
                guard let a = args.first else { throw SwiftTranspileError("always() requires 1 argument") }
                return try .unary(.always, lowerExpr(a.value, env: env))
            case "eventually":
                guard let a = args.first else { throw SwiftTranspileError("eventually() requires 1 argument") }
                return try .unary(.eventually, lowerExpr(a.value, env: env))
            case "alwaysEventually":
                guard let a = args.first else { throw SwiftTranspileError("alwaysEventually() requires 1 argument") }
                return try .unary(.always, .unary(.eventually, lowerExpr(a.value, env: env)))
            case "eventuallyAlways":
                guard let a = args.first else { throw SwiftTranspileError("eventuallyAlways() requires 1 argument") }
                return try .unary(.eventually, .unary(.always, lowerExpr(a.value, env: env)))
            case "leadsTo":
                guard args.count == 2 else { throw SwiftTranspileError("leadsTo(p, q) requires 2 arguments") }
                return try .binary(.leadsTo, lowerExpr(args[0].value, env: env), lowerExpr(args[1].value, env: env))
            case "implies":
                guard args.count == 2 else { throw SwiftTranspileError("implies(p, q) requires 2 arguments") }
                return try .binary(.implies, lowerExpr(args[0].value, env: env), lowerExpr(args[1].value, env: env))
            case "forall", "exists":
                guard let domArg = args.first, let closure = trailing else {
                    throw SwiftTranspileError("\(name)(in: dom) { x in ... } requires a domain and closure")
                }
                let varName = closure.params.first ?? "x"
                let dom = try lowerExpr(domArg.value, env: env)
                var subEnv = env
                subEnv[varName] = .identifier(varName)
                guard let bodyExpr = extractClosureExpr(closure) else {
                    throw SwiftTranspileError("\(name) closure must contain a boolean expression")
                }
                let body = try lowerExpr(bodyExpr, env: subEnv)
                let bound = [TLAQuantifierBound(names: [varName], domain: dom)]
                return name == "forall" ? .forall(bounds: bound, body: body) : .exists(bounds: bound, body: body)
            case "min":
                guard args.count == 2 else { throw SwiftTranspileError("min() requires 2 arguments") }
                return try .apply(
                    .identifier("Min"),
                    [lowerExpr(args[0].value, env: env), lowerExpr(args[1].value, env: env)]
                )
            case "max":
                guard args.count == 2 else { throw SwiftTranspileError("max() requires 2 arguments") }
                return try .apply(
                    .identifier("Max"),
                    [lowerExpr(args[0].value, env: env), lowerExpr(args[1].value, env: env)]
                )
            case "len", "count":
                guard let a = args.first else { throw SwiftTranspileError("\(name)() requires 1 argument") }
                return try .apply(.identifier("Len"), [lowerExpr(a.value, env: env)])
            case "cardinality":
                guard let a = args.first else { throw SwiftTranspileError("cardinality() requires 1 argument") }
                return try .apply(.identifier("Cardinality"), [lowerExpr(a.value, env: env)])
            default:
                let loweredArgs = try args.map { try lowerExpr($0.value, env: env) }
                return .apply(.identifier(name), loweredArgs)
            }
        }

        // Member calls: `set.contains(x)`, `set.union(other)`, `set.intersection(other)`, `set.subtracting(other)`
        if case .member(let base, let method) = callee {
            let b = try lowerExpr(base, env: env)
            switch method {
            case "contains":
                guard let a = args.first else { throw SwiftTranspileError("contains() requires 1 argument") }
                return try .binary(.in, lowerExpr(a.value, env: env), b)
            case "union":
                guard let a = args.first else { throw SwiftTranspileError("union() requires 1 argument") }
                return try .binary(.cup, b, lowerExpr(a.value, env: env))
            case "intersection":
                guard let a = args.first else { throw SwiftTranspileError("intersection() requires 1 argument") }
                return try .binary(.cap, b, lowerExpr(a.value, env: env))
            case "subtracting":
                guard let a = args.first else { throw SwiftTranspileError("subtracting() requires 1 argument") }
                return try .binary(.setMinus, b, lowerExpr(a.value, env: env))
            case "isSubset":
                guard let a = args.first else { throw SwiftTranspileError("isSubset(of:) requires 1 argument") }
                return try .binary(.subseteq, b, lowerExpr(a.value, env: env))
            default:
                throw SwiftTranspileError("Unsupported method call '.\(method)()'")
            }
        }

        throw SwiftTranspileError("Unsupported call expression")
    }

    private func extractClosureExpr(_ closure: SwiftClosure) -> SwiftExpr? {
        guard let last = closure.body.last else { return nil }
        switch last {
        case .expr(let e): return e
        case .return(let e): return e
        default: return nil
        }
    }
}
