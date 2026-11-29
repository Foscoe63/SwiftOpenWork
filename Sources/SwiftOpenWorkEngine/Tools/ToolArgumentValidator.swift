import Foundation

/// Validates a tool call's arguments against the tool's JSON schema (the subset models need:
/// type, enum, const, required, properties, additionalProperties, items, bounds, oneOf/anyOf).
/// Every message names the field, so the model can fix that field and retry. Unsupported
/// keywords are ignored, never rejected. Runs after `ToolCallRepair.normalizeArguments`, so
/// what it sees has already had near-misses repaired.
public enum ToolArgumentValidator {

    public static func validate(_ value: Any, against schema: [String: Any], rejectUnknownKeys: Bool, path: String = "") -> [String] {
        var out: [String] = []
        check(value, schema, path, rejectUnknownKeys, &out)
        return out
    }

    public static func message(tool: String, errors: [String]) -> String? {
        guard !errors.isEmpty else { return nil }
        var lines = errors.prefix(8).map { "- \($0)" }
        if errors.count > 8 { lines.append("- …and \(errors.count - 8) more") }
        return "Invalid arguments for `\(tool)`; nothing was executed.\n" + lines.joined(separator: "\n") + "\nFix the call and try again."
    }

    private static func check(_ value: Any, _ schema: [String: Any], _ path: String, _ strict: Bool, _ out: inout [String]) {
        let at = path.isEmpty ? "(arguments)" : path
        for key in ["oneOf", "anyOf"] {
            if let alts = schema[key] as? [[String: Any]] {
                if !alts.contains(where: { alt in var e: [String] = []; check(value, alt, path, strict, &e); return e.isEmpty }) {
                    out.append("\(at): does not match any allowed shape")
                }
                return
            }
        }
        if let c = schema["const"], !equal(c, value) { out.append("\(at): must be \(describe(c))"); return }
        if let allowed = schema["enum"] as? [Any], !allowed.contains(where: { equal($0, value) }) {
            out.append("\(at): must be one of \(allowed.map(describe).joined(separator: ", ")), got \(describe(value))")
            return
        }
        let types: [String] = (schema["type"] as? String).map { [$0] } ?? (schema["type"] as? [String]) ?? []
        if !types.isEmpty, !types.contains(where: { matches(value, $0) }) {
            out.append("\(at): expected \(types.joined(separator: " or ")), got \(typeName(value))")
            return
        }
        if let s = value as? String {
            if let n = number(schema["minLength"]), Double(s.count) < n { out.append("\(at): must be at least \(Int(n)) characters") }
            if let n = number(schema["maxLength"]), Double(s.count) > n { out.append("\(at): must be at most \(Int(n)) characters") }
        } else if isNumber(value), let d = (value as? NSNumber)?.doubleValue {
            if let n = number(schema["minimum"]), d < n { out.append("\(at): must be >= \(n)") }
            if let n = number(schema["maximum"]), d > n { out.append("\(at): must be <= \(n)") }
        } else if let arr = value as? [Any] {
            if let items = schema["items"] as? [String: Any] {
                for (i, v) in arr.enumerated() { check(v, items, "\(path)[\(i)]", strict, &out) }
            }
        } else if let dict = value as? [String: Any] {
            let props = schema["properties"] as? [String: Any] ?? [:]
            for r in schema["required"] as? [String] ?? [] where dict[r] == nil || dict[r] is NSNull {
                out.append("\(path.isEmpty ? "" : path + ".")\(r): required field is missing")
            }
            for (k, v) in dict.sorted(by: { $0.key < $1.key }) {
                let p = path.isEmpty ? k : "\(path).\(k)"
                if let sub = props[k] as? [String: Any] { check(v, sub, p, strict, &out) }
                else if let extra = schema["additionalProperties"] as? [String: Any] { check(v, extra, p, strict, &out) }
                else if (schema["additionalProperties"] as? Bool) == false || (strict && !props.isEmpty && schema["additionalProperties"] == nil) {
                    out.append("\(p): unknown field" + (props.isEmpty ? "" : " (allowed: \(props.keys.sorted().joined(separator: ", ")))"))
                }
            }
        }
    }

    private static func isBool(_ v: Any) -> Bool { CFGetTypeID(v as CFTypeRef) == CFBooleanGetTypeID() }
    private static func isNumber(_ v: Any) -> Bool { v is NSNumber && !isBool(v) }
    private static func number(_ v: Any?) -> Double? { (v as? NSNumber)?.doubleValue }

    private static func matches(_ v: Any, _ type: String) -> Bool {
        switch type {
        case "string": return v is String
        case "boolean": return isBool(v)
        case "number": return isNumber(v)
        case "integer": if isNumber(v), let d = (v as? NSNumber)?.doubleValue { return d == d.rounded() } else { return false }
        case "array": return v is [Any]
        case "object": return v is [String: Any]
        case "null": return v is NSNull
        default: return true
        }
    }

    private static func typeName(_ v: Any) -> String {
        if v is NSNull { return "null" }
        if isBool(v) { return "boolean" }
        if let n = v as? NSNumber { return n.doubleValue == n.doubleValue.rounded() ? "integer" : "number" }
        if v is String { return "string" }
        if v is [Any] { return "array" }
        return "object"
    }

    private static func equal(_ a: Any, _ b: Any) -> Bool {
        (a as AnyObject).isEqual(b as AnyObject)
    }

    private static func describe(_ v: Any) -> String {
        if let s = v as? String { return "\"\(s)\"" }
        if v is NSNull { return "null" }
        return "\(v)"
    }
}
