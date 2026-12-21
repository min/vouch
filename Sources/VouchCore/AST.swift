import Foundation

public struct SourceLocation: Hashable, Sendable, CustomStringConvertible {
    public let line: Int
    public let column: Int

    public init(line: Int, column: Int) {
        self.line = line
        self.column = column
    }

    public var description: String {
        "\(line):\(column)"
    }
}

/// A complete parsed TLA+ module.
public struct TLAModule: Sendable, Equatable {
    public let name: String
    public let extends: [String]
    public let constants: [String]
    public let variables: [String]
    public let definitions: [TLADefinition]
    public let assumptions: [TLAExpr]

    public init(
        name: String,
        extends: [String] = [],
        constants: [String] = [],
        variables: [String] = [],
        definitions: [TLADefinition] = [],
        assumptions: [TLAExpr] = []
    ) {
        self.name = name
        self.extends = extends
        self.constants = constants
        self.variables = variables
        self.definitions = definitions
        self.assumptions = assumptions
    }

    public func definition(named name: String) -> TLADefinition? {
        definitions.first { $0.name == name }
    }
}

public struct TLADefinition: Sendable, Equatable {
    public let name: String
    public let params: [String]
    public let body: TLAExpr
    public let isLocal: Bool
    public let location: SourceLocation?

    public init(
        name: String,
        params: [String] = [],
        body: TLAExpr,
        isLocal: Bool = false,
        location: SourceLocation? = nil
    ) {
        self.name = name
        self.params = params
        self.body = body
        self.isLocal = isLocal
        self.location = location
    }
}

public enum TLAUnaryOp: String, Sendable, Equatable {
    case not = "~"
    case negate = "-"
    case domain = "DOMAIN"
    case subset = "SUBSET"
    case union = "UNION"
    case enabled = "ENABLED"
    case always = "[]"
    case eventually = "<>"
}

public enum TLABinaryOp: String, Sendable, Equatable {
    // Logic
    case and = "/\\"
    case or = "\\/"
    case implies = "=>"
    case iff = "<=>"
    case leadsTo = "~>"

    // Equality / Comparison
    case eq = "="
    case neq = "#"
    case lt = "<"
    case lte = "<="
    case gt = ">"
    case gte = ">="

    // Sets
    case `in` = "\\in"
    case notIn = "\\notin"
    case subseteq = "\\subseteq"
    case cup = "\\cup"
    case cap = "\\cap"
    case setMinus = "\\"
    case dotDot = ".."
    case cartesian = "\\X"

    // Arithmetic
    case add = "+"
    case sub = "-"
    case mul = "*"
    case div = "\\div"
    case mod = "%"
    case pow = "^"

    // Sequences / Functions (TLC module)
    case concat = "\\o"
    case mapTo = ":>"
    case mergeFunc = "@@"
}

public struct TLAQuantifierBound: Sendable, Equatable {
    public let names: [String]
    public let domain: TLAExpr

    public init(names: [String], domain: TLAExpr) {
        self.names = names
        self.domain = domain
    }
}

public enum TLAExceptPathElement: Sendable, Equatable {
    case index([TLAExpr])
    case field(String)
}

public struct TLAExceptUpdate: Sendable, Equatable {
    public let path: [TLAExceptPathElement]
    public let value: TLAExpr

    public init(path: [TLAExceptPathElement], value: TLAExpr) {
        self.path = path
        self.value = value
    }
}

public struct TLACaseArm: Sendable, Equatable {
    public let condition: TLAExpr
    public let body: TLAExpr

    public init(condition: TLAExpr, body: TLAExpr) {
        self.condition = condition
        self.body = body
    }
}

public struct TLARecordField: Sendable, Equatable {
    public let name: String
    public let expr: TLAExpr

    public init(_ name: String, _ expr: TLAExpr) {
        self.name = name
        self.expr = expr
    }
}

public indirect enum TLAExpr: Sendable, Equatable {
    case bool(Bool)
    case int(Int)
    case string(String)
    case identifier(String)
    case primed(String)
    /// The `@` reference inside an `EXCEPT` value expression.
    case at

    case unary(TLAUnaryOp, Self)
    case binary(TLABinaryOp, Self, Self)
    /// Variadic conjunction `/\` (used for bulleted lists and generated actions).
    case conj([Self])
    /// Variadic disjunction `\/` (used for bulleted lists and Next definitions).
    case disj([Self])

    case apply(Self, [Self])
    /// Function/sequence indexing `f[x]` or `f[x, y]`.
    case index(Self, [Self])
    /// Record field access `r.field`.
    case field(Self, String)

    /// Sets
    case setLiteral([Self])
    /// `{x \in S : P(x)}`
    case setFilter(variable: String, domain: Self, predicate: Self)
    /// `{e(x) : x \in S}`
    case setMap(expr: Self, bounds: [TLAQuantifierBound])

    /// Sequences / Tuples
    case tuple([Self])

    /// Records & Functions
    /// `[a |-> 1, b |-> 2]`
    case recordLiteral([TLARecordField])
    /// `[a : S, b : T]`
    case recordSet([TLARecordField])
    /// `[x \in S |-> e]`
    case funcLiteral(bounds: [TLAQuantifierBound], body: Self)
    /// `[S -> T]`
    case funcSet(domain: Self, codomain: Self)
    /// `[f EXCEPT ![k] = v, !.a = w]`
    case except(base: Self, updates: [TLAExceptUpdate])

    // Control flow & bindings
    case ifThenElse(condition: Self, thenBranch: Self, elseBranch: Self)
    case `case`(arms: [TLACaseArm], other: Self?)
    case letIn(definitions: [TLADefinition], body: Self)

    // Quantifiers & Choice
    case forall(bounds: [TLAQuantifierBound], body: Self)
    case exists(bounds: [TLAQuantifierBound], body: Self)
    case choose(variable: String, domain: Self?, predicate: Self)

    /// Actions & Temporal
    case unchanged([String])
    /// `[A]_v` (stuttering allowed: `A \/ UNCHANGED v`)
    case stutterAction(action: Self, vars: Self)
    /// `<<A>>_v` (non-stuttering step: `A /\ (v' # v)`)
    case angleAction(action: Self, vars: Self)
    /// `WF_v(A)`
    case weakFairness(vars: Self, action: Self)
    /// `SF_v(A)`
    case strongFairness(vars: Self, action: Self)
}

/// Parsed `.cfg` model-checking configuration.
public struct TLAConfig: Sendable, Equatable {
    public var specification: String?
    public var initName: String?
    public var nextName: String?
    public var invariants: [String]
    public var properties: [String]
    public var constants: [String: TLAConstantValue]
    public var constraints: [String]
    public var checkDeadlock: Bool

    public init(
        specification: String? = nil,
        initName: String? = nil,
        nextName: String? = nil,
        invariants: [String] = [],
        properties: [String] = [],
        constants: [String: TLAConstantValue] = [:],
        constraints: [String] = [],
        checkDeadlock: Bool = true
    ) {
        self.specification = specification
        self.initName = initName
        self.nextName = nextName
        self.invariants = invariants
        self.properties = properties
        self.constants = constants
        self.constraints = constraints
        self.checkDeadlock = checkDeadlock
    }
}

public enum TLAConstantValue: Sendable, Equatable {
    case value(TLAValue)
    case expr(TLAExpr)
    case modelValue(String)
    case modelValueSet([String])
}
