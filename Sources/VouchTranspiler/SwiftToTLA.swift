import Foundation
import VouchCore

/// The TLA+ constant that stands for Swift's `nil`.
let swiftNilConstant = "Nil"

private extension SwiftVarDecl {
    /// `var token: Int?` with no initializer starts as `nil`, as in Swift.
    var isImplicitlyNil: Bool {
        guard !isLet, initializer == nil, let typeName else { return false }
        let type = typeName.trimmingCharacters(in: .whitespaces)
        return type.hasSuffix("?") || type.hasPrefix("Optional<")
    }
}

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
        // One file is one specification. Checking only the first declaration and reporting PASS for the whole file
        // would silently skip everything else, so anything beyond a single spec is an error.
        guard let primaryType = file.types.first else {
            return try transpileTopLevel(file)
        }
        if file.types.count > 1 {
            let names = file.types.map { "'\($0.name)'" }.joined(separator: ", ")
            throw SwiftTranspileError(
                "File declares \(file.types.count) types (\(names)) but only one specification per file can be "
                    + "checked. Move each type into its own file so none is skipped."
            )
        }
        let strayFuncs = file.topLevelFuncs.map { "func '\($0.name)' (line \($0.location.line))" }
        let strayVars = file.topLevelVars.map { "'\($0.name)' (line \($0.location.line))" }
        if !strayFuncs.isEmpty || !strayVars.isEmpty {
            throw SwiftTranspileError(
                "File mixes \(primaryType.kind.rawValue) '\(primaryType.name)' with top-level declarations "
                    + "(\((strayFuncs + strayVars).joined(separator: ", "))) that would not be checked. "
                    + "Move them inside '\(primaryType.name)' or into a separate spec file."
            )
        }
        return try transpileType(primaryType, fileEnums: file.enums)
    }

    /// Lowers one function body, tagging any transpile error with the function it came from.
    private func lowering<T>(_ kind: String, _ name: String, _ location: SourceLocation, _ body: () throws -> T)
        throws -> T {
        do {
            return try body()
        } catch let error as SwiftTranspileError {
            if error.message.contains("(line ") { throw error }
            throw SwiftTranspileError("in \(kind) '\(name)' (line \(location.line)): \(error.message)")
        }
    }

    /// Function parameters have no model (there is no caller supplying arguments), so referencing one would be an
    /// unbound name at check time. Reject up front with the fix.
    private func rejectParameters(_ fn: SwiftFuncDecl) throws {
        guard let first = fn.params.first else { return }
        throw SwiftTranspileError(
            "func '\(fn.name)' (line \(fn.location.line)) takes parameter '\(first.name)', but function parameters "
                + "are not supported. Model the argument as a nondeterministic choice inside the body instead: "
                + "`let \(first.name) = choose(in: <domain>)`."
        )
    }

    /// Calls to the spec's own actions are not inlined; dropping them would lose their effect on the state.
    private func rejectOwnMethodCalls(in fn: SwiftFuncDecl, actionNames: Set<String>) throws {
        try SwiftASTWalk.forEachExpr(in: fn.body) { expr in
            guard case .call(let callee, _, _) = expr else { return }
            let target: String? = switch callee {
            case .identifier(let name): name
            case .member(.identifier("self"), let name): name
            default: nil
            }
            if let target, actionNames.contains(target) {
                throw SwiftTranspileError(
                    "func '\(fn.name)' (line \(fn.location.line)) calls '\(target)()', another action of this spec. "
                        + "Calls between actions are not inlined; copy the statements into '\(fn.name)' instead."
                )
            }
        }
    }

    // MARK: - Top-Level Spec (`var`, `func`, `func -> Bool`)

    private func transpileTopLevel(_ file: SwiftSpecFile) throws -> TranspileOutput {
        let ctx = LoweringContext(
            enumCases: collectEnumCases(file.enums),
            stateVars: file.topLevelVars.filter { !$0.isLet }.map(\.name),
            constNames: file.topLevelVars.filter(\.isLet).map(\.name),
            taskVarName: nil,
            persistedLocals: [],
            collectionKinds: collectionKinds(of: file.topLevelVars)
        )
        let declaredActions = Set(
            file.topLevelFuncs.filter { !isLivenessFunc($0) && !isInvariantFunc($0) }.map(\.name)
        )
        for fn in file.topLevelFuncs {
            try rejectParameters(fn)
            try rejectOwnMethodCalls(in: fn, actionNames: declaredActions)
        }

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
                TLADefinition(name: v.name, body: ctx.lowerInitializer(initExpr, of: v.name))
            )
        }

        // Emit `Init`
        let initConj = try file.topLevelVars.filter { !$0.isLet }.map { v -> TLAExpr in
            guard let initExpr = v.initializer else {
                if v.isImplicitlyNil { return .binary(.eq, .identifier(v.name), .identifier(swiftNilConstant)) }
                throw SwiftTranspileError("State variable '\(v.name)' requires an initial value")
            }
            return try .binary(.eq, .identifier(v.name), ctx.lowerInitializer(initExpr, of: v.name))
        }
        definitions.append(TLADefinition(name: "Init", body: initConj.count == 1 ? initConj[0] : .conj(initConj)))

        // Classify functions into invariants, liveness properties, helpers, and actions
        for fn in file.topLevelFuncs {
            if isLivenessFunc(fn) {
                let expr = try lowering("func", fn.name, fn.location) { try lowerPredicateBody(fn.body, ctx: ctx) }
                definitions.append(TLADefinition(name: fn.name, body: expr))
                properties.append(fn.name)
            } else if isInvariantFunc(fn) {
                let expr = try lowering("func", fn.name, fn.location) { try lowerPredicateBody(fn.body, ctx: ctx) }
                definitions.append(TLADefinition(name: fn.name, body: expr))
                invariants.append(fn.name)
            } else {
                let actionExpr = try lowering("func", fn.name, fn.location) {
                    try lowerActionBody(fn.body, ctx: ctx)
                }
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
        let actionFuncs = decl.funcs.filter { !isInvariantFunc($0) && !isLivenessFunc($0) }
        if !isActor {
            if let asyncMethod = actionFuncs.first(where: { $0.isAsync || ActorSplitter.containsAwait($0.body) }) {
                throw SwiftTranspileError(
                    "\(decl.kind.rawValue) '\(decl.name)' defines async method '\(asyncMethod.name)' "
                        + "(line \(asyncMethod.location.line)), which cannot be modeled as a single atomic step. "
                        + "Declare '\(decl.name)' as an 'actor' so interleavings across suspension points are checked."
                )
            }
        }
        let asyncMethods = isActor ? actionFuncs.filter(\.isAsync) : []
        let usesConcurrency = isActor && !asyncMethods.isEmpty

        var splitMethods: [SplitActorMethod] = []
        var persistedLocals: [String] = []
        if usesConcurrency {
            var localSet: Set<String> = []
            for m in asyncMethods {
                let split = try ActorSplitter.split(method: m)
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
            persistedLocals: Set(persistedLocals),
            collectionKinds: collectionKinds(of: decl.vars)
        )
        let actionNames = Set(decl.funcs.filter { !isLivenessFunc($0) && !isInvariantFunc($0) }.map(\.name))
        for fn in decl.funcs {
            try rejectParameters(fn)
            try rejectOwnMethodCalls(in: fn, actionNames: actionNames)
        }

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
                TLADefinition(name: c.name, body: ctx.lowerInitializer(initExpr, of: c.name))
            )
        }

        // Init
        var initConj: [TLAExpr] = []
        for v in decl.vars where !v.isLet {
            guard let initExpr = v.initializer else {
                if v.isImplicitlyNil {
                    initConj.append(.binary(.eq, .identifier(v.name), .identifier(swiftNilConstant)))
                    continue
                }
                throw SwiftTranspileError("Stored property '\(v.name)' requires an initial value")
            }
            try initConj.append(.binary(.eq, .identifier(v.name), ctx.lowerInitializer(initExpr, of: v.name)))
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
                            body: .identifier(swiftNilConstant)
                        )
                    )
                )
            }
        }
        definitions.append(TLADefinition(name: "Init", body: initConj.count == 1 ? initConj[0] : .conj(initConj)))

        // Computed properties -> invariants or liveness properties
        for comp in decl.computedVars {
            let expr = try lowering("property", comp.name, comp.location) {
                try lowerPredicateBody(comp.body, ctx: ctx)
            }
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
                let expr = try lowering("func", fn.name, fn.location) { try lowerPredicateBody(fn.body, ctx: ctx) }
                definitions.append(TLADefinition(name: fn.name, body: expr))
                properties.append(fn.name)
                continue
            }
            if isInvariantFunc(fn) {
                let expr = try lowering("func", fn.name, fn.location) { try lowerPredicateBody(fn.body, ctx: ctx) }
                definitions.append(TLADefinition(name: fn.name, body: expr))
                invariants.append(fn.name)
                continue
            }

            if let split = splitByName[fn.name] {
                // Emit one parameterized TLA+ action per atomic step of this async actor method
                var stepCalls: [TLAExpr] = []
                for step in split.steps {
                    let stepExpr = try lowering("func", fn.name, fn.location) { try lowerActorStep(step, ctx: ctx) }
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
                let actionExpr = try lowering("func", fn.name, fn.location) {
                    try lowerActionBody(fn.body, ctx: ctx)
                }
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

        var defs = try helperDefinitions(usedBy: definitions) + definitions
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

        var module = TLAModule(
            name: name,
            extends: ["Integers", "Sequences", "FiniteSets", "TLC"],
            constants: [],
            variables: stateVars,
            definitions: defs
        )
        var config = TLAConfig(
            specification: "Spec",
            invariants: invariants,
            properties: properties,
            checkDeadlock: checkDeadlock
        )
        // Swift's `nil` becomes a model value. A model value is unequal to every other value, so
        // `token = Nil` is well-defined whatever `token` holds. (A string stand-in is not: TLC refuses
        // to compare a string with an integer.) It is declared only when the module uses it.
        let usesNil = TLAFormatter.format(module: module)
            .range(of: "\\b\(swiftNilConstant)\\b", options: .regularExpression) != nil
        if usesNil {
            module = TLAModule(
                name: name,
                extends: module.extends,
                constants: [swiftNilConstant],
                variables: stateVars,
                definitions: defs
            )
            config.constants[swiftNilConstant] = .modelValue(swiftNilConstant)
        }
        return TranspileOutput(module: module, config: config)
    }

    /// Emits definitions for the helper operators the lowering refers to, so the generated module is self-contained
    /// (`Min`/`Max` are not standard-module operators, and Swift's `/` and `%` truncate toward zero whereas TLA+
    /// `\div` and `%` floor).
    private func helperDefinitions(usedBy definitions: [TLADefinition]) throws -> [TLADefinition] {
        let text = TLAFormatter.format(
            module: TLAModule(name: "Probe", extends: [], constants: [], variables: [], definitions: definitions)
        )
        // Parameter names carry a `__` suffix so they can never shadow a state variable of the spec.
        let params = ["a__", "b__"]
        var helpers: [TLADefinition] = []
        func define(_ name: String, _ body: String, params: [String] = params) throws {
            try helpers.append(TLADefinition(name: name, params: params, body: TLAParser.parseExpression(body)))
        }
        if text.contains("Min(") {
            try define("Min", "IF a__ < b__ THEN a__ ELSE b__")
        }
        if text.contains("Max(") {
            try define("Max", "IF a__ > b__ THEN a__ ELSE b__")
        }
        if text.contains("SwiftDiv(") || text.contains("SwiftMod(") {
            try define("SwiftAbs", "IF a__ < 0 THEN 0 - a__ ELSE a__", params: ["a__"])
            try define(
                "SwiftDiv",
                "IF (a__ < 0) = (b__ < 0) THEN SwiftAbs(a__) \\div SwiftAbs(b__) "
                    + "ELSE 0 - (SwiftAbs(a__) \\div SwiftAbs(b__))"
            )
        }
        if text.contains("SwiftMod(") {
            try define("SwiftMod", "a__ - (b__ * SwiftDiv(a__, b__))")
        }
        return helpers
    }

    private func collectionKinds(of vars: [SwiftVarDecl]) -> [String: CollectionKind] {
        var kinds: [String: CollectionKind] = [:]
        for v in vars {
            if let kind = CollectionKind.infer(typeName: v.typeName, initializer: v.initializer) {
                kinds[v.name] = kind
            }
        }
        return kinds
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
        let paths = try executeStatements(stmts, paths: [initial], ctx: ctx, startsCall: true)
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

        // Only the first step of a call may treat a failed `guard ... else { return }` as "the call is not enabled";
        // after a suspension the task is mid-call, so a failed guard must END the call (pc returns to idle).
        let paths = try executeStatements(
            step.stmts, paths: [initial], ctx: ctx, startsCall: step.fromLabel == "idle"
        )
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

    /// `true` while the path has not changed any state variable (so abandoning it is indistinguishable from never
    /// having started the call).
    private func isUnmodified(_ path: SymbolicPath, ctx: LoweringContext) -> Bool {
        ctx.stateVars.allSatisfy { v in
            guard let expr = path.stateEnv[v] else { return true }
            return expr == .identifier(v)
        }
    }

    private func stripAwait(_ expr: SwiftExpr) -> SwiftExpr {
        if case .awaitExpr(let inner) = expr { return inner }
        return expr
    }

    private func executeStatements(
        _ stmts: [SwiftStmt],
        paths: [SymbolicPath],
        ctx: LoweringContext,
        startsCall: Bool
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
                case .varDecl(let name, _, let rawValue):
                    // In a non-suspending context (struct / top-level spec) a top-level `await` is sequential.
                    let valExpr = stripAwait(rawValue)
                    if let domain = try extractChooseDomain(valExpr, env: env, stateEnv: path.stateEnv, ctx: ctx) {
                        var copy = path
                        let shadows = ctx.stateVars.contains(name)
                            || ctx.constNames.contains(name)
                            || copy.choices.contains { $0.name == name }
                        let binderName = shadows ? "_choice_\(name)_\(copy.choices.count + 1)" : name
                        copy.choices.append((name: binderName, domain: domain))
                        copy.localEnv[name] = .identifier(binderName)
                        if ctx.persistedLocals.contains(name) {
                            let base = copy.stateEnv["local_\(name)"] ?? .identifier("local_\(name)")
                            copy.stateEnv["local_\(name)"] = .except(
                                base: base,
                                updates: [
                                    TLAExceptUpdate(
                                        path: [.index([.identifier("t")])], value: .identifier(binderName)
                                    ),
                                ]
                            )
                        }
                        nextPaths.append(copy)
                    } else {
                        let lowered = try ctx.lowerExpr(valExpr, env: env, stateEnv: path.stateEnv)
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

                case .assign(let target, let op, let rawValue):
                    let valExpr = stripAwait(rawValue)
                    var copy = path
                    let rhsExpr: TLAExpr
                    if let domain = try extractChooseDomain(valExpr, env: env, stateEnv: path.stateEnv, ctx: ctx) {
                        let fresh = "__choice_\(copy.choices.count + 1)"
                        copy.choices.append((name: fresh, domain: domain))
                        rhsExpr = .identifier(fresh)
                    } else {
                        rhsExpr = try ctx.lowerExpr(valExpr, env: env, stateEnv: path.stateEnv)
                    }
                    try applyAssignment(target: target, op: op, rhs: rhsExpr, path: &copy, env: env, ctx: ctx)
                    nextPaths.append(copy)

                case .guard(let cond, let elseBody):
                    let c = try ctx.lowerExpr(cond, env: env, stateEnv: path.stateEnv)
                    var okPath = path
                    okPath.guards.append(c)
                    nextPaths.append(okPath)

                    // A failed guard whose else-body only returns/throws, reached at the very start of a call
                    // before any state change, is a clean TLA+ enabling condition (the action is simply disabled).
                    // Otherwise the else-branch is a real path: it keeps the mutations made so far and ENDS the call.
                    let onlyReturn = elseBody.allSatisfy { stmt in
                        if case .return = stmt { return true }
                        return false
                    }
                    if onlyReturn {
                        for elseStmt in elseBody {
                            if case .return(.some(let retExpr)) = elseStmt {
                                try validateActionReturn(retExpr, env: env, stateEnv: path.stateEnv, ctx: ctx)
                            }
                        }
                    }
                    if !(onlyReturn && startsCall && isUnmodified(path, ctx: ctx)) {
                        var elsePath = path
                        elsePath.guards.append(.unary(.not, c))
                        var res = try executeStatements(
                            elseBody, paths: [elsePath], ctx: ctx, startsCall: startsCall
                        )
                        // Swift requires a guard's else-body to exit the scope.
                        for i in res.indices {
                            res[i].returned = true
                        }
                        nextPaths.append(contentsOf: res)
                    }

                case .if(let cond, let thenBody, let elseBody):
                    let c = try ctx.lowerExpr(cond, env: env, stateEnv: path.stateEnv)
                    var thenPath = path
                    thenPath.guards.append(c)
                    try nextPaths.append(contentsOf: executeStatements(
                        thenBody,
                        paths: [thenPath],
                        ctx: ctx,
                        startsCall: startsCall
                    ))

                    var elsePath = path
                    elsePath.guards.append(.unary(.not, c))
                    if elseBody.isEmpty {
                        nextPaths.append(elsePath)
                    } else {
                        try nextPaths.append(contentsOf: executeStatements(
                            elseBody,
                            paths: [elsePath],
                            ctx: ctx,
                            startsCall: startsCall
                        ))
                    }

                case .switch(let subject, let cases):
                    let subjExpr = try ctx.lowerExpr(subject, env: env, stateEnv: path.stateEnv)
                    var priorConds: [TLAExpr] = []
                    for c in cases {
                        var casePath = path
                        if c.isDefault {
                            for prev in priorConds {
                                casePath.guards.append(.unary(.not, prev))
                            }
                        } else {
                            let matchConds = try c.patterns.map { pat -> TLAExpr in
                                try .binary(.eq, subjExpr, ctx.lowerExpr(pat, env: env, stateEnv: path.stateEnv))
                            }
                            let armCond = matchConds.count == 1 ? matchConds[0] : .disj(matchConds)
                            casePath.guards.append(armCond)
                            priorConds.append(armCond)
                        }
                        try nextPaths.append(contentsOf: executeStatements(
                            c.body,
                            paths: [casePath],
                            ctx: ctx,
                            startsCall: startsCall
                        ))
                    }

                case .either(let branches):
                    for branch in branches {
                        try nextPaths.append(contentsOf: executeStatements(
                            branch,
                            paths: [path],
                            ctx: ctx,
                            startsCall: startsCall
                        ))
                    }

                case .return(let expr):
                    if let expr {
                        try validateActionReturn(expr, env: env, stateEnv: path.stateEnv, ctx: ctx)
                    }
                    var copy = path
                    copy.returned = true
                    nextPaths.append(copy)

                case .expr(let e):
                    // Support mutating method calls like `arr.append(x)`, `set.insert(x)`, `set.remove(x)`,
                    // `flag.toggle()`, `assume(cond)`. Anything else has no model: dropping it would silently
                    // discard whatever the statement does, so it is an error.
                    var copy = path
                    guard try applyMutatingCall(e, path: &copy, env: env, ctx: ctx) else {
                        throw SwiftTranspileError(
                            "Unsupported statement `\(SwiftASTWalk.describe(e))`: it is not an assignment, a supported "
                                + "mutation (append/insert/remove/removeFirst/toggle on a stored property), "
                                + "`assume(...)`, or `await`. Its effect would be dropped, so it is rejected."
                        )
                    }
                    nextPaths.append(copy)

                case .awaitStmt:
                    nextPaths.append(path)
                }
            }
            current = nextPaths
        }
        return current
    }

    private func validateActionReturn(
        _ expr: SwiftExpr,
        env: [String: TLAExpr],
        stateEnv: [String: TLAExpr],
        ctx: LoweringContext
    ) throws {
        do {
            _ = try ctx.lowerExpr(expr, env: env, stateEnv: stateEnv)
        } catch let error as SwiftTranspileError {
            throw SwiftTranspileError(
                "Unsupported return expression `return \(SwiftASTWalk.describe(expr))`: \(error.message). "
                    + "Extract any mutation into its own statement before `return`."
            )
        }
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
            if path.localEnv[name] == nil, ctx.stateVars.contains(name) {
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
            guard ctx.stateVars.contains(prop) else {
                throw SwiftTranspileError("Unknown stored property 'self.\(prop)'")
            }
            let currentExpr = path.stateEnv[prop] ?? .identifier(prop)
            path.stateEnv[prop] = combineAssign(op: op, lhs: currentExpr, rhs: rhs)

        case .subscriptAccess(let baseExpr, let idxExpr):
            let name: String
            let isExplicitSelf: Bool
            switch baseExpr {
            case .identifier(let n):
                name = n
                isExplicitSelf = false
            case .member(.identifier("self"), let prop):
                name = prop
                isExplicitSelf = true
            default:
                throw SwiftTranspileError("Subscript assignment only supported on variable identifiers")
            }
            let isStateTarget = isExplicitSelf || (path.localEnv[name] == nil && ctx.stateVars.contains(name))
            let rawKeyExpr = try ctx.lowerExpr(idxExpr, env: env, stateEnv: path.stateEnv)
            let curBase = isStateTarget
                ? (path.stateEnv[name] ?? .identifier(name))
                : (env[name] ?? .identifier(name))
            let isSequence = ctx.collectionKind(of: baseExpr) == .sequence
            let keyExpr = isSequence ? ctx.shiftSequenceIndex(rawKeyExpr) : rawKeyExpr
            let newVal: TLAExpr
            if op == .assign {
                newVal = rhs
            } else {
                let curElem = TLAExpr.index(curBase, [keyExpr])
                newVal = combineAssign(op: op, lhs: curElem, rhs: rhs)
            }
            let updatedCollection: TLAExpr = if isSequence {
                // Keep TLA+ sequences as sequences (and check 1..Len bounds) via EXCEPT.
                .except(base: curBase, updates: [TLAExceptUpdate(path: [.index([keyExpr])], value: newVal)])
            } else {
                // Use `(k :> v) @@ dict` so inserting a new dictionary key works cleanly as well as updating.
                .binary(.mergeFunc, .binary(.mapTo, keyExpr, newVal), curBase)
            }
            if isStateTarget {
                path.stateEnv[name] = updatedCollection
            } else {
                path.localEnv[name] = updatedCollection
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
            try path.guards.append(ctx.lowerExpr(first.value, env: env, stateEnv: path.stateEnv))
            return true
        }

        // `varName.append(x)`, `varName.insert(x)`, `varName.remove(x)`, `varName.removeFirst()`, `varName.toggle()`
        // (optionally spelled `self.varName.…`)
        guard case .member(let receiver, let method) = callee else { return false }
        let receiverTarget: (name: String, isExplicitSelf: Bool)? = switch receiver {
        case .identifier(let name): (name, false)
        case .member(.identifier("self"), let name): (name, true)
        default: nil
        }
        if let target = receiverTarget,
           ctx.stateVars.contains(target.name),
           target.isExplicitSelf || path.localEnv[target.name] == nil {
            let varName = target.name
            let cur = path.stateEnv[varName] ?? .identifier(varName)
            switch method {
            case "toggle":
                guard args.isEmpty else { return false }
                path.stateEnv[varName] = .unary(.not, cur)
                return true
            case "append":
                guard let arg = args.first else { return false }
                let val = try ctx.lowerExpr(arg.value, env: env, stateEnv: path.stateEnv)
                path.stateEnv[varName] = .apply(.identifier("Append"), [cur, val])
                return true
            case "removeFirst":
                path.guards.append(.binary(.gt, .apply(.identifier("Len"), [cur]), .int(0)))
                path.stateEnv[varName] = .apply(.identifier("Tail"), [cur])
                return true
            case "insert":
                guard let arg = args.first else { return false }
                let val = try ctx.lowerExpr(arg.value, env: env, stateEnv: path.stateEnv)
                path.stateEnv[varName] = .binary(.cup, cur, .setLiteral([val]))
                return true
            case "remove":
                guard let arg = args.first else { return false }
                let val = try ctx.lowerExpr(arg.value, env: env, stateEnv: path.stateEnv)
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
        stateEnv: [String: TLAExpr],
        ctx: LoweringContext
    ) throws -> TLAExpr? {
        guard case .call(let callee, let args, _) = stripAwait(expr) else { return nil }
        let isChoose = switch callee {
        case .identifier("choose"): true
        case .member(.identifier("TLA"), "choose"): true
        default: false
        }
        guard isChoose, let first = args.first else { return nil }
        return try ctx.lowerExpr(first.value, env: env, stateEnv: stateEnv)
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
    /// Statically-known collection shape of stored properties (from their type annotation or initializer).
    let collectionKinds: [String: CollectionKind]

    /// Operators of the standard modules the generated spec EXTENDS (plus `TLC` helpers) that may be called by name.
    static let knownOperators: Set<String> = [
        "Len", "Head", "Tail", "Append", "SubSeq", "Cardinality", "IsFiniteSet", "ToString", "PrintT",
    ]

    func collectionKind(of expr: SwiftExpr) -> CollectionKind? {
        switch expr {
        case .identifier(let name):
            collectionKinds[name]
        case .member(.identifier("self"), let name):
            collectionKinds[name]
        case .array:
            .sequence
        case .dictionary:
            .dictionary
        case .call(.identifier("Set"), _, _):
            .set
        case .call(.member(_, let method), _, _)
            where ["union", "intersection", "subtracting"].contains(method):
            .set
        default:
            nil
        }
    }

    /// Lowers a stored property's initializer; an array literal initializing a `Set` is a set, not a sequence.
    func lowerInitializer(_ expr: SwiftExpr, of name: String) throws -> TLAExpr {
        if collectionKinds[name] == .set, case .array(let elems) = expr {
            return try .setLiteral(elems.map { try lowerExpr($0, env: identityStateEnv()) })
        }
        return try lowerExpr(expr, env: identityStateEnv())
    }

    func identityStateEnv() -> [String: TLAExpr] {
        var dict: [String: TLAExpr] = [:]
        for v in stateVars {
            dict[v] = .identifier(v)
        }
        return dict
    }

    /// Converts a 0-based Swift array index to a 1-based TLA+ sequence index.
    func shiftSequenceIndex(_ idx: TLAExpr) -> TLAExpr {
        if case .int(let n) = idx {
            return .int(n + 1)
        }
        return .binary(.add, idx, .int(1))
    }

    func lowerExpr(_ expr: SwiftExpr, env: [String: TLAExpr], stateEnv: [String: TLAExpr]? = nil) throws -> TLAExpr {
        switch expr {
        case .bool(let b): return .bool(b)

        case .int(let i): return .int(i)

        case .string(let s): return .string(s)

        case .nilLiteral: return .identifier(swiftNilConstant)

        case .dotCase(let c): return .string(c)

        case .identifier(let name):
            if let mapped = env[name] { return mapped }
            return .identifier(name)

        case .array(let elems):
            return try .tuple(elems.map { try lowerExpr($0, env: env, stateEnv: stateEnv) })

        case .dictionary(let pairs):
            var acc: TLAExpr?
            for entry in pairs {
                let mapped = try TLAExpr.binary(
                    .mapTo, lowerExpr(entry.key, env: env, stateEnv: stateEnv),
                    lowerExpr(entry.value, env: env, stateEnv: stateEnv)
                )
                acc = acc.map { .binary(.mergeFunc, $0, mapped) } ?? mapped
            }
            return acc ?? .tuple([])

        case .tuple(let elems):
            return try .tuple(elems.map { try lowerExpr($0, env: env, stateEnv: stateEnv) })

        case .unary(let op, let operand):
            let sub = try lowerExpr(operand, env: env, stateEnv: stateEnv)
            switch op {
            case "!": return .unary(.not, sub)
            case "-": return .unary(.negate, sub)
            default: throw SwiftTranspileError("Unsupported unary operator '\(op)'")
            }

        case .binary(let op, let lhs, let rhs):
            let l = try lowerExpr(lhs, env: env, stateEnv: stateEnv)
            let r = try lowerExpr(rhs, env: env, stateEnv: stateEnv)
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
            // Swift truncates toward zero; TLA+ `\div` / `%` floor. Go through helpers with Swift semantics.
            case "/": return .apply(.identifier("SwiftDiv"), [l, r])
            case "%": return .apply(.identifier("SwiftMod"), [l, r])
            case "...": return .binary(.dotDot, l, r)
            case "..<": return .binary(.dotDot, l, .binary(.sub, r, .int(1)))
            default: throw SwiftTranspileError("Unsupported binary operator '\(op)'")
            }

        case .ternary(let c, let t, let e):
            return try .ifThenElse(
                condition: lowerExpr(c, env: env, stateEnv: stateEnv),
                thenBranch: lowerExpr(t, env: env, stateEnv: stateEnv),
                elseBranch: lowerExpr(e, env: env, stateEnv: stateEnv)
            )

        case .member(let base, let member):
            // `self.foo` always resolves against stored properties (never shadowed by a local named `foo`).
            if case .identifier("self") = base {
                return (stateEnv ?? env)[member] ?? .identifier(member)
            }
            // `EnumType.caseName` -> `"caseName"`
            if enumCases.contains(member) {
                return .string(member)
            }
            let b = try lowerExpr(base, env: env, stateEnv: stateEnv)
            let kind = collectionKind(of: base)
            switch member {
            case "count":
                switch kind {
                case .sequence: return .apply(.identifier("Len"), [b])
                case .dictionary: return .apply(.identifier("Cardinality"), [.unary(.domain, b)])
                case .set, nil: return .apply(.identifier("Cardinality"), [b])
                }
            case "isEmpty":
                // Arrays are sequences (`<<>>`), sets are `{}`, dictionaries are functions: the empty test differs.
                switch kind {
                case .sequence: return .binary(.eq, b, .tuple([]))
                case .set: return .binary(.eq, b, .setLiteral([]))
                case .dictionary: return .binary(.eq, .unary(.domain, b), .setLiteral([]))
                case nil: return .binary(.or, .binary(.eq, b, .setLiteral([])), .binary(.eq, b, .tuple([])))
                }
            case "first":
                return .apply(.identifier("Head"), [b])
            default:
                return .field(b, member)
            }

        case .subscriptAccess(let base, let idx):
            let loweredBase = try lowerExpr(base, env: env, stateEnv: stateEnv)
            let rawIdx = try lowerExpr(idx, env: env, stateEnv: stateEnv)
            let loweredIdx = collectionKind(of: base) == .sequence ? shiftSequenceIndex(rawIdx) : rawIdx
            return .index(loweredBase, [loweredIdx])

        case .call(let callee, let args, let trailing):
            return try lowerCall(callee: callee, args: args, trailing: trailing, env: env, stateEnv: stateEnv)

        case .awaitExpr(let inner):
            // Lowering this as a plain call would make the surrounding code atomic and hide every interleaving.
            throw SwiftTranspileError(
                "await in unsupported position: `await \(SwiftASTWalk.describe(inner))` is nested inside a larger "
                    + "expression. Hoist it into its own statement (e.g. `let r = await choose(in: ...)`)."
            )

        case .closure:
            throw SwiftTranspileError("Standalone closures are only supported inside quantifiers or either()")
        }
    }

    private func lowerCall(
        callee: SwiftExpr,
        args: [SwiftCallArg],
        trailing: SwiftClosure?,
        env: [String: TLAExpr],
        stateEnv: [String: TLAExpr]?
    ) throws -> TLAExpr {
        // Set([...]) constructor
        if case .identifier("Set") = callee {
            if args.isEmpty { return .setLiteral([]) }
            if case .array(let elems) = args[0].value {
                return try .setLiteral(elems.map { try lowerExpr($0, env: env, stateEnv: stateEnv) })
            }
            return try lowerExpr(args[0].value, env: env, stateEnv: stateEnv)
        }

        // Temporal & logical helpers
        if case .identifier(let name) = callee {
            switch name {
            case "always":
                guard let a = args.first else { throw SwiftTranspileError("always() requires 1 argument") }
                return try .unary(.always, lowerExpr(a.value, env: env, stateEnv: stateEnv))
            case "eventually":
                guard let a = args.first else { throw SwiftTranspileError("eventually() requires 1 argument") }
                return try .unary(.eventually, lowerExpr(a.value, env: env, stateEnv: stateEnv))
            case "alwaysEventually":
                guard let a = args.first else { throw SwiftTranspileError("alwaysEventually() requires 1 argument") }
                return try .unary(.always, .unary(.eventually, lowerExpr(a.value, env: env, stateEnv: stateEnv)))
            case "eventuallyAlways":
                guard let a = args.first else { throw SwiftTranspileError("eventuallyAlways() requires 1 argument") }
                return try .unary(.eventually, .unary(.always, lowerExpr(a.value, env: env, stateEnv: stateEnv)))
            case "leadsTo":
                guard args.count == 2 else { throw SwiftTranspileError("leadsTo(p, q) requires 2 arguments") }
                return try .binary(
                    .leadsTo, lowerExpr(args[0].value, env: env, stateEnv: stateEnv),
                    lowerExpr(args[1].value, env: env, stateEnv: stateEnv)
                )
            case "implies":
                guard args.count == 2 else { throw SwiftTranspileError("implies(p, q) requires 2 arguments") }
                return try .binary(
                    .implies, lowerExpr(args[0].value, env: env, stateEnv: stateEnv),
                    lowerExpr(args[1].value, env: env, stateEnv: stateEnv)
                )
            case "forall", "exists":
                guard let domArg = args.first, let closure = trailing else {
                    throw SwiftTranspileError("\(name)(in: dom) { x in ... } requires a domain and closure")
                }
                let varName = closure.params.first ?? "x"
                let dom = try lowerExpr(domArg.value, env: env, stateEnv: stateEnv)
                var subEnv = env
                subEnv[varName] = .identifier(varName)
                guard let bodyExpr = extractClosureExpr(closure) else {
                    throw SwiftTranspileError("\(name) closure must contain a boolean expression")
                }
                let body = try lowerExpr(bodyExpr, env: subEnv, stateEnv: stateEnv)
                let bound = [TLAQuantifierBound(names: [varName], domain: dom)]
                return name == "forall" ? .forall(bounds: bound, body: body) : .exists(bounds: bound, body: body)
            case "min":
                guard args.count == 2 else { throw SwiftTranspileError("min() requires 2 arguments") }
                return try .apply(
                    .identifier("Min"),
                    [
                        lowerExpr(args[0].value, env: env, stateEnv: stateEnv),
                        lowerExpr(args[1].value, env: env, stateEnv: stateEnv),
                    ]
                )
            case "max":
                guard args.count == 2 else { throw SwiftTranspileError("max() requires 2 arguments") }
                return try .apply(
                    .identifier("Max"),
                    [
                        lowerExpr(args[0].value, env: env, stateEnv: stateEnv),
                        lowerExpr(args[1].value, env: env, stateEnv: stateEnv),
                    ]
                )
            case "len", "count":
                guard let a = args.first else { throw SwiftTranspileError("\(name)() requires 1 argument") }
                return try .apply(.identifier("Len"), [lowerExpr(a.value, env: env, stateEnv: stateEnv)])
            case "cardinality":
                guard let a = args.first else { throw SwiftTranspileError("cardinality() requires 1 argument") }
                return try .apply(.identifier("Cardinality"), [lowerExpr(a.value, env: env, stateEnv: stateEnv)])
            default:
                // TLA+ standard-module operators may be called directly; any other function has no definition in
                // the generated module (helpers cannot be declared in the Swift subset).
                guard Self.knownOperators.contains(name) else {
                    throw SwiftTranspileError(
                        "Call to unknown function '\(name)(...)': vouch has no model for what it returns. "
                            + "Inline the computation, or model the result with `choose(in: <domain>)`."
                    )
                }
                let loweredArgs = try args.map { try lowerExpr($0.value, env: env, stateEnv: stateEnv) }
                return .apply(.identifier(name), loweredArgs)
            }
        }

        // Member calls: `set.contains(x)`, `set.union(other)`, `set.intersection(other)`, `set.subtracting(other)`
        if case .member(let base, let method) = callee {
            let b = try lowerExpr(base, env: env, stateEnv: stateEnv)
            switch method {
            case "contains":
                guard let a = args.first else { throw SwiftTranspileError("contains() requires 1 argument") }
                let needle = try lowerExpr(a.value, env: env, stateEnv: stateEnv)
                if collectionKind(of: base) == .sequence {
                    // Array membership: some index holds the element
                    return .exists(
                        bounds: [TLAQuantifierBound(names: ["idx__"], domain: .unary(.domain, b))],
                        body: .binary(.eq, .index(b, [.identifier("idx__")]), needle)
                    )
                }
                return .binary(.in, needle, b)
            case "union":
                guard let a = args.first else { throw SwiftTranspileError("union() requires 1 argument") }
                return try .binary(.cup, b, lowerExpr(a.value, env: env, stateEnv: stateEnv))
            case "intersection":
                guard let a = args.first else { throw SwiftTranspileError("intersection() requires 1 argument") }
                return try .binary(.cap, b, lowerExpr(a.value, env: env, stateEnv: stateEnv))
            case "subtracting":
                guard let a = args.first else { throw SwiftTranspileError("subtracting() requires 1 argument") }
                return try .binary(.setMinus, b, lowerExpr(a.value, env: env, stateEnv: stateEnv))
            case "isSubset":
                guard let a = args.first else { throw SwiftTranspileError("isSubset(of:) requires 1 argument") }
                return try .binary(.subseteq, b, lowerExpr(a.value, env: env, stateEnv: stateEnv))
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

/// Shape of a Swift collection, needed because TLA+ sequences, sets and functions use different operators.
enum CollectionKind: Equatable {
    case sequence
    case set
    case dictionary

    static func infer(typeName: String?, initializer: SwiftExpr?) -> Self? {
        if let typeName {
            let bare = typeName.hasSuffix("?") ? String(typeName.dropLast()) : typeName
            if bare.hasPrefix("Set<") || bare == "Set" { return .set }
            if bare.hasPrefix("["), bare.hasSuffix("]") { return bare.contains(":") ? .dictionary : .sequence }
            if bare.hasPrefix("Array<") { return .sequence }
            if bare.hasPrefix("Dictionary<") { return .dictionary }
        }
        switch initializer {
        case .array?: return .sequence
        case .dictionary?: return .dictionary
        case .call(.identifier("Set"), _, _)?: return .set
        default: return nil
        }
    }
}
