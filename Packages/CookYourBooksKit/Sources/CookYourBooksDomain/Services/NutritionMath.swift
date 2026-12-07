import Foundation

public enum NutritionSource: String, Sendable, Codable, Hashable {
    case usdaFdc = "USDA_FDC"
    case openFoodFacts = "OPEN_FOOD_FACTS"
}

public struct NutritionPortion: Sendable, Codable, Hashable {
    public let unit: String
    public let grams: Double

    public init(unit: String, grams: Double) {
        self.unit = unit
        self.grams = grams
    }
}

public struct NutritionFact: Sendable, Codable, Hashable {
    public let source: NutritionSource
    public let sourceId: String
    public let description: String
    public let brand: String?
    public let caloriesKcal: Double?
    public let proteinG: Double?
    public let fatG: Double?
    public let saturatedFatG: Double?
    public let carbsG: Double?
    public let sugarG: Double?
    public let fiberG: Double?
    public let sodiumMg: Double?
    public let portions: [NutritionPortion]

    public init(
        source: NutritionSource,
        sourceId: String,
        description: String,
        brand: String? = nil,
        caloriesKcal: Double? = nil,
        proteinG: Double? = nil,
        fatG: Double? = nil,
        saturatedFatG: Double? = nil,
        carbsG: Double? = nil,
        sugarG: Double? = nil,
        fiberG: Double? = nil,
        sodiumMg: Double? = nil,
        portions: [NutritionPortion] = []
    ) {
        self.source = source
        self.sourceId = sourceId
        self.description = description
        self.brand = brand
        self.caloriesKcal = caloriesKcal
        self.proteinG = proteinG
        self.fatG = fatG
        self.saturatedFatG = saturatedFatG
        self.carbsG = carbsG
        self.sugarG = sugarG
        self.fiberG = fiberG
        self.sodiumMg = sodiumMg
        self.portions = portions
    }
}

public struct DensityRule: Sendable, Codable, Hashable {
    public let fromUnit: String
    public let factor: Double
    public let ingredientName: String?

    public init(fromUnit: String, factor: Double, ingredientName: String? = nil) {
        self.fromUnit = fromUnit
        self.factor = factor
        self.ingredientName = ingredientName
    }
}

public struct NutritionConversionContext: Sendable, Hashable {
    public let densityRules: [DensityRule]
    public let portions: [NutritionPortion]
    public let overrideGramsPerUnit: [String: Double]

    public init(
        densityRules: [DensityRule] = [],
        portions: [NutritionPortion] = [],
        overrideGramsPerUnit: [String: Double] = [:]
    ) {
        self.densityRules = densityRules
        self.portions = portions
        self.overrideGramsPerUnit = overrideGramsPerUnit
    }
}

public enum GramsConversionSource: String, Sendable, Codable, Hashable {
    case override
    case density
    case densityVolume = "density-volume"
    case portion
    case mass
    case waterEquiv = "water-equiv"
}

public struct GramsConversionResult: Sendable, Hashable {
    public let grams: Double
    public let approximate: Bool
    public let source: GramsConversionSource

    public init(grams: Double, approximate: Bool, source: GramsConversionSource) {
        self.grams = grams
        self.approximate = approximate
        self.source = source
    }
}

public struct NutrientTotals: Sendable, Codable, Hashable {
    public let caloriesKcal: Double
    public let proteinG: Double
    public let fatG: Double
    public let saturatedFatG: Double
    public let carbsG: Double
    public let sugarG: Double
    public let fiberG: Double
    public let sodiumMg: Double
    public let totalGrams: Double
    public let matchedCount: Int
    public let totalCount: Int
    public let approximate: Bool

    public func scaled(by factor: Double) -> NutrientTotals {
        NutrientTotals(
            caloriesKcal: caloriesKcal * factor,
            proteinG: proteinG * factor,
            fatG: fatG * factor,
            saturatedFatG: saturatedFatG * factor,
            carbsG: carbsG * factor,
            sugarG: sugarG * factor,
            fiberG: fiberG * factor,
            sodiumMg: sodiumMg * factor,
            totalGrams: totalGrams * factor,
            matchedCount: matchedCount,
            totalCount: totalCount,
            approximate: approximate
        )
    }
}

public enum NutritionMath {
    private static let volumeToMl: [String: Double] = [
        "ml": 1, "milliliter": 1, "milliliters": 1,
        "l": 1000, "liter": 1000, "liters": 1000,
        "tsp": 4.92892, "teaspoon": 4.92892, "teaspoons": 4.92892,
        "tbsp": 14.7868, "tablespoon": 14.7868, "tablespoons": 14.7868,
        "cup": 236.588, "cups": 236.588,
        "fluid ounce": 29.5735, "fluid ounces": 29.5735, "fl oz": 29.5735,
        "pint": 473.176, "pints": 473.176,
        "quart": 946.353, "quarts": 946.353,
        "gallon": 3785.41, "gallons": 3785.41,
    ]

    private static let massToG: [String: Double] = [
        "g": 1, "gram": 1, "grams": 1,
        "kg": 1000, "kilogram": 1000, "kilograms": 1000,
        "mg": 0.001, "milligram": 0.001, "milligrams": 0.001,
        "oz": 28.3495, "ounce": 28.3495, "ounces": 28.3495,
        "lb": 453.592, "pound": 453.592, "pounds": 453.592,
    ]

    public static func tokenizeIngredient(_ text: String) -> [String] {
        text.lowercased()
            .replacingOccurrences(of: #"[^a-z0-9]+"#, with: " ", options: .regularExpression)
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
    }

    public static func quantityToGrams(
        amount: Double,
        unit: String,
        ingredientName: String,
        context: NutritionConversionContext = .init()
    ) -> GramsConversionResult? {
        let u = unit.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let recipeTokens = Set(tokenizeIngredient(ingredientName))

        if let ov = context.overrideGramsPerUnit[u] {
            return GramsConversionResult(grams: amount * ov, approximate: false, source: .override)
        }

        func bestRule(for forUnit: String) -> Double? {
            var best: (specificity: Int, factor: Double)?
            for r in context.densityRules {
                guard r.fromUnit.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == forUnit else {
                    continue
                }
                if let ruleName = r.ingredientName, !ruleName.isEmpty {
                    let ruleTokens = tokenizeIngredient(ruleName)
                    guard !ruleTokens.isEmpty, ruleTokens.allSatisfy({ recipeTokens.contains($0) }) else {
                        continue
                    }
                    if best == nil || ruleTokens.count > best!.specificity {
                        best = (ruleTokens.count, r.factor)
                    }
                } else {
                    if best == nil { best = (0, r.factor) }
                }
            }
            return best?.factor
        }

        if let factor = bestRule(for: u) {
            return GramsConversionResult(grams: amount * factor, approximate: false, source: .density)
        }

        if let p = context.portions.first(where: { $0.unit.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == u }) {
            return GramsConversionResult(grams: amount * p.grams, approximate: false, source: .portion)
        }

        if let mlPerUnit = volumeToMl[u], let gPerMl = bestRule(for: "milliliter") ?? bestRule(for: "ml") {
            return GramsConversionResult(grams: amount * mlPerUnit * gPerMl, approximate: false, source: .densityVolume)
        }

        if let gPerUnit = massToG[u] {
            return GramsConversionResult(grams: amount * gPerUnit, approximate: false, source: .mass)
        }

        if let mlPerUnit = volumeToMl[u] {
            return GramsConversionResult(grams: amount * mlPerUnit, approximate: true, source: .waterEquiv)
        }

        return nil
    }

    public static func totalNutrition(
        ingredients: [(grams: Double, approximate: Bool, fact: NutritionFact?)],
        totalIngredientCount: Int
    ) -> NutrientTotals {
        var cal = 0.0, protein = 0.0, fat = 0.0, satFat = 0.0
        var carbs = 0.0, sugar = 0.0, fiber = 0.0, sodium = 0.0
        var totalGrams = 0.0
        var matched = 0
        var anyApprox = false

        for item in ingredients {
            guard let f = item.fact else { continue }
            matched += 1
            totalGrams += item.grams
            if item.approximate { anyApprox = true }
            let scale = item.grams / 100.0
            cal += (f.caloriesKcal ?? 0) * scale
            protein += (f.proteinG ?? 0) * scale
            fat += (f.fatG ?? 0) * scale
            satFat += (f.saturatedFatG ?? 0) * scale
            carbs += (f.carbsG ?? 0) * scale
            sugar += (f.sugarG ?? 0) * scale
            fiber += (f.fiberG ?? 0) * scale
            sodium += (f.sodiumMg ?? 0) * scale
        }

        return NutrientTotals(
            caloriesKcal: cal,
            proteinG: protein,
            fatG: fat,
            saturatedFatG: satFat,
            carbsG: carbs,
            sugarG: sugar,
            fiberG: fiber,
            sodiumMg: sodium,
            totalGrams: totalGrams,
            matchedCount: matched,
            totalCount: totalIngredientCount,
            approximate: anyApprox
        )
    }

    public static func scaleToServing(
        totals: NutrientTotals,
        servingsCount: Double
    ) -> NutrientTotals {
        guard servingsCount > 0 else { return totals }
        return totals.scaled(by: 1.0 / servingsCount)
    }

    public static func scaleByWeight(
        totals: NutrientTotals,
        servingGrams: Double
    ) -> NutrientTotals {
        guard totals.totalGrams > 0, servingGrams > 0 else { return totals }
        return totals.scaled(by: servingGrams / totals.totalGrams)
    }
}
