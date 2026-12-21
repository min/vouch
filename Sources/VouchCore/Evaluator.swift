import Foundation

public struct TLAEvalError: Error, CustomStringConvertible, Sendable {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }

    public var description: String {
        "TLA+ evaluation error: \(message)"
    }
}

/// Evaluation environment holding module definitions, constants, locals, and current/next state.
public struct TLAEnv: Sendable {
    struct LetBinding: Sendable {
        let def: TLADefinition
        let capturedLocals: [String: TLAValue]
    }

    public var constants: [String: TLAValue]
    public var definitions: [String: TLADefinition]
    public var locals: [String: TLAValue]
    public var state: [String: TLAValue]
    public var nextState: [String: TLAValue]
    public var atValue: TLAValue?
    var letBindings: [String: LetBinding] = [:]

    public init(
        constants: [String: TLAValue] = [:],
        definitions: [String: TLADefinition] = [:],
        locals: [String: TLAValue] = [:],
        state: [String: TLAValue] = [:],
        nextState: [String: TLAValue] = [:],
        atValue: TLAValue? = nil
    ) {
        self.constants = constants
        self.definitions = definitions
        self.locals = locals
        self.state = state
        self.nextState = nextState
        self.atValue = atValue
    }

    public func withLocal(_ name: String, _ value: TLAValue) -> Self {
        var copy = self
        copy.locals[name] = value
        return copy
    }

    public func withLocals(_ bindings: [String: TLAValue]) -> Self {
        var copy = self
        for (k, v) in bindings {
            copy.locals[k] = v
        }
        return copy
    }

    public func withDefinitions(_ defs: [TLADefinition]) -> Self {
        var copy = self
        for d in defs {
            copy.locals.removeValue(forKey: d.name)
        }
        let captured = copy.locals
        for d in defs {
            copy.letBindings[d.name] = LetBinding(def: d, capturedLocals: captured)
        }
        return copy
    }

    /// Resolves a defined operator (`LET` or module-level) along with the lexically scoped environment for its body.
    /// Module-level definitions never inherit the caller's bound quantifier variables or `LET` bindings.
    func lookupDefinition(_ name: String) -> (def: TLADefinition, bodyEnv: Self)? {
        if let binding = letBindings[name] {
            var bodyEnv = self
            bodyEnv.locals = binding.capturedLocals
            return (binding.def, bodyEnv)
        }
        if let def = definitions[name] {
            var bodyEnv = self
            bodyEnv.locals = [:]
            bodyEnv.letBindings = [:]
            return (def, bodyEnv)
        }
        return nil
    }

    public func withAt(_ val: TLAValue) -> Self {
        var copy = self
        copy.atValue = val
        return copy
    }
}

public struct TLATransition: Hashable, Sendable {
    public let action: String
    public let nextState: TLAState

    public init(action: String, nextState: TLAState) {
        self.action = action
        self.nextState = nextState
    }
}

/// Evaluates TLA+ expressions and enumerates initial/next states for model checking.
public struct TLAEvaluator: Sendable {
    public let module: TLAModule
    public let baseEnv: TLAEnv

    public init(module: TLAModule, config: TLAConfig = TLAConfig()) throws {
        self.module = module
        var defs: [String: TLADefinition] = [:]
        for def in module.definitions {
            defs[def.name] = def
        }
        var env = TLAEnv(constants: [:], definitions: defs)

        // Resolve constants from config
        for (name, constVal) in config.constants {
            switch constVal {
            case .value(let v):
                env.constants[name] = v
            case .modelValue(let m):
                env.constants[name] = .modelValue(m)
            case .modelValueSet(let items):
                env.constants[name] = .makeSet(items.map { .modelValue($0) })
            case .expr(let expr):
                let evaluator = Self(module: module, baseEnv: env)
                env.constants[name] = try evaluator.eval(expr, in: env)
            }
        }
        // Like TLC, every declared CONSTANT must be assigned in the config.
        for c in module.constants where env.constants[c] == nil {
            throw TLAEvalError("Constant '\(c)' declared in module '\(module.name)' is not assigned in the config")
        }
        // Model values introduced by the config (`Procs = {p1, p2}`, `c = m`) are globally-known identifiers, as in
        // TLC,
        // so formulas that mention them (e.g. substituted quantified fairness `WF_vars(Step(p1))`) can be evaluated.
        for constVal in config.constants.values {
            let names: [String] = switch constVal {
            case .modelValue(let m): [m]
            case .modelValueSet(let items): items
            default: []
            }
            for m in names
                where env.constants[m] == nil && defs[m] == nil && !module.variables.contains(m) {
                env.constants[m] = .modelValue(m)
            }
        }
        baseEnv = env
    }

    private init(module: TLAModule, baseEnv: TLAEnv) {
        self.module = module
        self.baseEnv = baseEnv
    }

    public func env(for state: TLAState, next: TLAState? = nil) -> TLAEnv {
        var e = baseEnv
        e.state = state.values
        if let next {
            e.nextState = next.values
        }
        return e
    }

    // MARK: - Expression Evaluation

    public func eval(_ expr: TLAExpr, in env: TLAEnv) throws -> TLAValue {
        switch expr {
        case .bool(let b): return .bool(b)

        case .int(let i): return .int(i)

        case .string(let s): return .string(s)

        case .at:
            guard let v = env.atValue else {
                throw TLAEvalError("'@' used outside EXCEPT expression")
            }
            return v

        case .identifier(let name):
            if let v = env.locals[name] { return v }
            if let v = env.state[name] { return v }
            if let v = env.constants[name] { return v }
            if name == "BOOLEAN" { return .makeSet([.bool(false), .bool(true)]) }
            if let (def, bodyEnv) = env.lookupDefinition(name), def.params.isEmpty {
                return try eval(def.body, in: bodyEnv)
            }
            throw TLAEvalError("Unbound identifier '\(name)'")

        case .primed(let name):
            if let v = env.nextState[name] { return v }
            // `Op'` for a defined operator is its body evaluated in the next state.
            if env.state[name] == nil, let (def, bodyEnv) = env.lookupDefinition(name), def.params.isEmpty {
                var next = bodyEnv
                next.state = env.nextState
                next.nextState = [:]
                return try eval(def.body, in: next)
            }
            throw TLAEvalError("Unbound primed variable '\(name)''")

        case .unary(let op, let operand):
            return try evalUnary(op, operand, in: env)

        case .binary(let op, let lhs, let rhs):
            return try evalBinary(op, lhs, rhs, in: env)

        case .conj(let items):
            for item in items {
                guard try evalBool(item, in: env) else { return .bool(false) }
            }
            return .bool(true)

        case .disj(let items):
            for item in items {
                if try evalBool(item, in: env) { return .bool(true) }
            }
            return .bool(false)

        case .apply(let callee, let argExprs):
            guard case .identifier(let name) = callee else {
                throw TLAEvalError("Only named operators can be applied")
            }
            return try evalApply(name: name, argExprs: argExprs, in: env)

        case .index(let baseExpr, let idxExprs):
            let base = try eval(baseExpr, in: env)
            let key: TLAValue = if idxExprs.count == 1 {
                try eval(idxExprs[0], in: env)
            } else {
                try .sequence(idxExprs.map { try eval($0, in: env) })
            }
            guard let result = base.apply(key) else {
                throw TLAEvalError("Index \(key) out of domain for \(base)")
            }
            return result

        case .field(let baseExpr, let fieldName):
            let base = try eval(baseExpr, in: env)
            guard let result = base.field(fieldName) else {
                throw TLAEvalError("Record \(base) has no field '\(fieldName)'")
            }
            return result

        case .setLiteral(let elems):
            let values = try elems.map { try eval($0, in: env) }
            return .makeSet(values)

        case .setFilter(let variable, let domainExpr, let pred):
            let dom = try evalSet(domainExpr, in: env)
            var out: [TLAValue] = []
            for v in dom {
                if try evalBool(pred, in: env.withLocal(variable, v)) {
                    out.append(v)
                }
            }
            return .makeSet(out)

        case .setMap(let body, let bounds):
            let assignments = try expandBounds(bounds, in: env)
            var out: [TLAValue] = []
            out.reserveCapacity(assignments.count)
            for bind in assignments {
                try out.append(eval(body, in: env.withLocals(bind)))
            }
            return .makeSet(out)

        case .tuple(let elems):
            return try .sequence(elems.map { try eval($0, in: env) })

        case .recordLiteral(let fields):
            var dict: [String: TLAValue] = [:]
            for f in fields {
                dict[f.name] = try eval(f.expr, in: env)
            }
            return .makeRecord(dict)

        case .recordSet(let fields):
            var combinations: [[String: TLAValue]] = [[:]]
            for f in fields {
                let dom = try evalSet(f.expr, in: env)
                var next: [[String: TLAValue]] = []
                for combo in combinations {
                    for v in dom {
                        var copy = combo
                        copy[f.name] = v
                        next.append(copy)
                    }
                }
                combinations = next
            }
            return .makeSet(combinations.map { .makeRecord($0) })

        case .funcLiteral(let bounds, let body):
            let orderedNames = bounds.flatMap(\.names)
            let assignments = try expandBounds(bounds, in: env)
            var mapping: [TLAValue: TLAValue] = [:]
            for bind in assignments {
                let key: TLAValue
                if orderedNames.count == 1, let single = bind[orderedNames[0]] {
                    key = single
                } else {
                    let tupleElems = try orderedNames.map { name -> TLAValue in
                        guard let val = bind[name] else {
                            throw TLAEvalError("Missing bound variable '\(name)' in function literal")
                        }
                        return val
                    }
                    key = .sequence(tupleElems)
                }
                mapping[key] = try eval(body, in: env.withLocals(bind))
            }
            return .makeFunction(mapping)

        case .funcSet(let domExpr, let codomExpr):
            let dom = try evalSet(domExpr, in: env)
            let codom = try evalSet(codomExpr, in: env)
            var maps: [[TLAValue: TLAValue]] = [[:]]
            for k in dom {
                var next: [[TLAValue: TLAValue]] = []
                for m in maps {
                    for v in codom {
                        var copy = m
                        copy[k] = v
                        next.append(copy)
                    }
                }
                maps = next
                if maps.count > 100_000 {
                    throw TLAEvalError("Function set [S -> T] exceeded 100,000 elements")
                }
            }
            return .makeSet(maps.map { .makeFunction($0) })

        case .except(let baseExpr, let updates):
            var current = try eval(baseExpr, in: env)
            for update in updates {
                current = try applyExceptUpdate(base: current, path: update.path, valueExpr: update.value, in: env)
            }
            return current

        case .ifThenElse(let cond, let thenB, let elseB):
            return try evalBool(cond, in: env) ? eval(thenB, in: env) : eval(elseB, in: env)

        case .case(let arms, let other):
            for arm in arms {
                if try evalBool(arm.condition, in: env) {
                    return try eval(arm.body, in: env)
                }
            }
            if let other {
                return try eval(other, in: env)
            }
            throw TLAEvalError("No CASE arm matched and no OTHER clause provided")

        case .letIn(let defs, let body):
            return try eval(body, in: env.withDefinitions(defs))

        case .forall(let bounds, let body):
            let assignments = try expandBounds(bounds, in: env)
            for bind in assignments {
                if try !evalBool(body, in: env.withLocals(bind)) {
                    return .bool(false)
                }
            }
            return .bool(true)

        case .exists(let bounds, let body):
            let assignments = try expandBounds(bounds, in: env)
            for bind in assignments {
                if try evalBool(body, in: env.withLocals(bind)) {
                    return .bool(true)
                }
            }
            return .bool(false)

        case .choose(let variable, let domainExpr, let pred):
            guard let domainExpr else {
                throw TLAEvalError("Unbounded CHOOSE is not supported by finite-state model checker")
            }
            let dom = try evalSet(domainExpr, in: env)
            for v in dom {
                if try evalBool(pred, in: env.withLocal(variable, v)) {
                    return v
                }
            }
            throw TLAEvalError("CHOOSE found no element in domain satisfying predicate")

        case .unchanged(let rawVars):
            for name in resolveUnchangedVars(rawVars) {
                guard let cur = env.state[name], let nxt = env.nextState[name] else {
                    throw TLAEvalError("UNCHANGED '\(name)' requires both current and next state")
                }
                if cur != nxt { return .bool(false) }
            }
            return .bool(true)

        case .stutterAction(let action, let vars):
            if try evalBool(action, in: env) { return .bool(true) }
            let varNames = extractVarNames(from: vars)
            return try eval(.unchanged(varNames), in: env)

        case .angleAction(let action, let vars):
            guard try evalBool(action, in: env) else { return .bool(false) }
            let varNames = extractVarNames(from: vars)
            let isUnchanged = try evalBool(.unchanged(varNames), in: env)
            return .bool(!isUnchanged)

        case .weakFairness, .strongFairness:
            throw TLAEvalError("Fairness formula cannot be evaluated on a single state; use liveness checker")
        }
    }

    public func evalBool(_ expr: TLAExpr, in env: TLAEnv) throws -> Bool {
        let val = try eval(expr, in: env)
        guard case .bool(let b) = val else {
            throw TLAEvalError("Expected boolean value, got \(val)")
        }
        return b
    }

    public func evalInt(_ expr: TLAExpr, in env: TLAEnv) throws -> Int {
        let val = try eval(expr, in: env)
        guard case .int(let i) = val else {
            throw TLAEvalError("Expected integer value, got \(val)")
        }
        return i
    }

    public func evalSet(_ expr: TLAExpr, in env: TLAEnv) throws -> [TLAValue] {
        let val = try eval(expr, in: env)
        guard case .set(let elems) = val else {
            throw TLAEvalError("Expected set value, got \(val)")
        }
        return elems
    }

    private func evalUnary(_ op: TLAUnaryOp, _ operand: TLAExpr, in env: TLAEnv) throws -> TLAValue {
        switch op {
        case .not:
            return try .bool(!evalBool(operand, in: env))
        case .negate:
            let n = try evalInt(operand, in: env)
            guard n != Int.min else {
                throw TLAEvalError("Integer overflow negating \(n)")
            }
            return .int(-n)
        case .domain:
            let val = try eval(operand, in: env)
            guard let dom = val.domain else {
                throw TLAEvalError("DOMAIN applied to non-function/non-sequence value \(val)")
            }
            return .makeSet(dom)
        case .subset:
            let elems = try evalSet(operand, in: env)
            guard elems.count <= 20 else {
                throw TLAEvalError("SUBSET of set with \(elems.count) elements exceeds safe limit (20)")
            }
            var powerset: [TLAValue] = [.set([])]
            for elem in elems {
                let additions = powerset.map { existing -> TLAValue in
                    if case .set(let arr) = existing {
                        return .makeSet(arr + [elem])
                    }
                    return .set([elem])
                }
                powerset.append(contentsOf: additions)
            }
            return .makeSet(powerset)
        case .union:
            let sets = try evalSet(operand, in: env)
            var result: [TLAValue] = []
            for s in sets {
                guard case .set(let inner) = s else {
                    throw TLAEvalError("UNION expects a set of sets, got element \(s)")
                }
                result.append(contentsOf: inner)
            }
            return .makeSet(result)
        case .enabled:
            let curState = TLAState(env.state)
            let transitions = try enumerateTransitions(actionExpr: operand, from: curState, env: env)
            return .bool(!transitions.isEmpty)
        case .always, .eventually:
            throw TLAEvalError("Temporal operator '\(op.rawValue)' cannot be evaluated on a single state")
        }
    }

    /// TLC refuses to compare values of different basic kinds (`7 = "a"`, `TRUE = 1`, `{1} = <<1>>`) and reports an
    /// error; answering FALSE would hide a type mistake in the spec. Sequences and functions are the same kind in TLA+,
    /// and model values are exempt (a model value is unequal to every other value).
    private func requireComparable(_ lhs: TLAValue, _ rhs: TLAValue) throws {
        func kind(_ value: TLAValue) -> String? {
            switch value {
            case .bool: "boolean"
            case .int: "integer"
            case .string: "string"
            case .set: "set"
            case .sequence, .function: "function"
            case .modelValue: nil
            }
        }
        guard let left = kind(lhs), let right = kind(rhs), left != right else { return }
        throw TLAEvalError("Attempted to check equality of \(left) \(lhs) with \(right) \(rhs)")
    }

    private func evalBinary(_ op: TLABinaryOp, _ lhs: TLAExpr, _ rhs: TLAExpr, in env: TLAEnv) throws -> TLAValue {
        // Short-circuiting logic ops
        switch op {
        case .and:
            guard try evalBool(lhs, in: env) else { return .bool(false) }
            return try .bool(evalBool(rhs, in: env))
        case .or:
            if try evalBool(lhs, in: env) { return .bool(true) }
            return try .bool(evalBool(rhs, in: env))
        case .implies:
            if try !evalBool(lhs, in: env) { return .bool(true) }
            return try .bool(evalBool(rhs, in: env))
        case .iff:
            return try .bool(evalBool(lhs, in: env) == evalBool(rhs, in: env))
        case .leadsTo:
            throw TLAEvalError("Temporal operator '~>' cannot be evaluated on a single state")
        case .cartesian:
            return try evalCartesian(lhs, rhs, in: env)
        default:
            break
        }

        let lv = try eval(lhs, in: env)
        let rv = try eval(rhs, in: env)

        switch op {
        case .eq:
            try requireComparable(lv, rv)
            return .bool(lv == rv)
        case .neq:
            try requireComparable(lv, rv)
            return .bool(lv != rv)
        case .lt:
            guard let a = lv.intValue, let b = rv.intValue else { throw TLAEvalError("'<' requires integers") }
            return .bool(a < b)
        case .lte:
            guard let a = lv.intValue, let b = rv.intValue else { throw TLAEvalError("'<=' requires integers") }
            return .bool(a <= b)
        case .gt:
            guard let a = lv.intValue, let b = rv.intValue else { throw TLAEvalError("'>' requires integers") }
            return .bool(a > b)
        case .gte:
            guard let a = lv.intValue, let b = rv.intValue else { throw TLAEvalError("'>=' requires integers") }
            return .bool(a >= b)
        case .in:
            guard let s = rv.setElements else { throw TLAEvalError("'\\in' requires a set on the right-hand side") }
            return .bool(s.contains(lv))
        case .notIn:
            guard let s = rv.setElements else { throw TLAEvalError("'\\notin' requires a set on the right-hand side") }
            return .bool(!s.contains(lv))
        case .subseteq:
            guard let a = lv.setElements, let b = rv.setElements else {
                throw TLAEvalError("'\\subseteq' requires sets")
            }
            let bSet = Set(b)
            return .bool(a.allSatisfy { bSet.contains($0) })
        case .cup:
            guard let a = lv.setElements, let b = rv.setElements else { throw TLAEvalError("'\\cup' requires sets") }
            return .makeSet(a + b)
        case .cap:
            guard let a = lv.setElements, let b = rv.setElements else { throw TLAEvalError("'\\cap' requires sets") }
            let bSet = Set(b)
            return .makeSet(a.filter { bSet.contains($0) })
        case .setMinus:
            guard let a = lv.setElements, let b = rv.setElements else { throw TLAEvalError("'\\' requires sets") }
            let bSet = Set(b)
            return .makeSet(a.filter { !bSet.contains($0) })
        case .dotDot:
            guard let a = lv.intValue, let b = rv.intValue else { throw TLAEvalError("'..' requires integers") }
            if a > b { return .set([]) }
            return .set((a...b).map { .int($0) })
        case .add:
            guard let a = lv.intValue, let b = rv.intValue else { throw TLAEvalError("'+' requires integers") }
            let (res, overflow) = a.addingReportingOverflow(b)
            guard !overflow else { throw TLAEvalError("Integer overflow in \(a) + \(b)") }
            return .int(res)
        case .sub:
            guard let a = lv.intValue, let b = rv.intValue else { throw TLAEvalError("'-' requires integers") }
            let (res, overflow) = a.subtractingReportingOverflow(b)
            guard !overflow else { throw TLAEvalError("Integer overflow in \(a) - \(b)") }
            return .int(res)
        case .mul:
            guard let a = lv.intValue, let b = rv.intValue else { throw TLAEvalError("'*' requires integers") }
            let (res, overflow) = a.multipliedReportingOverflow(by: b)
            guard !overflow else { throw TLAEvalError("Integer overflow in \(a) * \(b)") }
            return .int(res)
        case .div:
            guard let a = lv.intValue, let b = rv.intValue, b != 0 else {
                throw TLAEvalError("'\\div' requires non-zero integer divisor")
            }
            guard !(a == Int.min && b == -1) else {
                throw TLAEvalError("Integer overflow in \(a) \\div \(b)")
            }
            // TLA+ integer division is floor division
            let q = a / b
            let r = a % b
            return .int((r != 0 && ((a < 0) != (b < 0))) ? q - 1 : q)
        case .mod:
            guard let a = lv.intValue, let b = rv.intValue, b > 0 else {
                throw TLAEvalError("'%' requires positive integer modulus")
            }
            let r = a % b
            return .int(r < 0 ? r + b : r)
        case .pow:
            guard let a = lv.intValue, let b = rv.intValue, b >= 0 else {
                throw TLAEvalError("'^' requires non-negative integer exponent")
            }
            var res = 1
            for _ in 0..<b {
                let (next, overflow) = res.multipliedReportingOverflow(by: a)
                guard !overflow else { throw TLAEvalError("Integer overflow in \(a) ^ \(b)") }
                res = next
            }
            return .int(res)
        case .concat:
            guard let a = lv.sequenceElements, let b = rv.sequenceElements else {
                throw TLAEvalError("'\\o' requires sequences")
            }
            return .sequence(a + b)
        case .mapTo:
            return .function([(lv, rv)])
        case .mergeFunc:
            guard let lp = asPairs(lv), let rp = asPairs(rv) else {
                throw TLAEvalError("'@@' requires functions or sequences")
            }
            var dict: [TLAValue: TLAValue] = [:]
            for (k, v) in rp {
                dict[k] = v
            }
            for (k, v) in lp {
                dict[k] = v
            } // LHS takes precedence in TLA+ @@
            return .makeFunction(dict)
        default:
            throw TLAEvalError("Unhandled binary operator \(op.rawValue)")
        }
    }

    private func asPairs(_ v: TLAValue) -> [(TLAValue, TLAValue)]? {
        switch v {
        case .function(let p): p
        case .sequence(let elems): elems.enumerated().map { (.int($0.offset + 1), $0.element) }
        default: nil
        }
    }

    private func evalApply(name: String, argExprs: [TLAExpr], in env: TLAEnv) throws -> TLAValue {
        // User-defined operator takes precedence if present
        if let (def, bodyEnv) = env.lookupDefinition(name) {
            guard def.params.count == argExprs.count else {
                throw TLAEvalError("Operator '\(name)' expects \(def.params.count) args, got \(argExprs.count)")
            }
            var bindings: [String: TLAValue] = [:]
            for (param, argExpr) in zip(def.params, argExprs) {
                bindings[param] = try eval(argExpr, in: env)
            }
            return try eval(def.body, in: bodyEnv.withLocals(bindings))
        }

        // Standard library built-ins (Sequences, FiniteSets, TLC, Naturals/Integers helpers)
        let args = try argExprs.map { try eval($0, in: env) }
        switch name {
        case "Cardinality":
            guard args.count == 1 else {
                throw TLAEvalError("Cardinality expects 1 argument")
            }
            if let elems = args[0].setElements {
                return .int(elems.count)
            }
            if let elems = args[0].sequenceElements {
                return .int(elems.count)
            }
            throw TLAEvalError("Cardinality expects a set or sequence argument")
        case "IsFiniteSet":
            guard args.count == 1, args[0].setElements != nil else {
                throw TLAEvalError("IsFiniteSet expects 1 set argument")
            }
            return .bool(true)
        case "Len":
            guard args.count == 1, let elems = args[0].sequenceElements else {
                throw TLAEvalError("Len expects 1 sequence argument")
            }
            return .int(elems.count)
        case "Head":
            guard args.count == 1, let elems = args[0].sequenceElements, let first = elems.first else {
                throw TLAEvalError("Head expects a non-empty sequence")
            }
            return first
        case "Tail":
            guard args.count == 1, let elems = args[0].sequenceElements, !elems.isEmpty else {
                throw TLAEvalError("Tail expects a non-empty sequence")
            }
            return .sequence(Array(elems.dropFirst()))
        case "Append":
            guard args.count == 2, let elems = args[0].sequenceElements else {
                throw TLAEvalError("Append expects (sequence, element)")
            }
            return .sequence(elems + [args[1]])
        case "SubSeq":
            guard args.count == 3,
                  let elems = args[0].sequenceElements,
                  let m = args[1].intValue,
                  let n = args[2].intValue else {
                throw TLAEvalError("SubSeq expects (sequence, int, int)")
            }
            if m > n { return .sequence([]) }
            guard m >= 1, n <= elems.count else {
                throw TLAEvalError("SubSeq bounds \(m)..\(n) out of range 1..\(elems.count)")
            }
            return .sequence(Array(elems[(m - 1)..<n]))
        case "Min":
            guard args.count == 2, let a = args[0].intValue, let b = args[1].intValue else {
                throw TLAEvalError("Min expects 2 integers")
            }
            return .int(min(a, b))
        case "Max":
            guard args.count == 2, let a = args[0].intValue, let b = args[1].intValue else {
                throw TLAEvalError("Max expects 2 integers")
            }
            return .int(max(a, b))
        case "ToString":
            guard args.count == 1 else { throw TLAEvalError("ToString expects 1 argument") }
            return .string(args[0].description)
        case "PrintT":
            return .bool(true)
        default:
            throw TLAEvalError("Unknown operator '\(name)'")
        }
    }

    private func applyExceptUpdate(
        base: TLAValue,
        path: [TLAExceptPathElement],
        valueExpr: TLAExpr,
        in env: TLAEnv
    ) throws -> TLAValue {
        guard let first = path.first else {
            return try eval(valueExpr, in: env.withAt(base))
        }
        let key: TLAValue = switch first {
        case .field(let f):
            .string(f)
        case .index(let exprs):
            if exprs.count == 1 {
                try eval(exprs[0], in: env)
            } else {
                try .sequence(exprs.map { try eval($0, in: env) })
            }
        }
        guard let existing = base.apply(key) else {
            throw TLAEvalError("EXCEPT key \(key) not in domain of \(base)")
        }
        let updatedChild = try applyExceptUpdate(
            base: existing,
            path: Array(path.dropFirst()),
            valueExpr: valueExpr,
            in: env
        )
        guard let result = base.updated(at: key, to: updatedChild) else {
            throw TLAEvalError("Failed to update \(base) at \(key)")
        }
        return result
    }

    private func expandBounds(_ bounds: [TLAQuantifierBound], in env: TLAEnv) throws -> [[String: TLAValue]] {
        var results: [[String: TLAValue]] = [[:]]
        for bound in bounds {
            for name in bound.names {
                var next: [[String: TLAValue]] = []
                for partial in results {
                    let dom = try evalSet(bound.domain, in: env.withLocals(partial))
                    for v in dom {
                        var copy = partial
                        copy[name] = v
                        next.append(copy)
                    }
                }
                results = next
            }
        }
        return results
    }

    // MARK: - Initial & Next-State Enumeration

    /// Enumerates all concrete initial states satisfying the Init predicate.
    public func enumerateInitialStates(initExpr: TLAExpr) throws -> [TLAState] {
        let partials = try solveInit(initExpr, partials: [[:]], env: baseEnv)
        var states: [TLAState] = []
        var seen: Set<TLAState> = []
        for p in partials {
            for v in module.variables where p[v] == nil {
                throw TLAEvalError("Init did not assign variable '\(v)'")
            }
            let st = TLAState(p)
            if seen.insert(st).inserted {
                states.append(st)
            }
        }
        return states
    }

    private func solveInit(
        _ expr: TLAExpr,
        partials: [[String: TLAValue]],
        env: TLAEnv
    ) throws -> [[String: TLAValue]] {
        guard !partials.isEmpty else { return [] }

        switch expr {
        case .conj(let items):
            var cur = partials
            for item in items {
                cur = try solveInit(item, partials: cur, env: env)
                if cur.isEmpty { break }
            }
            return cur

        case .binary(.and, let l, let r):
            let mid = try solveInit(l, partials: partials, env: env)
            return try solveInit(r, partials: mid, env: env)

        case .disj(let items):
            var out: [[String: TLAValue]] = []
            for item in items {
                try out.append(contentsOf: solveInit(item, partials: partials, env: env))
            }
            return out

        case .binary(.or, let l, let r):
            let left = try solveInit(l, partials: partials, env: env)
            let right = try solveInit(r, partials: partials, env: env)
            return left + right

        case .binary(.eq, .identifier(let v), let rhs) where module.variables.contains(v):
            var out: [[String: TLAValue]] = []
            for p in partials {
                var e = env; e.state = p
                let val = try eval(rhs, in: e)
                if let existing = p[v] {
                    if existing == val { out.append(p) }
                } else {
                    var copy = p; copy[v] = val; out.append(copy)
                }
            }
            return out

        case .binary(.in, .identifier(let v), let setExpr) where module.variables.contains(v):
            var out: [[String: TLAValue]] = []
            for p in partials {
                var e = env; e.state = p
                let dom = try evalSet(setExpr, in: e)
                if let existing = p[v] {
                    if dom.contains(existing) { out.append(p) }
                } else {
                    for val in dom {
                        var copy = p; copy[v] = val; out.append(copy)
                    }
                }
            }
            return out

        case .exists(let bounds, let body):
            var out: [[String: TLAValue]] = []
            for p in partials {
                var e = env; e.state = p
                let binds = try expandBounds(bounds, in: e)
                for b in binds {
                    try out.append(contentsOf: solveInit(body, partials: [p], env: e.withLocals(b)))
                }
            }
            return out

        case .ifThenElse(let cond, let thenB, let elseB):
            var out: [[String: TLAValue]] = []
            for p in partials {
                var e = env; e.state = p
                if try evalBool(cond, in: e) {
                    try out.append(contentsOf: solveInit(thenB, partials: [p], env: e))
                } else {
                    try out.append(contentsOf: solveInit(elseB, partials: [p], env: e))
                }
            }
            return out

        case .letIn(let defs, let body):
            return try solveInit(body, partials: partials, env: env.withDefinitions(defs))

        case .identifier(let name):
            if env.locals[name] == nil, let (def, bodyEnv) = env.lookupDefinition(name), def.params.isEmpty {
                return try solveInit(def.body, partials: partials, env: bodyEnv)
            }
            return try filterInitPredicate(expr, partials: partials, env: env)

        case .apply(.identifier(let name), let argExprs):
            if let (def, bodyEnv) = env.lookupDefinition(name) {
                var out: [[String: TLAValue]] = []
                for p in partials {
                    var e = env; e.state = p
                    var binds: [String: TLAValue] = [:]
                    for (param, argE) in zip(def.params, argExprs) {
                        binds[param] = try eval(argE, in: e)
                    }
                    var nextEnv = bodyEnv
                    nextEnv.state = p
                    try out.append(contentsOf: solveInit(def.body, partials: [p], env: nextEnv.withLocals(binds)))
                }
                return out
            }
            return try filterInitPredicate(expr, partials: partials, env: env)

        default:
            return try filterInitPredicate(expr, partials: partials, env: env)
        }
    }

    private func filterInitPredicate(
        _ expr: TLAExpr,
        partials: [[String: TLAValue]],
        env: TLAEnv
    ) throws -> [[String: TLAValue]] {
        var out: [[String: TLAValue]] = []
        for p in partials {
            var e = env; e.state = p
            if try evalBool(expr, in: e) {
                out.append(p)
            }
        }
        return out
    }

    /// Enumerates all concrete next-state transitions from `state` satisfying `actionExpr`.
    public func enumerateTransitions(
        actionExpr: TLAExpr,
        from state: TLAState,
        defaultActionName: String = "Next"
    ) throws -> [TLATransition] {
        try enumerateTransitions(
            actionExpr: actionExpr, from: state, env: env(for: state), defaultActionName: defaultActionName
        )
    }

    private struct PartialTransition {
        var nextVars: [String: TLAValue]
        var label: String?
    }

    private func enumerateTransitions(
        actionExpr: TLAExpr,
        from state: TLAState,
        env: TLAEnv,
        defaultActionName: String = "Next"
    ) throws -> [TLATransition] {
        var curEnv = env
        curEnv.state = state.values
        let seed = [PartialTransition(nextVars: [:], label: nil)]
        let solved = try solveAction(actionExpr, partials: seed, env: curEnv)

        var results: [TLATransition] = []
        var seen: Set<TLATransition> = []
        for pt in solved {
            let complete = pt.nextVars
            for v in module.variables where complete[v] == nil {
                throw TLAEvalError(
                    "Action '\(pt.label ?? defaultActionName)' did not specify next value for variable '\(v)''"
                )
            }
            let transition = TLATransition(
                action: pt.label ?? defaultActionName,
                nextState: TLAState(complete)
            )
            if seen.insert(transition).inserted {
                results.append(transition)
            }
        }
        return results
    }

    private func solveAction(
        _ expr: TLAExpr,
        partials: [PartialTransition],
        env: TLAEnv
    ) throws -> [PartialTransition] {
        guard !partials.isEmpty else { return [] }

        switch expr {
        case .conj(let items):
            var cur = partials
            for item in items {
                cur = try solveAction(item, partials: cur, env: env)
                if cur.isEmpty { break }
            }
            return cur

        case .binary(.and, let l, let r):
            let mid = try solveAction(l, partials: partials, env: env)
            return try solveAction(r, partials: mid, env: env)

        case .disj(let items):
            var out: [PartialTransition] = []
            for item in items {
                try out.append(contentsOf: solveAction(item, partials: partials, env: env))
            }
            return out

        case .binary(.or, let l, let r):
            let left = try solveAction(l, partials: partials, env: env)
            let right = try solveAction(r, partials: partials, env: env)
            return left + right

        case .binary(.eq, .primed(let v), let rhs):
            var out: [PartialTransition] = []
            for pt in partials {
                var e = env; e.nextState = pt.nextVars
                let val = try eval(rhs, in: e)
                if let existing = pt.nextVars[v] {
                    if existing == val { out.append(pt) }
                } else {
                    var copy = pt; copy.nextVars[v] = val; out.append(copy)
                }
            }
            return out

        case .binary(.in, .primed(let v), let setExpr):
            var out: [PartialTransition] = []
            for pt in partials {
                var e = env; e.nextState = pt.nextVars
                let dom = try evalSet(setExpr, in: e)
                if let existing = pt.nextVars[v] {
                    if dom.contains(existing) { out.append(pt) }
                } else {
                    for val in dom {
                        var copy = pt; copy.nextVars[v] = val; out.append(copy)
                    }
                }
            }
            return out

        case .unchanged(let rawVars):
            let vars = resolveUnchangedVars(rawVars)
            var out: [PartialTransition] = []
            for pt in partials {
                var copy = pt
                var ok = true
                for v in vars {
                    guard let curVal = env.state[v] else {
                        throw TLAEvalError("Unknown variable '\(v)' in UNCHANGED")
                    }
                    if let existing = copy.nextVars[v] {
                        if existing != curVal { ok = false; break }
                    } else {
                        copy.nextVars[v] = curVal
                    }
                }
                if ok { out.append(copy) }
            }
            return out

        case .exists(let bounds, let body):
            var out: [PartialTransition] = []
            for pt in partials {
                var e = env; e.nextState = pt.nextVars
                let binds = try expandBounds(bounds, in: e)
                for b in binds {
                    let solved = try solveAction(body, partials: [pt], env: e.withLocals(b))
                    out.append(contentsOf: solved)
                }
            }
            return out

        case .ifThenElse(let cond, let thenB, let elseB):
            var out: [PartialTransition] = []
            for pt in partials {
                var e = env; e.nextState = pt.nextVars
                if try evalBool(cond, in: e) {
                    try out.append(contentsOf: solveAction(thenB, partials: [pt], env: e))
                } else {
                    try out.append(contentsOf: solveAction(elseB, partials: [pt], env: e))
                }
            }
            return out

        case .letIn(let defs, let body):
            return try solveAction(body, partials: partials, env: env.withDefinitions(defs))

        case .stutterAction(let action, let vars):
            let active = try solveAction(action, partials: partials, env: env)
            let varNames = extractVarNames(from: vars)
            let stutter = try solveAction(.unchanged(varNames), partials: partials, env: env)
            return active + stutter

        case .angleAction(let action, let vars):
            let active = try solveAction(action, partials: partials, env: env)
            let varNames = extractVarNames(from: vars)
            return active.filter { pt in
                varNames.contains { v in
                    guard let cur = env.state[v], let nxt = pt.nextVars[v] else { return false }
                    return cur != nxt
                }
            }

        case .identifier(let name):
            if env.locals[name] == nil, let (def, bodyEnv) = env.lookupDefinition(name), def.params.isEmpty {
                let labeled = partials.map { pt -> PartialTransition in
                    var copy = pt
                    if copy.label == nil, name != "Next" {
                        copy.label = name
                    }
                    return copy
                }
                return try solveAction(def.body, partials: labeled, env: bodyEnv)
            }
            return try filterActionPredicate(expr, partials: partials, env: env)

        case .apply(.identifier(let name), let argExprs):
            if let (def, bodyEnv) = env.lookupDefinition(name) {
                guard def.params.count == argExprs.count else {
                    throw TLAEvalError("Operator '\(name)' expects \(def.params.count) args, got \(argExprs.count)")
                }
                var out: [PartialTransition] = []
                for pt in partials {
                    var e = env; e.nextState = pt.nextVars
                    var binds: [String: TLAValue] = [:]
                    var argDescs: [String] = []
                    for (param, argE) in zip(def.params, argExprs) {
                        let v = try eval(argE, in: e)
                        binds[param] = v
                        argDescs.append(v.description)
                    }
                    var copy = pt
                    if copy.label == nil {
                        copy.label = "\(name)(\(argDescs.joined(separator: ", ")))"
                    }
                    var nextEnv = bodyEnv
                    nextEnv.nextState = pt.nextVars
                    try out.append(contentsOf: solveAction(def.body, partials: [copy], env: nextEnv.withLocals(binds)))
                }
                return out
            }
            return try filterActionPredicate(expr, partials: partials, env: env)

        default:
            return try filterActionPredicate(expr, partials: partials, env: env)
        }
    }

    private func filterActionPredicate(
        _ expr: TLAExpr,
        partials: [PartialTransition],
        env: TLAEnv
    ) throws -> [PartialTransition] {
        var out: [PartialTransition] = []
        for pt in partials {
            var e = env; e.nextState = pt.nextVars
            if try evalBool(expr, in: e) {
                out.append(pt)
            }
        }
        return out
    }

    /// Expands `UNCHANGED vars` where `vars == <<x, y>>` is a defined tuple operator into the underlying variables.
    private func resolveUnchangedVars(_ names: [String]) -> [String] {
        names.flatMap { name -> [String] in
            module.variables.contains(name) ? [name] : extractVarNames(from: .identifier(name))
        }
    }

    /// Flattens a syntactic chain `A \X B \X C` into its operands (TLA+ `\X` is n-ary: it yields flat n-tuples).
    /// An explicitly parenthesised sub-product is wrapped by the parser and therefore stays a nested tuple.
    private func flattenCartesian(_ expr: TLAExpr, into out: inout [TLAExpr]) {
        if case .binary(.cartesian, let l, let r) = expr {
            flattenCartesian(l, into: &out)
            out.append(r)
        } else {
            out.append(expr)
        }
    }

    private func evalCartesian(_ lhs: TLAExpr, _ rhs: TLAExpr, in env: TLAEnv) throws -> TLAValue {
        var operands: [TLAExpr] = []
        flattenCartesian(lhs, into: &operands)
        operands.append(rhs)
        var tuples: [[TLAValue]] = [[]]
        for operand in operands {
            guard let elems = try eval(operand, in: env).setElements else {
                throw TLAEvalError("'\\X' requires sets")
            }
            var next: [[TLAValue]] = []
            next.reserveCapacity(tuples.count * elems.count)
            for prefix in tuples {
                for e in elems {
                    next.append(prefix + [e])
                }
            }
            tuples = next
        }
        return .makeSet(tuples.map { .sequence($0) })
    }

    /// Extracts variable names from a tuple `<<x, y>>`, single identifier `x`, or definition `vars == <<x, y>>`.
    public func extractVarNames(from expr: TLAExpr) -> [String] {
        switch expr {
        case .identifier(let name):
            if module.variables.contains(name) {
                return [name]
            }
            if let def = baseEnv.definitions[name], def.params.isEmpty {
                return extractVarNames(from: def.body)
            }
            return [name]
        case .tuple(let elems):
            return elems.flatMap { extractVarNames(from: $0) }
        default:
            return module.variables
        }
    }
}
