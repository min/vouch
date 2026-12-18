import Foundation
import VerityCore

/// Parsed Swift source file targeting state machines, top-level specs, and actors.
public struct SwiftSpecFile: Sendable, Equatable {
    public var moduleName: String
    public var enums: [SwiftEnumDecl]
    public var types: [SwiftTypeDecl]
    public var topLevelVars: [SwiftVarDecl]
    public var topLevelFuncs: [SwiftFuncDecl]

    public init(
        moduleName: String,
        enums: [SwiftEnumDecl] = [],
        types: [SwiftTypeDecl] = [],
        topLevelVars: [SwiftVarDecl] = [],
        topLevelFuncs: [SwiftFuncDecl] = []
    ) {
        self.moduleName = moduleName
        self.enums = enums
        self.types = types
        self.topLevelVars = topLevelVars
        self.topLevelFuncs = topLevelFuncs
    }
}

public struct SwiftAttribute: Sendable, Equatable {
    public let name: String
    public let args: [SwiftExpr]

    public init(name: String, args: [SwiftExpr] = []) {
        self.name = name
        self.args = args
    }
}

public struct SwiftEnumDecl: Sendable, Equatable {
    public let name: String
    public let cases: [String]

    public init(name: String, cases: [String]) {
        self.name = name
        self.cases = cases
    }
}

public enum SwiftTypeKind: String, Sendable, Equatable {
    case `struct`
    case `class`
    case `actor`
}

public struct SwiftTypeDecl: Sendable, Equatable {
    public let kind: SwiftTypeKind
    public let name: String
    public let attributes: [SwiftAttribute]
    public let vars: [SwiftVarDecl]
    public let computedVars: [SwiftComputedVarDecl]
    public let funcs: [SwiftFuncDecl]
    public let nestedEnums: [SwiftEnumDecl]

    public init(
        kind: SwiftTypeKind,
        name: String,
        attributes: [SwiftAttribute] = [],
        vars: [SwiftVarDecl] = [],
        computedVars: [SwiftComputedVarDecl] = [],
        funcs: [SwiftFuncDecl] = [],
        nestedEnums: [SwiftEnumDecl] = []
    ) {
        self.kind = kind
        self.name = name
        self.attributes = attributes
        self.vars = vars
        self.computedVars = computedVars
        self.funcs = funcs
        self.nestedEnums = nestedEnums
    }
}

public struct SwiftVarDecl: Sendable, Equatable {
    public let name: String
    public let isLet: Bool
    public let typeName: String?
    public let initializer: SwiftExpr?
    public let attributes: [SwiftAttribute]
    public let location: SourceLocation

    public init(
        name: String,
        isLet: Bool,
        typeName: String? = nil,
        initializer: SwiftExpr? = nil,
        attributes: [SwiftAttribute] = [],
        location: SourceLocation
    ) {
        self.name = name
        self.isLet = isLet
        self.typeName = typeName
        self.initializer = initializer
        self.attributes = attributes
        self.location = location
    }
}

public struct SwiftComputedVarDecl: Sendable, Equatable {
    public let name: String
    public let typeName: String
    public let body: [SwiftStmt]
    public let attributes: [SwiftAttribute]
    public let location: SourceLocation

    public init(
        name: String,
        typeName: String,
        body: [SwiftStmt],
        attributes: [SwiftAttribute] = [],
        location: SourceLocation
    ) {
        self.name = name
        self.typeName = typeName
        self.body = body
        self.attributes = attributes
        self.location = location
    }
}

public struct SwiftParam: Sendable, Equatable {
    public let label: String?
    public let name: String
    public let typeName: String?

    public init(label: String? = nil, name: String, typeName: String? = nil) {
        self.label = label
        self.name = name
        self.typeName = typeName
    }
}

public struct SwiftFuncDecl: Sendable, Equatable {
    public let name: String
    public let params: [SwiftParam]
    public let returnType: String?
    public let isMutating: Bool
    public let isAsync: Bool
    public let body: [SwiftStmt]
    public let attributes: [SwiftAttribute]
    public let location: SourceLocation

    public init(
        name: String,
        params: [SwiftParam] = [],
        returnType: String? = nil,
        isMutating: Bool = false,
        isAsync: Bool = false,
        body: [SwiftStmt],
        attributes: [SwiftAttribute] = [],
        location: SourceLocation
    ) {
        self.name = name
        self.params = params
        self.returnType = returnType
        self.isMutating = isMutating
        self.isAsync = isAsync
        self.body = body
        self.attributes = attributes
        self.location = location
    }
}

public struct SwiftSwitchCase: Sendable, Equatable {
    public let patterns: [SwiftExpr]
    public let isDefault: Bool
    public let body: [SwiftStmt]

    public init(patterns: [SwiftExpr], isDefault: Bool = false, body: [SwiftStmt]) {
        self.patterns = patterns
        self.isDefault = isDefault
        self.body = body
    }
}

public indirect enum SwiftStmt: Sendable, Equatable {
    case varDecl(name: String, isLet: Bool, value: SwiftExpr)
    case assign(target: SwiftExpr, op: SwiftAssignOp, value: SwiftExpr)
    case expr(SwiftExpr)
    case `if`(condition: SwiftExpr, thenBody: [Self], elseBody: [Self])
    case `guard`(condition: SwiftExpr, elseBody: [Self])
    case `switch`(subject: SwiftExpr, cases: [SwiftSwitchCase])
    case `return`(SwiftExpr?)
    case awaitStmt(label: String, expr: SwiftExpr)
    case either([[Self]])
}

public enum SwiftAssignOp: String, Sendable, Equatable {
    case assign = "="
    case addAssign = "+="
    case subAssign = "-="
    case mulAssign = "*="
}

public struct SwiftCallArg: Sendable, Equatable {
    public let label: String?
    public let value: SwiftExpr

    public init(label: String? = nil, value: SwiftExpr) {
        self.label = label
        self.value = value
    }
}

public struct SwiftDictEntry: Sendable, Equatable {
    public let key: SwiftExpr
    public let value: SwiftExpr

    public init(_ key: SwiftExpr, _ value: SwiftExpr) {
        self.key = key
        self.value = value
    }
}

public indirect enum SwiftExpr: Sendable, Equatable {
    case bool(Bool)
    case int(Int)
    case string(String)
    case nilLiteral
    case identifier(String)
    /// Shorthand enum case `.idle`
    case dotCase(String)

    case array([Self])
    case dictionary([SwiftDictEntry])
    case tuple([Self])

    case unary(String, Self)
    case binary(String, Self, Self)
    case ternary(condition: Self, thenExpr: Self, elseExpr: Self)

    case member(Self, String)
    case subscriptAccess(Self, Self)
    case call(callee: Self, args: [SwiftCallArg], trailingClosure: SwiftClosure?)
    case awaitExpr(Self)
    case closure(SwiftClosure)
}

public struct SwiftClosure: Sendable, Equatable {
    public let params: [String]
    public let body: [SwiftStmt]

    public init(params: [String] = [], body: [SwiftStmt]) {
        self.params = params
        self.body = body
    }
}
