import Foundation

public enum DomainError: Error, Sendable, Equatable, LocalizedError {
    case invalidExactAmount(Double)
    case invalidFraction(whole: Int, numerator: Int, denominator: Int)
    case invalidRange(min: Double, max: Double)
    case invalidScaleFactor(Double)
    case invalidServings(Double)
    case invalidServingsMax(amount: Double, max: Double)
    case invalidConversionFactor(Double)
    case emptyTagLabel

    public var errorDescription: String? {
        switch self {
        case .invalidExactAmount(let a): "Invalid exact amount: \(a)"
        case .invalidFraction(let w, let n, let d): "Invalid fraction: \(w) \(n)/\(d)"
        case .invalidRange(let lo, let hi): "Invalid range: \(lo)...\(hi)"
        case .invalidScaleFactor(let f): "Invalid scale factor: \(f)"
        case .invalidServings(let a): "Invalid servings amount: \(a)"
        case .invalidServingsMax(let a, let m): "Invalid servings max \(m) < \(a)"
        case .invalidConversionFactor(let f): "Invalid conversion factor: \(f)"
        case .emptyTagLabel: "Tag label cannot be empty"
        }
    }
}

/// Discriminated union matching `StoredQuantity` / `Quantity` in TypeScript.
/// Wire JSON format uses `"type": "EXACT" | "FRACTIONAL" | "RANGE"`.
public enum Quantity: Sendable, Hashable {
    case exact(amount: Double, unit: String)
    case fractional(whole: Int, numerator: Int, denominator: Int, unit: String)
    case range(min: Double, max: Double, unit: String)

    public static func makeExact(_ amount: Double, unit: String) throws -> Quantity {
        guard amount.isFinite, amount >= 0 else {
            throw DomainError.invalidExactAmount(amount)
        }
        return .exact(amount: amount, unit: unit)
    }

    public static func makeFractional(whole: Int, numerator: Int, denominator: Int, unit: String) throws -> Quantity {
        guard whole >= 0, numerator >= 0, denominator > 0 else {
            throw DomainError.invalidFraction(whole: whole, numerator: numerator, denominator: denominator)
        }
        if !(whole == 0 && numerator == 0) && numerator >= denominator {
            throw DomainError.invalidFraction(whole: whole, numerator: numerator, denominator: denominator)
        }
        return .fractional(whole: whole, numerator: numerator, denominator: denominator, unit: unit)
    }

    public static func makeRange(min: Double, max: Double, unit: String) throws -> Quantity {
        guard min.isFinite, max.isFinite, min >= 0, max >= 0, min <= max else {
            throw DomainError.invalidRange(min: min, max: max)
        }
        return .range(min: min, max: max, unit: unit)
    }

    public var unit: String {
        switch self {
        case .exact(_, let u), .fractional(_, _, _, let u), .range(_, _, let u):
            return u
        }
    }

    public var numericValue: Double {
        switch self {
        case .exact(let amount, _):
            return amount
        case .fractional(let w, let n, let d, _):
            return Double(w) + Double(n) / Double(d)
        case .range(let min, let max, _):
            return (min + max) / 2.0
        }
    }

    public func scaled(by factor: Double) throws -> Quantity {
        guard factor.isFinite, factor > 0 else {
            throw DomainError.invalidScaleFactor(factor)
        }
        switch self {
        case .exact(let amount, let unit):
            return try .makeExact(amount * factor, unit: unit)
        case .fractional(let w, let n, let d, let unit):
            let total = (Double(w) + Double(n) / Double(d)) * factor
            return try .makeExact(total, unit: unit)
        case .range(let min, let max, let unit):
            return try .makeRange(min: min * factor, max: max * factor, unit: unit)
        }
    }

    public func converted(factor: Double, toUnit: String) throws -> Quantity {
        guard factor.isFinite, factor > 0 else {
            throw DomainError.invalidConversionFactor(factor)
        }
        switch self {
        case .exact(let amount, _):
            return try .makeExact(amount * factor, unit: toUnit)
        case .fractional(let w, let n, let d, _):
            let total = (Double(w) + Double(n) / Double(d)) * factor
            return try .makeExact(total, unit: toUnit)
        case .range(let min, let max, _):
            return try .makeRange(min: min * factor, max: max * factor, unit: toUnit)
        }
    }

    public var formatted: String {
        switch self {
        case .exact(let amount, let unit):
            return Self.join(Self.formatNumber(amount), unit)
        case .fractional(let whole, let numerator, let denominator, let unit):
            var parts: [String] = []
            if whole > 0 { parts.append(String(whole)) }
            if numerator > 0 { parts.append("\(numerator)/\(denominator)") }
            if parts.isEmpty { parts.append("0") }
            return Self.join(parts.joined(separator: " "), unit)
        case .range(let min, let max, let unit):
            return Self.join("\(Self.formatNumber(min))–\(Self.formatNumber(max))", unit)
        }
    }

    private static func join(_ value: String, _ unit: String) -> String {
        let u = unit.trimmingCharacters(in: .whitespaces)
        return u.isEmpty ? value : "\(value) \(u)"
    }

    public static func formatNumber(_ n: Double) -> String {
        if n.rounded() == n, abs(n) < Double(Int.max) {
            return String(Int(n))
        }
        var s = String(format: "%.2f", n)
        while s.hasSuffix("0") { s.removeLast() }
        if s.hasSuffix(".") { s.removeLast() }
        return s
    }
}

extension Quantity: Codable {
    private enum CodingKeys: String, CodingKey {
        case type, amount, whole, numerator, denominator, min, max, unit
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decode(String.self, forKey: .type)
        let unit = (try? c.decode(String.self, forKey: .unit)) ?? ""
        switch type {
        case "EXACT":
            let amount = try c.decode(Double.self, forKey: .amount)
            self = try .makeExact(amount, unit: unit)
        case "FRACTIONAL":
            let whole = try c.decode(Int.self, forKey: .whole)
            let numerator = try c.decode(Int.self, forKey: .numerator)
            let denominator = try c.decode(Int.self, forKey: .denominator)
            self = try .makeFractional(whole: whole, numerator: numerator, denominator: denominator, unit: unit)
        case "RANGE":
            let min = try c.decode(Double.self, forKey: .min)
            let max = try c.decode(Double.self, forKey: .max)
            self = try .makeRange(min: min, max: max, unit: unit)
        default:
            throw DecodingError.dataCorruptedError(forKey: .type, in: c, debugDescription: "Unknown quantity type: \(type)")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .exact(let amount, let unit):
            try c.encode("EXACT", forKey: .type)
            try c.encode(amount, forKey: .amount)
            try c.encode(unit, forKey: .unit)
        case .fractional(let whole, let numerator, let denominator, let unit):
            try c.encode("FRACTIONAL", forKey: .type)
            try c.encode(whole, forKey: .whole)
            try c.encode(numerator, forKey: .numerator)
            try c.encode(denominator, forKey: .denominator)
            try c.encode(unit, forKey: .unit)
        case .range(let min, let max, let unit):
            try c.encode("RANGE", forKey: .type)
            try c.encode(min, forKey: .min)
            try c.encode(max, forKey: .max)
            try c.encode(unit, forKey: .unit)
        }
    }
}
