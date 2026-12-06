import Foundation

public enum ConversionRulePriority: String, Sendable, Codable, CaseIterable, Hashable {
    case house = "HOUSE"
    case recipe = "RECIPE"
    case global = "GLOBAL"
    case standard = "STANDARD"

    var rank: Int {
        switch self {
        case .house: 0
        case .recipe: 1
        case .global: 2
        case .standard: 3
        }
    }
}

public struct ConversionRule: Sendable, Codable, Hashable, Identifiable {
    public let id: String
    public let fromUnit: String
    public let toUnit: String
    public let factor: Double
    public let ingredientName: String?
    public let notes: String?
    public let priority: ConversionRulePriority

    public init(
        id: String = UUID().uuidString.lowercased(),
        fromUnit: String,
        toUnit: String,
        factor: Double,
        ingredientName: String? = nil,
        notes: String? = nil,
        priority: ConversionRulePriority
    ) throws {
        guard factor.isFinite, factor > 0 else {
            throw DomainError.invalidConversionFactor(factor)
        }
        self.id = id
        self.fromUnit = fromUnit
        self.toUnit = toUnit
        self.factor = factor
        self.ingredientName = ingredientName
        self.notes = notes
        self.priority = priority
    }

    init(
        uncheckedFrom: String,
        to: String,
        factor: Double,
        ingredientName: String? = nil,
        priority: ConversionRulePriority
    ) {
        self.id = "\(priority.rawValue):\(uncheckedFrom)->\(to):\(ingredientName ?? "*")"
        self.fromUnit = uncheckedFrom
        self.toUnit = to
        self.factor = factor
        self.ingredientName = ingredientName
        self.notes = nil
        self.priority = priority
    }
}

/// Layered conversion registry (HOUSE > RECIPE > GLOBAL > STANDARD) with automatic
/// rule inversion and one-hop transitive lookup. Immutable value type.
public struct ConversionRegistry: Sendable, Hashable {
    public let rules: [ConversionRule]

    public static let standardRules: [ConversionRule] = [
        ConversionRule(uncheckedFrom: "liter", to: "milliliter", factor: 1000, priority: .standard),
        ConversionRule(uncheckedFrom: "milliliter", to: "liter", factor: 0.001, priority: .standard),
        ConversionRule(uncheckedFrom: "tablespoon", to: "teaspoon", factor: 3, priority: .standard),
        ConversionRule(uncheckedFrom: "teaspoon", to: "tablespoon", factor: 1.0 / 3.0, priority: .standard),
        ConversionRule(uncheckedFrom: "cup", to: "tablespoon", factor: 16, priority: .standard),
        ConversionRule(uncheckedFrom: "tablespoon", to: "cup", factor: 1.0 / 16.0, priority: .standard),
        ConversionRule(uncheckedFrom: "cup", to: "fluid ounce", factor: 8, priority: .standard),
        ConversionRule(uncheckedFrom: "fluid ounce", to: "cup", factor: 1.0 / 8.0, priority: .standard),
        ConversionRule(uncheckedFrom: "pint", to: "cup", factor: 2, priority: .standard),
        ConversionRule(uncheckedFrom: "quart", to: "pint", factor: 2, priority: .standard),
        ConversionRule(uncheckedFrom: "gallon", to: "quart", factor: 4, priority: .standard),
        ConversionRule(uncheckedFrom: "cup", to: "milliliter", factor: 236.588, priority: .standard),
        ConversionRule(uncheckedFrom: "tablespoon", to: "milliliter", factor: 14.787, priority: .standard),
        ConversionRule(uncheckedFrom: "teaspoon", to: "milliliter", factor: 4.929, priority: .standard),
        ConversionRule(uncheckedFrom: "kilogram", to: "gram", factor: 1000, priority: .standard),
        ConversionRule(uncheckedFrom: "gram", to: "kilogram", factor: 0.001, priority: .standard),
        ConversionRule(uncheckedFrom: "pound", to: "ounce", factor: 16, priority: .standard),
        ConversionRule(uncheckedFrom: "ounce", to: "pound", factor: 1.0 / 16.0, priority: .standard),
        ConversionRule(uncheckedFrom: "ounce", to: "gram", factor: 28.3495, priority: .standard),
        ConversionRule(uncheckedFrom: "pound", to: "gram", factor: 453.592, priority: .standard),
        ConversionRule(uncheckedFrom: "gram", to: "ounce", factor: 1.0 / 28.3495, priority: .standard),
    ]

    public static let standard = ConversionRegistry(rules: standardRules)

    public init(rules: [ConversionRule] = ConversionRegistry.standardRules) {
        self.rules = rules
    }

    public func withRule(_ rule: ConversionRule) -> ConversionRegistry {
        ConversionRegistry(rules: [rule] + rules)
    }

    public func withRules(_ extra: [ConversionRule]) -> ConversionRegistry {
        ConversionRegistry(rules: extra + rules)
    }

    public func findFactor(from fromUnit: String, to toUnit: String, ingredientName: String? = nil) -> Double? {
        if fromUnit == toUnit { return 1.0 }
        if let direct = findDirect(from: fromUnit, to: toUnit, ingredientName: ingredientName) {
            return direct
        }
        // One-hop transitive search across intermediate units.
        var intermediates: Set<String> = []
        for r in rules where ingredientMatches(r, ingredientName) {
            if r.fromUnit == fromUnit { intermediates.insert(r.toUnit) }
            else if r.toUnit == fromUnit { intermediates.insert(r.fromUnit) }
        }
        var best: (rank: Int, factor: Double)?
        for mid in intermediates {
            if let a = findDirect(from: fromUnit, to: mid, ingredientName: ingredientName),
               let b = findDirect(from: mid, to: toUnit, ingredientName: ingredientName)
            {
                let rank = ConversionRulePriority.standard.rank
                if best == nil || rank < best!.rank {
                    best = (rank, a * b)
                }
            }
        }
        return best?.factor
    }

    private func ingredientMatches(_ rule: ConversionRule, _ ingredientName: String?) -> Bool {
        guard let ruleIng = rule.ingredientName, !ruleIng.isEmpty else { return true }
        guard let ingredientName else { return false }
        return ruleIng.lowercased() == ingredientName.lowercased()
    }

    private func findDirect(from: String, to: String, ingredientName: String?) -> Double? {
        var best: (rank: Int, factor: Double, specific: Bool)?
        for r in rules where ingredientMatches(r, ingredientName) {
            let factor: Double?
            if r.fromUnit == from && r.toUnit == to {
                factor = r.factor
            } else if r.fromUnit == to && r.toUnit == from {
                factor = 1.0 / r.factor
            } else {
                factor = nil
            }
            guard let factor else { continue }
            let rank = r.priority.rank
            let specific = r.ingredientName?.isEmpty == false
            if best == nil
                || rank < best!.rank
                || (rank == best!.rank && specific && !best!.specific)
            {
                best = (rank, factor, specific)
            }
        }
        return best?.factor
    }
}
