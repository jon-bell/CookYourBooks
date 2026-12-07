import Foundation

public struct Servings: Sendable, Codable, Hashable {
    public let amount: Double
    public let description: String?
    public let amountMax: Double?

    public init(amount: Double, description: String? = nil, amountMax: Double? = nil) throws {
        guard amount.isFinite, amount > 0 else {
            throw DomainError.invalidServings(amount)
        }
        if let amountMax {
            guard amountMax.isFinite, amountMax >= amount else {
                throw DomainError.invalidServingsMax(amount: amount, max: amountMax)
            }
        }
        self.amount = amount
        self.description = description
        self.amountMax = amountMax
    }

    /// Unchecked initializer for loading stored rows tolerantly.
    public init(uncheckedAmount amount: Double, description: String? = nil, amountMax: Double? = nil) {
        self.amount = amount
        self.description = description
        self.amountMax = amountMax
    }

    public var formatted: String {
        let amt = Self.formatAmount(amount)
        let countForGrammar = amountMax ?? amount
        let trimmed = description?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let desc = trimmed.isEmpty ? (countForGrammar == 1 ? "serving" : "servings") : trimmed
        let word = countForGrammar == 1 ? Self.singular(desc) : Self.plural(desc)
        if let amountMax, amountMax > amount {
            return "\(amt)–\(Self.formatAmount(amountMax)) \(word)"
        }
        return "\(amt) \(word)"
    }

    private static func formatAmount(_ n: Double) -> String {
        let rounded = (n * 100).rounded() / 100
        return Quantity.formatNumber(rounded)
    }

    private static let irregularSingular: [String: String] = [
        "loaves": "loaf",
        "people": "person",
        "leaves": "leaf",
        "servings": "serving",
        "slices": "slice",
        "patties": "patty",
    ]

    private static let irregularPlural: [String: String] = [
        "loaf": "loaves",
        "person": "people",
        "people": "people",
        "leaf": "leaves",
        "serving": "servings",
        "slice": "slices",
        "patty": "patties",
    ]

    private static func singular(_ word: String) -> String {
        let lower = word.lowercased()
        if let rep = irregularSingular[lower] { return matchCase(word, rep) }
        if lower.hasSuffix("ies") && lower.count > 3 {
            return matchCase(word, String(lower.dropLast(3)) + "y")
        }
        if lower.hasSuffix("es") && !lower.hasSuffix("oes") && lower.count > 2 {
            return matchCase(word, String(lower.dropLast(2)))
        }
        if lower.hasSuffix("s") && !lower.hasSuffix("ss") && lower.count > 1 {
            return matchCase(word, String(lower.dropLast()))
        }
        return word
    }

    private static func plural(_ word: String) -> String {
        let lower = word.lowercased()
        if let rep = irregularPlural[lower] { return matchCase(word, rep) }
        if lower.hasSuffix("s") || lower.hasSuffix("x") || lower.hasSuffix("z") { return word }
        if lower.hasSuffix("y"), lower.count > 1 {
            let beforeY = lower[lower.index(before: lower.index(before: lower.endIndex))]
            if !"aeiou".contains(beforeY) {
                return matchCase(word, String(lower.dropLast()) + "ies")
            }
        }
        return word + "s"
    }

    private static func matchCase(_ source: String, _ replacement: String) -> String {
        if source == source.uppercased() { return replacement.uppercased() }
        if let first = source.first, String(first) == String(first).uppercased() {
            return replacement.prefix(1).uppercased() + replacement.dropFirst()
        }
        return replacement
    }
}
