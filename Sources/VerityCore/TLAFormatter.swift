import Foundation

/// Formats a `TLAModule` and `TLAConfig` into standard `.tla` and `.cfg` files
/// compatible with both `verity` and the official Java TLC model checker.
public struct TLAFormatter: Sendable {
    public init() {}

    public static func format(module: TLAModule) -> String {
        var lines: [String] = []
        lines.append("---- MODULE \(module.name) ----")
        if !module.extends.isEmpty {
            lines.append("EXTENDS \(module.extends.joined(separator: ", "))")
        }
        if !module.constants.isEmpty {
            lines.append("CONSTANTS \(module.constants.joined(separator: ", "))")
        }
        if !module.variables.isEmpty {
            lines.append("VARIABLES \(module.variables.joined(separator: ", "))")
        }
        lines.append("")

        for def in module.definitions {
            let prefix = def.isLocal ? "LOCAL " : ""
            let paramStr = def.params.isEmpty ? "" : "(\(def.params.joined(separator: ", ")))"
            let bodyStr = formatExpr(def.body, indent: 2)
            if bodyStr.contains("\n") {
                lines.append("\(prefix)\(def.name)\(paramStr) ==")
                lines.append(bodyStr)
            } else {
                lines.append("\(prefix)\(def.name)\(paramStr) == \(bodyStr)")
            }
            lines.append("")
        }

        for assumption in module.assumptions {
            lines.append("ASSUME \(formatExpr(assumption, indent: 0))")
        }

        lines.append("====")
        return lines.joined(separator: "\n") + "\n"
    }

    public static func format(config: TLAConfig) -> String {
        var lines: [String] = []
        if let spec = config.specification {
            lines.append("SPECIFICATION \(spec)")
        } else {
            if let initName = config.initName { lines.append("INIT \(initName)") }
            if let nextName = config.nextName { lines.append("NEXT \(nextName)") }
        }
        if !config.constants.isEmpty {
            lines.append("CONSTANTS")
            for k in config.constants.keys.sorted() {
                guard let constVal = config.constants[k] else { continue }
                switch constVal {
                case .value(let v): lines.append("  \(k) = \(v.description)")
                case .expr(let e): lines.append("  \(k) = \(formatExpr(e, indent: 0))")
                case .modelValue(let m): lines.append("  \(k) = \(m)")
                case .modelValueSet(let s): lines.append("  \(k) = {\(s.joined(separator: ", "))}")
                }
            }
        }
        for inv in config.invariants {
            lines.append("INVARIANT \(inv)")
        }
        for prop in config.properties {
            lines.append("PROPERTY \(prop)")
        }
        for c in config.constraints {
            lines.append("CONSTRAINT \(c)")
        }
        if !config.checkDeadlock {
            lines.append("CHECK_DEADLOCK FALSE")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    public static func formatExpr(_ expr: TLAExpr, indent: Int = 0) -> String {
        let pad = String(repeating: " ", count: indent)
        switch expr {
        case .bool(let b): return b ? "TRUE" : "FALSE"

        case .int(let i): return String(i)

        case .string(let s):
            let escaped =
                s
                    .replacingOccurrences(of: "\\", with: "\\\\")
                    .replacingOccurrences(of: "\"", with: "\\\"")
            return "\"\(escaped)\""

        case .identifier(let n): return n

        case .primed(let n): return "\(n)'"

        case .at: return "@"

        case .unary(let op, let operand):
            if op == .always, case .stutterAction = operand {
                return "[]\(formatExpr(operand, indent: 0))"
            }
            let sub = formatAtom(operand)
            switch op {
            case .not, .negate, .always, .eventually:
                return "\(op.rawValue)\(sub)"
            case .domain, .subset, .union, .enabled:
                return "\(op.rawValue) \(sub)"
            }

        case .binary(let op, let l, let r):
            return "(\(formatOperand(l, indent: indent)) \(op.rawValue) \(formatOperand(r, indent: indent)))"

        case .conj(let items):
            if items.isEmpty { return "TRUE" }
            if items.count == 1 { return formatExpr(items[0], indent: indent) }
            return items.map { item in
                let formatted = formatExpr(item, indent: indent + 3)
                if formatted.contains("\n") {
                    return "\(pad)/\\ \(formatted.trimmingCharacters(in: CharacterSet(charactersIn: " ")))"
                }
                return "\(pad)/\\ \(formatted)"
            }.joined(separator: "\n")

        case .disj(let items):
            if items.isEmpty { return "FALSE" }
            if items.count == 1 { return formatExpr(items[0], indent: indent) }
            return items.map { item in
                let formatted = formatExpr(item, indent: indent + 3)
                if formatted.contains("\n") {
                    return "\(pad)\\/ \(formatted.trimmingCharacters(in: CharacterSet(charactersIn: " ")))"
                }
                return "\(pad)\\/ \(formatted)"
            }.joined(separator: "\n")

        case .apply(let callee, let args):
            let argStr = args.map { formatExpr($0, indent: 0) }.joined(separator: ", ")
            return "\(formatExpr(callee, indent: 0))(\(argStr))"

        case .index(let base, let idxs):
            let idxStr = idxs.map { formatExpr($0, indent: 0) }.joined(separator: ", ")
            return "\(formatAtom(base))[\(idxStr)]"

        case .field(let base, let f):
            return "\(formatAtom(base)).\(f)"

        case .setLiteral(let elems):
            return "{\(elems.map { formatExpr($0, indent: 0) }.joined(separator: ", "))}"

        case .setFilter(let v, let dom, let pred):
            return "{\(v) \\in \(formatExpr(dom, indent: 0)) : \(formatExpr(pred, indent: 0))}"

        case .setMap(let body, let bounds):
            return "{\(formatExpr(body, indent: 0)) : \(formatBounds(bounds))}"

        case .tuple(let elems):
            return "<<\(elems.map { formatExpr($0, indent: 0) }.joined(separator: ", "))>>"

        case .recordLiteral(let fields):
            let body = fields.map { "\($0.name) |-> \(formatExpr($0.expr, indent: 0))" }.joined(separator: ", ")
            return "[\(body)]"

        case .recordSet(let fields):
            let body = fields.map { "\($0.name) : \(formatExpr($0.expr, indent: 0))" }.joined(separator: ", ")
            return "[\(body)]"

        case .funcLiteral(let bounds, let body):
            return "[\(formatBounds(bounds)) |-> \(formatExpr(body, indent: 0))]"

        case .funcSet(let dom, let codom):
            return "[\(formatExpr(dom, indent: 0)) -> \(formatExpr(codom, indent: 0))]"

        case .except(let base, let updates):
            let updStr = updates.map { u -> String in
                let pathStr = u.path.map { elem -> String in
                    switch elem {
                    case .field(let f): ".\(f)"
                    case .index(let idxs): "[\(idxs.map { formatExpr($0, indent: 0) }.joined(separator: ", "))]"
                    }
                }.joined()
                return "!\(pathStr) = \(formatExpr(u.value, indent: 0))"
            }.joined(separator: ", ")
            return "[\(formatExpr(base, indent: 0)) EXCEPT \(updStr)]"

        case .ifThenElse(let c, let t, let e):
            return "IF \(formatExpr(c, indent: 0)) THEN \(formatExpr(t, indent: 0)) ELSE \(formatExpr(e, indent: 0))"

        case .case(let arms, let other):
            var parts = arms.map { "\(formatExpr($0.condition, indent: 0)) -> \(formatExpr($0.body, indent: 0))" }
            if let other {
                parts.append("OTHER -> \(formatExpr(other, indent: 0))")
            }
            return "CASE " + parts.joined(separator: " [] ")

        case .letIn(let defs, let body):
            if defs.isEmpty {
                return "(\(formatExpr(body, indent: 0)))"
            }
            let defStrs = defs.map { d -> String in
                let p = d.params.isEmpty ? "" : "(\(d.params.joined(separator: ", ")))"
                return "\(d.name)\(p) == \(formatExpr(d.body, indent: 0))"
            }.joined(separator: " ")
            return "LET \(defStrs) IN \(formatExpr(body, indent: 0))"

        case .forall(let bounds, let body):
            return "(\\A \(formatBounds(bounds)) : \(formatInline(body)))"

        case .exists(let bounds, let body):
            return "(\\E \(formatBounds(bounds)) : \(formatInline(body)))"

        case .choose(let v, let dom, let pred):
            if let dom {
                return "(CHOOSE \(v) \\in \(formatExpr(dom, indent: 0)) : \(formatExpr(pred, indent: 0)))"
            }
            return "(CHOOSE \(v) : \(formatExpr(pred, indent: 0)))"

        case .unchanged(let vars):
            if vars.count == 1 {
                return "UNCHANGED \(vars[0])"
            }
            return "UNCHANGED <<\(vars.joined(separator: ", "))>>"

        case .stutterAction(let action, let vars):
            return "[\(formatExpr(action, indent: 0))]_\(formatExpr(vars, indent: 0))"

        case .angleAction(let action, let vars):
            return "<<\(formatExpr(action, indent: 0))>>_\(formatExpr(vars, indent: 0))"

        case .weakFairness(let vars, let action):
            return "WF_\(formatExpr(vars, indent: 0))(\(formatExpr(action, indent: 0)))"

        case .strongFairness(let vars, let action):
            return "SF_\(formatExpr(vars, indent: 0))(\(formatExpr(action, indent: 0)))"
        }
    }

    /// `IF`/`CASE`/`LET` extend as far to the right as possible, so as an operand they must be parenthesised:
    /// `(IF c THEN 1 ELSE 2) + 3` is not `IF c THEN 1 ELSE 2 + 3`.
    private static func formatOperand(_ expr: TLAExpr, indent: Int) -> String {
        let text = formatExpr(expr, indent: indent)
        switch expr {
        case .ifThenElse, .case:
            return "(\(text))"
        case .letIn(let defs, _) where !defs.isEmpty:
            return "(\(text))"
        default:
            return text
        }
    }

    private static func formatAtom(_ expr: TLAExpr) -> String {
        switch expr {
        case .bool, .int, .string, .identifier, .primed, .at, .setLiteral, .tuple, .recordLiteral, .apply, .index,
             .field:
            formatExpr(expr, indent: 0)
        default:
            "(\(formatExpr(expr, indent: 0)))"
        }
    }

    private static func formatBounds(_ bounds: [TLAQuantifierBound]) -> String {
        bounds.map { "\($0.names.joined(separator: ", ")) \\in \(formatExpr($0.domain, indent: 0))" }.joined(
            separator: ", "
        )
    }

    private static func formatInline(_ expr: TLAExpr) -> String {
        switch expr {
        case .conj(let items):
            if items.isEmpty { return "TRUE" }
            if items.count == 1 { return formatInline(items[0]) }
            return "(\(items.map(formatInline).joined(separator: " /\\ ")))"
        case .disj(let items):
            if items.isEmpty { return "FALSE" }
            if items.count == 1 { return formatInline(items[0]) }
            return "(\(items.map(formatInline).joined(separator: " \\/ ")))"
        default:
            return formatExpr(expr, indent: 0)
        }
    }
}
