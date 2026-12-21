import Foundation

public struct TLAConfigParseError: Error, CustomStringConvertible, Sendable {
    public let message: String
    public let line: Int

    public var description: String {
        "TLA+ .cfg parse error at line \(line): \(message)"
    }
}

/// Parser for standard TLC `.cfg` files (SPECIFICATION, INIT, NEXT, INVARIANT(S),
/// PROPERTY/PROPERTIES, CONSTANT(S), CONSTRAINT(S), CHECK_DEADLOCK).
public struct TLAConfigParser: Sendable {
    public init() {}

    public static func parse(_ source: String) throws -> TLAConfig {
        var config = TLAConfig()
        let lines = source.components(separatedBy: .newlines)

        enum Section {
            case none
            case invariants
            case properties
            case constants
            case constraints
        }

        var section: Section = .none

        for (idx, rawLine) in lines.enumerated() {
            let lineNum = idx + 1
            // Strip `\*` line comments
            let stripped: String = if let commentRange = rawLine.range(of: "\\*") {
                String(rawLine[..<commentRange.lowerBound])
            } else {
                rawLine
            }
            let line = stripped.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }

            let parts = line.split(maxSplits: 1, whereSeparator: { $0.isWhitespace }).map(String.init)
            let keyword = parts[0]
            let rest = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : ""

            switch keyword {
            case "SPECIFICATION":
                section = .none
                guard !rest.isEmpty else {
                    throw TLAConfigParseError(message: "Missing name after SPECIFICATION", line: lineNum)
                }
                config.specification = rest
            case "INIT":
                section = .none
                guard !rest.isEmpty else {
                    throw TLAConfigParseError(message: "Missing name after INIT", line: lineNum)
                }
                config.initName = rest
            case "NEXT":
                section = .none
                guard !rest.isEmpty else {
                    throw TLAConfigParseError(message: "Missing name after NEXT", line: lineNum)
                }
                config.nextName = rest
            case "INVARIANT", "INVARIANTS":
                section = .invariants
                config.invariants.append(contentsOf: names(in: rest))
            case "PROPERTY", "PROPERTIES":
                section = .properties
                config.properties.append(contentsOf: names(in: rest))
            case "CONSTANT", "CONSTANTS":
                section = .constants
                if !rest.isEmpty {
                    let (k, v) = try parseConstantAssignment(rest, line: lineNum)
                    config.constants[k] = v
                }
            case "CONSTRAINT", "CONSTRAINTS":
                section = .constraints
                config.constraints.append(contentsOf: names(in: rest))
            case "CHECK_DEADLOCK":
                section = .none
                let upper = rest.uppercased()
                if upper == "FALSE" {
                    config.checkDeadlock = false
                } else if upper == "TRUE" {
                    config.checkDeadlock = true
                } else {
                    throw TLAConfigParseError(message: "Expected TRUE or FALSE after CHECK_DEADLOCK", line: lineNum)
                }
            default:
                switch section {
                case .invariants:
                    config.invariants.append(contentsOf: names(in: line))
                case .properties:
                    config.properties.append(contentsOf: names(in: line))
                case .constraints:
                    config.constraints.append(contentsOf: names(in: line))
                case .constants:
                    let (k, v) = try parseConstantAssignment(line, line: lineNum)
                    config.constants[k] = v
                case .none:
                    throw TLAConfigParseError(message: "Unexpected directive '\(line)'", line: lineNum)
                }
            }
        }

        return config
    }

    /// The names on one line of an INVARIANT / PROPERTY / CONSTRAINT section. TLC's config format is
    /// token-based, so several names may share a line, separated by spaces or commas.
    private static func names(in text: String) -> [String] {
        text.split(whereSeparator: { $0.isWhitespace || $0 == "," }).map(String.init)
    }

    private static func parseConstantAssignment(_ text: String, line: Int) throws -> (String, TLAConstantValue) {
        guard let eqIdx = text.firstIndex(of: "=") else {
            // Bare model value declaration `c` means `c = c`; reject malformed forms like `N <- 3`.
            let name = text.trimmingCharacters(in: .whitespaces)
            guard isModelValueIdent(name) else {
                throw TLAConfigParseError(
                    message: "Invalid CONSTANT entry '\(text)' (expected 'Name = Value' or bare model value)",
                    line: line
                )
            }
            return (name, .modelValue(name))
        }
        let name = String(text[..<eqIdx]).trimmingCharacters(in: .whitespaces)
        let rhs = String(text[text.index(after: eqIdx)...]).trimmingCharacters(in: .whitespaces)
        guard isModelValueIdent(name), !rhs.isEmpty else {
            throw TLAConfigParseError(message: "Invalid CONSTANT assignment '\(text)'", line: line)
        }
        // Check for set of model values `{m1, m2}`
        if rhs.hasPrefix("{"), rhs.hasSuffix("}") {
            let inner = String(rhs.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
            if inner.isEmpty {
                return (name, .value(.set([])))
            }
            let items = inner.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            if items.allSatisfy({ isModelValueIdent($0) }) {
                return (name, .modelValueSet(items))
            }
        }
        if isModelValueIdent(rhs), rhs != "TRUE", rhs != "FALSE" {
            return (name, .modelValue(rhs))
        }
        let expr = try TLAParser.parseExpression(rhs)
        return (name, .expr(expr))
    }

    private static func isModelValueIdent(_ s: String) -> Bool {
        guard let first = s.first, first.isLetter || first == "_" else { return false }
        return s.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }
    }
}
