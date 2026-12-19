import Foundation

public struct MulticookDetectedDuration: Sendable, Hashable, Codable {
    public let label: String
    public let seconds: Int

    public init(label: String, seconds: Int) {
        self.label = label
        self.seconds = seconds
    }
}

public struct OverlayIngredientContribution: Sendable, Hashable, Identifiable {
    public var id: String { "\(recipeId):\(ingredientId)" }
    public let recipeId: String
    public let recipeTitle: String
    public let colorIndex: Int
    public let ingredientId: String
    public let originalName: String
    public let quantityText: String
    public let preparation: String?
    public let notes: String?

    public init(
        recipeId: String,
        recipeTitle: String,
        colorIndex: Int,
        ingredientId: String,
        originalName: String,
        quantityText: String,
        preparation: String? = nil,
        notes: String? = nil
    ) {
        self.recipeId = recipeId
        self.recipeTitle = recipeTitle
        self.colorIndex = colorIndex
        self.ingredientId = ingredientId
        self.originalName = originalName
        self.quantityText = quantityText
        self.preparation = preparation
        self.notes = notes
    }
}

public struct OverlayIngredientGroup: Sendable, Hashable, Identifiable {
    public var id: String { key }
    public let key: String
    public let displayName: String
    public let combinedQuantityText: String
    public let isShared: Bool
    public let recipeIds: [String]
    public let contributions: [OverlayIngredientContribution]
    public let batchPrepHint: String?

    public init(
        key: String,
        displayName: String,
        combinedQuantityText: String,
        isShared: Bool,
        recipeIds: [String],
        contributions: [OverlayIngredientContribution],
        batchPrepHint: String? = nil
    ) {
        self.key = key
        self.displayName = displayName
        self.combinedQuantityText = combinedQuantityText
        self.isShared = isShared
        self.recipeIds = recipeIds
        self.contributions = contributions
        self.batchPrepHint = batchPrepHint
    }
}

public enum EquipmentCategory: String, Sendable, Hashable, Codable {
    case bowl = "BOWL"
    case cookware = "COOKWARE"
    case bakeware = "BAKEWARE"
    case appliance = "APPLIANCE"
    case tool = "TOOL"

    public var sortRank: Int {
        switch self {
        case .bowl: 0
        case .bakeware: 1
        case .cookware: 2
        case .appliance: 3
        case .tool: 4
        }
    }
}

public struct EquipmentSizeBreakdown: Sendable, Hashable, Identifiable {
    public var id: String { size }
    public let size: String
    public let count: Int
    public let recipeIds: [String]

    public init(size: String, count: Int, recipeIds: [String]) {
        self.size = size
        self.count = count
        self.recipeIds = recipeIds
    }
}

public struct EquipmentRollupItem: Sendable, Hashable, Identifiable {
    public var id: String { key }
    public let key: String
    public let name: String
    public let category: EquipmentCategory
    public let recommendedCount: Int
    public let sizeBreakdown: [EquipmentSizeBreakdown]
    public let recipeIds: [String]
    public let isShared: Bool
    public let notes: String?

    public init(
        key: String,
        name: String,
        category: EquipmentCategory,
        recommendedCount: Int,
        sizeBreakdown: [EquipmentSizeBreakdown],
        recipeIds: [String],
        isShared: Bool,
        notes: String? = nil
    ) {
        self.key = key
        self.name = name
        self.category = category
        self.recommendedCount = recommendedCount
        self.sizeBreakdown = sizeBreakdown
        self.recipeIds = recipeIds
        self.isShared = isShared
        self.notes = notes
    }
}

public enum ResourceConflictKind: String, Sendable, Hashable, Codable {
    case ovenMatch = "OVEN_MATCH"
    case ovenTempConflict = "OVEN_TEMP_CONFLICT"
    case sharedAppliance = "SHARED_APPLIANCE"
}

public enum ResourceConflictSeverity: String, Sendable, Hashable, Codable {
    case info = "INFO"
    case warning = "WARNING"
}

public struct ResourceConflict: Sendable, Hashable, Identifiable {
    public let id: String
    public let kind: ResourceConflictKind
    public let severity: ResourceConflictSeverity
    public let title: String
    public let detail: String
    public let recipeIds: [String]
    public let temperaturesF: [Int]?

    public init(
        id: String,
        kind: ResourceConflictKind,
        severity: ResourceConflictSeverity,
        title: String,
        detail: String,
        recipeIds: [String],
        temperaturesF: [Int]? = nil
    ) {
        self.id = id
        self.kind = kind
        self.severity = severity
        self.title = title
        self.detail = detail
        self.recipeIds = recipeIds
        self.temperaturesF = temperaturesF
    }
}

public struct OverlayStepIngredientRef: Sendable, Hashable, Identifiable {
    public var id: String { ingredientId }
    public let ingredientId: String
    public let name: String
    public let quantityText: String?
    public let sharedKey: String
    public let isShared: Bool
    public let otherRecipeTitles: [String]

    public init(
        ingredientId: String,
        name: String,
        quantityText: String? = nil,
        sharedKey: String,
        isShared: Bool,
        otherRecipeTitles: [String]
    ) {
        self.ingredientId = ingredientId
        self.name = name
        self.quantityText = quantityText
        self.sharedKey = sharedKey
        self.isShared = isShared
        self.otherRecipeTitles = otherRecipeTitles
    }
}

public struct OverlayStep: Sendable, Hashable, Identifiable {
    public let id: String
    public let recipeId: String
    public let recipeTitle: String
    public let colorIndex: Int
    public let stepNumber: Int
    public let totalStepsInRecipe: Int
    public let phase: MulticookPhase
    public let text: String
    public let simplifiedSteps: [SimplifiedStep]?
    public let subInstructions: [String]?
    public let notes: String?
    public let temperature: Temperature?
    public let durations: [MulticookDetectedDuration]
    public let estimatedDurationSec: Int
    public let ingredientRefs: [OverlayStepIngredientRef]
    public let suggestedStartMinutes: Int

    public init(
        id: String,
        recipeId: String,
        recipeTitle: String,
        colorIndex: Int,
        stepNumber: Int,
        totalStepsInRecipe: Int,
        phase: MulticookPhase,
        text: String,
        simplifiedSteps: [SimplifiedStep]? = nil,
        subInstructions: [String]? = nil,
        notes: String? = nil,
        temperature: Temperature? = nil,
        durations: [MulticookDetectedDuration] = [],
        estimatedDurationSec: Int = 180,
        ingredientRefs: [OverlayStepIngredientRef] = [],
        suggestedStartMinutes: Int = 0
    ) {
        self.id = id
        self.recipeId = recipeId
        self.recipeTitle = recipeTitle
        self.colorIndex = colorIndex
        self.stepNumber = stepNumber
        self.totalStepsInRecipe = totalStepsInRecipe
        self.phase = phase
        self.text = text
        self.simplifiedSteps = simplifiedSteps
        self.subInstructions = subInstructions
        self.notes = notes
        self.temperature = temperature
        self.durations = durations
        self.estimatedDurationSec = estimatedDurationSec
        self.ingredientRefs = ingredientRefs
        self.suggestedStartMinutes = suggestedStartMinutes
    }
}

public struct LinkedSubRecipeSuggestion: Sendable, Hashable, Identifiable {
    public var id: String { "\(sourceRecipeId)->\(linkedRecipeId)" }
    public let sourceRecipeId: String
    public let sourceRecipeTitle: String
    public let ingredientName: String
    public let linkedRecipeId: String

    public init(sourceRecipeId: String, sourceRecipeTitle: String, ingredientName: String, linkedRecipeId: String) {
        self.sourceRecipeId = sourceRecipeId
        self.sourceRecipeTitle = sourceRecipeTitle
        self.ingredientName = ingredientName
        self.linkedRecipeId = linkedRecipeId
    }
}

public struct PreparedMulticookRecipe: Sendable, Hashable, Identifiable {
    public var id: String { recipe.id }
    public let entry: MulticookRecipeEntry
    public let recipe: Recipe

    public init(entry: MulticookRecipeEntry, recipe: Recipe) {
        self.entry = entry
        self.recipe = recipe
    }
}

public struct MulticookOverlayResult: Sendable, Hashable {
    public let preparedRecipes: [PreparedMulticookRecipe]
    public let ingredients: [OverlayIngredientGroup]
    public let sharedIngredientCount: Int
    public let equipment: [EquipmentRollupItem]
    public let totalBowlCount: Int
    public let conflicts: [ResourceConflict]
    public let timeline: [OverlayStep]
    public let totalEstimatedMinutes: Int
    public let linkedSuggestions: [LinkedSubRecipeSuggestion]
    public let fingerprint: String

    public init(
        preparedRecipes: [PreparedMulticookRecipe],
        ingredients: [OverlayIngredientGroup],
        sharedIngredientCount: Int,
        equipment: [EquipmentRollupItem],
        totalBowlCount: Int,
        conflicts: [ResourceConflict],
        timeline: [OverlayStep],
        totalEstimatedMinutes: Int,
        linkedSuggestions: [LinkedSubRecipeSuggestion],
        fingerprint: String
    ) {
        self.preparedRecipes = preparedRecipes
        self.ingredients = ingredients
        self.sharedIngredientCount = sharedIngredientCount
        self.equipment = equipment
        self.totalBowlCount = totalBowlCount
        self.conflicts = conflicts
        self.timeline = timeline
        self.totalEstimatedMinutes = totalEstimatedMinutes
        self.linkedSuggestions = linkedSuggestions
        self.fingerprint = fingerprint
    }
}

/// Pure, deterministic, offline-first Multicook overlay engine matching
/// `packages/domain/src/services/multicookEngine.ts`.
public enum MulticookEngine {
    public static let maxDurationSeconds = 72 * 3600

    private static let synonymMap: [String: String] = [
        "granulated sugar": "sugar",
        "white sugar": "sugar",
        "caster sugar": "sugar",
        "superfine sugar": "sugar",
        "kosher salt": "salt",
        "sea salt": "salt",
        "table salt": "salt",
        "fine sea salt": "salt",
        "extra virgin olive oil": "olive oil",
        "virgin olive oil": "olive oil",
        "black pepper": "pepper",
        "ground black pepper": "pepper",
        "cracked black pepper": "pepper",
        "all purpose flour": "all-purpose flour",
        "ap flour": "all-purpose flour",
    ]

    private static let wordCounts: [String: Int] = [
        "two": 2, "three": 3, "four": 4, "six": 6,
    ]

    private struct EquipmentSpec: Sendable {
        let key: String
        let name: String
        let category: EquipmentCategory
        let pattern: String
        let supportsSize: Bool
        let singleUnitContention: Bool
    }

    private static let equipmentCatalog: [EquipmentSpec] = [
        EquipmentSpec(
            key: "bowl", name: "Mixing bowl", category: .bowl,
            pattern: #"\b(?:(\d+|two|three|four)\s+)?(?:(extra[- ]?large|large|medium|small|tiny|heatproof|mixing|serving)\s+)?bowls?\b"#,
            supportsSize: true, singleUnitContention: false
        ),
        EquipmentSpec(
            key: "ramekin", name: "Ramekin", category: .bowl,
            pattern: #"\b(?:(\d+|two|three|four|six)\s+)?ramekins?\b"#,
            supportsSize: false, singleUnitContention: false
        ),
        EquipmentSpec(
            key: "sheet_pan", name: "Baking sheet / sheet pan", category: .bakeware,
            pattern: #"\b(?:(\d+|two|three)\s+)?(?:(rimmed|large|half|lined|parchment[- ]lined)\s+)?(?:baking\s+sheets?|sheet\s+pans?|cookie\s+sheets?)\b"#,
            supportsSize: true, singleUnitContention: false
        ),
        EquipmentSpec(
            key: "baking_dish", name: "Baking dish", category: .bakeware,
            pattern: #"\b(?:(\d+|two)\s+)?(?:(9\s*[x×]\s*13|8\s*[x×]\s*8|9\s*[x×]\s*9|large|medium|small|shallow|greased)\s+)?(?:baking\s+dish(?:es)?|casserole\s+dish(?:es)?|roasting\s+pans?)\b"#,
            supportsSize: true, singleUnitContention: false
        ),
        EquipmentSpec(
            key: "cake_pan", name: "Cake / loaf / muffin pan", category: .bakeware,
            pattern: #"\b(?:(\d+|two)\s+)?(?:(8-inch|9-inch|springform|bundt|loaf|muffin|tart|pie)\s+)?(?:pans?|tins?|dishes?)\b"#,
            supportsSize: true, singleUnitContention: false
        ),
        EquipmentSpec(
            key: "skillet", name: "Skillet / frying pan", category: .cookware,
            pattern: #"\b(?:(\d+|two)\s+)?(?:(large|medium|small|cast[- ]iron|nonstick|heavy|ovenproof)\s+)?(?:skillets?|frying\s+pans?|saut[eé]\s+pans?)\b"#,
            supportsSize: true, singleUnitContention: false
        ),
        EquipmentSpec(
            key: "saucepan", name: "Saucepan", category: .cookware,
            pattern: #"\b(?:(\d+|two)\s+)?(?:(large|medium|small|heavy)\s+)?saucepans?\b"#,
            supportsSize: true, singleUnitContention: false
        ),
        EquipmentSpec(
            key: "dutch_oven", name: "Dutch oven / large pot", category: .cookware,
            pattern: #"\b(?:(large|heavy)\s+)?(?:dutch\s+ovens?|stockpots?|soup\s+pots?)\b"#,
            supportsSize: false, singleUnitContention: true
        ),
        EquipmentSpec(
            key: "pot", name: "Pot", category: .cookware,
            pattern: #"\b(?:(large|medium|small)\s+)?pots?\b"#,
            supportsSize: true, singleUnitContention: false
        ),
        EquipmentSpec(
            key: "wok", name: "Wok", category: .cookware,
            pattern: #"\bwoks?\b"#,
            supportsSize: false, singleUnitContention: true
        ),
        EquipmentSpec(
            key: "oven", name: "Oven", category: .appliance,
            pattern: #"\b(?:preheat(?:\s+the)?\s+oven|in\s+the\s+oven|bake\b|roast\b|broil\b)"#,
            supportsSize: false, singleUnitContention: true
        ),
        EquipmentSpec(
            key: "stand_mixer", name: "Stand / hand mixer", category: .appliance,
            pattern: #"\b(?:stand\s+mixer|hand\s+mixer|electric\s+mixer)\b"#,
            supportsSize: false, singleUnitContention: true
        ),
        EquipmentSpec(
            key: "food_processor", name: "Food processor", category: .appliance,
            pattern: #"\bfood\s+processor\b"#,
            supportsSize: false, singleUnitContention: true
        ),
        EquipmentSpec(
            key: "blender", name: "Blender", category: .appliance,
            pattern: #"\b(?:immersion\s+)?blender\b"#,
            supportsSize: false, singleUnitContention: true
        ),
        EquipmentSpec(
            key: "whisk", name: "Whisk", category: .tool,
            pattern: #"\bwhisk\b"#,
            supportsSize: false, singleUnitContention: false
        ),
        EquipmentSpec(
            key: "colander", name: "Colander / strainer", category: .tool,
            pattern: #"\b(?:colander|fine[- ]mesh\s+strainer|sieve|strainer)\b"#,
            supportsSize: false, singleUnitContention: false
        ),
        EquipmentSpec(
            key: "thermometer", name: "Instant-read thermometer", category: .tool,
            pattern: #"\b(?:instant[- ]read\s+)?thermometer\b"#,
            supportsSize: false, singleUnitContention: false
        ),
    ]

    // MARK: - Canonical Ingredient Key

    public static func canonicalIngredientKey(_ rawName: String) -> String {
        let extracted = IngredientTermExtractor.extract(rawName)
        let candidate = extracted.normalized.isEmpty ? rawName.lowercased() : extracted.normalized
        let base = candidate
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        if let mapped = synonymMap[base] { return mapped }
        if base.hasSuffix("oes"), base.count > 4 {
            return String(base.dropLast(2))
        }
        if base.hasSuffix("s"), !base.hasSuffix("ss"), !base.hasSuffix("us"), base.count > 3 {
            return String(base.dropLast())
        }
        return base
    }

    private static func titleCaseFirst(_ s: String) -> String {
        guard let first = s.first else { return s }
        return first.uppercased() + s.dropFirst()
    }

    // MARK: - Duration & Temperature Parsing

    public static func formatDurationClock(_ seconds: Int) -> String {
        let s = max(0, seconds)
        let hrs = s / 3600
        let mins = (s % 3600) / 60
        let rem = s % 60
        if hrs > 0 { return mins > 0 ? "\(hrs)h \(mins)m" : "\(hrs)h" }
        if mins > 0 { return rem > 0 ? "\(mins)m \(rem)s" : "\(mins)m" }
        return "\(rem)s"
    }

    public static func parseStepDurations(_ text: String) -> [MulticookDetectedDuration] {
        let pattern = #"\b(\d+(?:\.\d+)?)\s*(?:(?:-|–|—|\bto\b)\s*(\d+(?:\.\d+)?)\s*)?(hours?|hrs?|hr|h|minutes?|mins?|min|seconds?|secs?|sec)\b"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else {
            return []
        }
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        var out: [MulticookDetectedDuration] = []
        var seen: Set<Int> = []
        for m in matches {
            guard m.range(at: 1).location != NSNotFound,
                  m.range(at: 3).location != NSNotFound,
                  let first = Double(ns.substring(with: m.range(at: 1)))
            else { continue }
            let second: Double
            if m.range(at: 2).location != NSNotFound, let parsed = Double(ns.substring(with: m.range(at: 2))) {
                second = parsed
            } else {
                second = first
            }
            let unitRaw = ns.substring(with: m.range(at: 3)).lowercased()
            let val = max(first, second)
            let mult: Double = unitRaw.hasPrefix("h") ? 3600 : (unitRaw.hasPrefix("s") ? 1 : 60)
            let secs = Int((val * mult).rounded())
            guard secs > 0, secs <= maxDurationSeconds, seen.insert(secs).inserted else { continue }
            out.append(MulticookDetectedDuration(label: formatDurationClock(secs), seconds: secs))
        }
        return out
    }

    public static func durations(for step: Instruction) -> [MulticookDetectedDuration] {
        var out: [MulticookDetectedDuration] = []
        var seen: Set<Int> = []
        for ss in step.simplifiedSteps ?? [] {
            if let dur = ss.durationSec, dur > 0, dur <= maxDurationSeconds, seen.insert(dur).inserted {
                out.append(MulticookDetectedDuration(label: formatDurationClock(dur), seconds: dur))
            }
        }
        if !out.isEmpty { return out }
        return parseStepDurations(step.text)
    }

    public static func extractTemperature(for step: Instruction) -> Temperature? {
        if let t = step.temperature { return t }
        for ss in step.simplifiedSteps ?? [] {
            if let t = ss.temperature { return t }
        }
        guard let regex = try? NSRegularExpression(
            pattern: #"\b(\d{3})\s*°?\s*(F|C|degrees?\s*[FC]|fahrenheit|celsius)\b"#,
            options: .caseInsensitive
        ) else { return nil }
        let ns = step.text as NSString
        guard let m = regex.firstMatch(in: step.text, range: NSRange(location: 0, length: ns.length)),
              m.range(at: 1).location != NSNotFound,
              m.range(at: 2).location != NSNotFound,
              let val = Double(ns.substring(with: m.range(at: 1)))
        else { return nil }
        let unitToken = ns.substring(with: m.range(at: 2)).uppercased()
        let unit: TemperatureUnit = unitToken.contains("C") ? .celsius : .fahrenheit
        return Temperature(value: val, unit: unit)
    }

    private static func toFahrenheit(_ t: Temperature) -> Int {
        switch t.unit {
        case .fahrenheit: Int(t.value.rounded())
        case .celsius: Int(((t.value * 9.0 / 5.0) + 32.0).rounded())
        }
    }

    // MARK: - Fingerprint

    private static func canonicalNum(_ n: Double) -> String {
        let rounded = (n * 10000.0).rounded() / 10000.0
        let normalized = rounded == 0 ? 0.0 : rounded
        var s = String(format: "%.4f", locale: Locale(identifier: "en_US_POSIX"), normalized)
        while s.contains("."), s.hasSuffix("0") {
            s.removeLast()
        }
        if s.hasSuffix(".") {
            s.removeLast()
        }
        return (s.isEmpty || s == "-0") ? "0" : s
    }

    private static func canonicalIngredientQuantity(_ ing: Ingredient) -> String {
        guard ing.isMeasured, let q = ing.quantity else {
            return "V:\((ing.description ?? "").trimmingCharacters(in: .whitespacesAndNewlines))"
        }
        switch q {
        case .exact(let amount, let unit):
            return "E:\(canonicalNum(amount)):\(unit.trimmingCharacters(in: .whitespacesAndNewlines))"
        case .fractional(let whole, let numerator, let denominator, let unit):
            return "F:\(whole):\(numerator)/\(denominator):\(unit.trimmingCharacters(in: .whitespacesAndNewlines))"
        case .range(let min, let max, let unit):
            return "R:\(canonicalNum(min))-\(canonicalNum(max)):\(unit.trimmingCharacters(in: .whitespacesAndNewlines))"
        }
    }

    private static func fnv1a64Hex(_ input: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        let prime: UInt64 = 0x100000001b3
        for byte in input.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* prime
        }
        return String(format: "%016llx", hash)
    }

    public static func fingerprint(
        entries: [MulticookRecipeEntry],
        recipesById: [String: Recipe]
    ) -> String {
        let canonical = entries.map { entry -> String in
            let header = "\(entry.recipeId)@\(canonicalNum(entry.scaleFactor)):\(entry.unitSystem?.rawValue ?? "")"
            guard let r = recipesById[entry.recipeId] else {
                return "\(header):MISSING"
            }
            let equip = (r.equipment ?? [])
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .joined(separator: ",")
            let ings = r.ingredients.map { ing in
                let name = ing.name.trimmingCharacters(in: .whitespacesAndNewlines)
                let prep = (ing.preparation ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let notes = (ing.notes ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                return "\(name)|\(canonicalIngredientQuantity(ing))|\(prep)|\(notes)"
            }.joined(separator: ";")
            let steps = r.instructions.map { s in
                let temp: String
                if let t = s.temperature {
                    temp = "\(canonicalNum(t.value))\(t.unit.rawValue)"
                } else {
                    temp = ""
                }
                let text = s.text.trimmingCharacters(in: .whitespacesAndNewlines)
                let notes = (s.notes ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                return "\(s.stepNumber)|\(text)|\(temp)|\(notes)"
            }.joined(separator: ";")
            let title = r.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let timeEst = (r.timeEstimate ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return "\(header)|\(title)|\(timeEst)|\(equip)|I:\(ings)|S:\(steps)"
        }.joined(separator: "\n---\n")
        return "v2:\(fnv1a64Hex(canonical))"
    }

    // MARK: - Main Overlay Builder

    public static func buildOverlay(
        entries: [MulticookRecipeEntry],
        recipesById: [String: Recipe],
        registry: ConversionRegistry = .standard
    ) -> MulticookOverlayResult {
        var preparedRecipes: [PreparedMulticookRecipe] = []
        for entry in entries {
            guard let raw = recipesById[entry.recipeId] else { continue }
            var working = raw
            if entry.scaleFactor != 1.0, let scaled = try? working.scaled(by: entry.scaleFactor) {
                working = scaled
            }
            if let unitSystem = entry.unitSystem {
                working = working.converted(to: unitSystem, using: registry)
            }
            preparedRecipes.append(PreparedMulticookRecipe(entry: entry, recipe: working))
        }

        // 1. Consolidate ingredients
        struct GroupAccum {
            let key: String
            let displayName: String
            var measuredQuantities: [Quantity] = []
            var hasVague = false
            var recipeIds: [String] = []
            var recipeIdSet: Set<String> = []
            var contributions: [OverlayIngredientContribution] = []
        }

        var groupsByKey: [String: GroupAccum] = [:]
        var ingredientKeyByPair: [String: String] = [:]

        for item in preparedRecipes {
            let entry = item.entry
            let recipe = item.recipe
            for ing in recipe.ingredients {
                let key = canonicalIngredientKey(ing.name)
                ingredientKeyByPair["\(recipe.id):\(ing.id)"] = key
                var acc = groupsByKey[key] ?? GroupAccum(
                    key: key,
                    displayName: titleCaseFirst(key.isEmpty ? ing.name : key)
                )
                if acc.recipeIdSet.insert(recipe.id).inserted {
                    acc.recipeIds.append(recipe.id)
                }
                let qtyText: String
                if ing.isMeasured, let q = ing.quantity {
                    acc.measuredQuantities.append(q)
                    qtyText = q.formatted
                } else {
                    acc.hasVague = true
                    let desc = ing.description?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    qtyText = desc.isEmpty ? "as needed" : desc
                }
                acc.contributions.append(OverlayIngredientContribution(
                    recipeId: recipe.id,
                    recipeTitle: recipe.title,
                    colorIndex: entry.colorIndex,
                    ingredientId: ing.id,
                    originalName: ing.name,
                    quantityText: qtyText,
                    preparation: ing.preparation,
                    notes: ing.notes
                ))
                groupsByKey[key] = acc
            }
        }

        let ingredients: [OverlayIngredientGroup] = groupsByKey.values.map { acc in
            let uniqueOriginals = Set(acc.contributions.map { $0.originalName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
            let preferredName: String
            if uniqueOriginals.count == 1, let first = acc.contributions.first {
                preferredName = titleCaseFirst(first.originalName.trimmingCharacters(in: .whitespacesAndNewlines))
            } else {
                preferredName = acc.displayName
            }
            let combined: String
            if !acc.measuredQuantities.isEmpty {
                let base = combineQuantities(acc.measuredQuantities, ingredientName: preferredName, registry: registry)
                combined = acc.hasVague ? "\(base) (+ as needed)" : base
            } else {
                combined = "as needed"
            }
            let batchHint = acc.recipeIds.count > 1 ? detectBatchPrepHint(acc.contributions) : nil
            return OverlayIngredientGroup(
                key: acc.key,
                displayName: preferredName,
                combinedQuantityText: combined,
                isShared: acc.recipeIds.count > 1,
                recipeIds: acc.recipeIds,
                contributions: acc.contributions,
                batchPrepHint: batchHint
            )
        }.sorted { a, b in
            if a.isShared != b.isShared { return a.isShared }
            if a.recipeIds.count != b.recipeIds.count { return a.recipeIds.count > b.recipeIds.count }
            return a.displayName.localizedCaseInsensitiveCompare(b.displayName) == .orderedAscending
        }

        let sharedGroupMap = Dictionary(uniqueKeysWithValues: ingredients.map { ($0.key, $0) })
        let titleById = Dictionary(uniqueKeysWithValues: preparedRecipes.map { ($0.recipe.id, $0.recipe.title) })

        // 2. Equipment & resource rollup
        let (equipment, totalBowlCount, conflicts) = extractEquipmentRollup(prepared: preparedRecipes)

        // 3. Linked sub-recipe suggestions
        let selectedIds = Set(entries.map(\.recipeId))
        var seenLinked: Set<String> = []
        var linkedSuggestions: [LinkedSubRecipeSuggestion] = []
        for item in preparedRecipes {
            let recipe = item.recipe
            for ing in recipe.ingredients {
                if let linked = ing.linkedRecipeId, !selectedIds.contains(linked), seenLinked.insert(linked).inserted {
                    linkedSuggestions.append(LinkedSubRecipeSuggestion(
                        sourceRecipeId: recipe.id,
                        sourceRecipeTitle: recipe.title,
                        ingredientName: ing.name,
                        linkedRecipeId: linked
                    ))
                }
            }
        }

        // 4. Timeline overlay using dependency-preserving frontier scheduling.
        struct RecipeStepNode {
            let step: OverlayStep
            let remainingDurationSec: Int
            let recipeOrder: Int
        }

        var recipeQueues: [[RecipeStepNode]] = []
        for (recipeOrder, item) in preparedRecipes.enumerated() {
            let entry = item.entry
            let recipe = item.recipe
            let ingById = Dictionary(recipe.ingredients.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let total = recipe.instructions.count
            var baseSteps: [OverlayStep] = []
            for (idx, step) in recipe.instructions.enumerated() {
                let durs = durations(for: step)
                let maxDur = durs.map(\.seconds).max() ?? 0
                let estDur = maxDur > 0 ? maxDur : 180
                let phase = classifyPhase(step: step, index: idx, total: total, maxDurationSec: maxDur)
                let temp = extractTemperature(for: step)

                var refs: [OverlayStepIngredientRef] = []
                for ref in step.ingredientRefs {
                    guard let ing = ingById[ref.ingredientId] else { continue }
                    let sharedKey = ingredientKeyByPair["\(recipe.id):\(ing.id)"] ?? canonicalIngredientKey(ing.name)
                    let group = sharedGroupMap[sharedKey]
                    let otherTitles = (group?.recipeIds ?? [])
                        .filter { $0 != recipe.id }
                        .map { titleById[$0] ?? "Other recipe" }
                    let effectiveQty: Quantity?
                    if let refQty = ref.quantity {
                        effectiveQty = entry.scaleFactor != 1.0 ? ((try? refQty.scaled(by: entry.scaleFactor)) ?? refQty) : refQty
                    } else {
                        effectiveQty = ing.isMeasured ? ing.quantity : nil
                    }
                    refs.append(OverlayStepIngredientRef(
                        ingredientId: ing.id,
                        name: ing.name,
                        quantityText: effectiveQty?.formatted,
                        sharedKey: sharedKey,
                        isShared: !otherTitles.isEmpty,
                        otherRecipeTitles: otherTitles
                    ))
                }

                baseSteps.append(OverlayStep(
                    id: "\(recipe.id):\(step.id)",
                    recipeId: recipe.id,
                    recipeTitle: recipe.title,
                    colorIndex: entry.colorIndex,
                    stepNumber: step.stepNumber,
                    totalStepsInRecipe: total,
                    phase: phase,
                    text: step.text,
                    simplifiedSteps: step.simplifiedSteps,
                    subInstructions: step.subInstructions,
                    notes: step.notes,
                    temperature: temp,
                    durations: durs,
                    estimatedDurationSec: estDur,
                    ingredientRefs: refs,
                    suggestedStartMinutes: 0
                ))
            }

            var suffixDurs = Array(repeating: 0, count: baseSteps.count)
            var running = 0
            for i in stride(from: baseSteps.count - 1, through: 0, by: -1) {
                running += baseSteps[i].estimatedDurationSec
                suffixDurs[i] = running
            }

            let nodes = baseSteps.enumerated().map { idx, step in
                RecipeStepNode(
                    step: step,
                    remainingDurationSec: suffixDurs[idx],
                    recipeOrder: recipeOrder
                )
            }
            recipeQueues.append(nodes)
        }

        func precedes(_ a: RecipeStepNode, _ b: RecipeStepNode) -> Bool {
            if a.step.phase.sortOrder != b.step.phase.sortOrder {
                return a.step.phase.sortOrder < b.step.phase.sortOrder
            }
            if a.step.phase == .preheatAndPrep {
                let aPre = matchesRegex(a.step.text, pattern: #"\bpreheat\b"#) ? 0 : 1
                let bPre = matchesRegex(b.step.text, pattern: #"\bpreheat\b"#) ? 0 : 1
                if aPre != bPre { return aPre < bPre }
            }
            if a.step.phase == .longCook, a.step.estimatedDurationSec != b.step.estimatedDurationSec {
                return a.step.estimatedDurationSec > b.step.estimatedDurationSec
            }
            if a.remainingDurationSec != b.remainingDurationSec {
                return a.remainingDurationSec > b.remainingDurationSec
            }
            return a.recipeOrder < b.recipeOrder
        }

        var cursors = Array(repeating: 0, count: recipeQueues.count)
        var scheduledSteps: [OverlayStep] = []

        while true {
            var bestQueueIdx: Int?
            var bestNode: RecipeStepNode?
            for q in recipeQueues.indices {
                let idx = cursors[q]
                guard idx < recipeQueues[q].count else { continue }
                let candidate = recipeQueues[q][idx]
                if let currentBest = bestNode {
                    if precedes(candidate, currentBest) {
                        bestNode = candidate
                        bestQueueIdx = q
                    }
                } else {
                    bestNode = candidate
                    bestQueueIdx = q
                }
            }
            guard let chosenIdx = bestQueueIdx, let chosen = bestNode else { break }
            scheduledSteps.append(chosen.step)
            cursors[chosenIdx] += 1
        }

        var cursorSec = 0
        var longestParallelEndSec = 0
        let timeline: [OverlayStep] = scheduledSteps.map { s in
            let startMin = Int((Double(cursorSec) / 60.0).rounded())
            if s.phase == .longCook {
                longestParallelEndSec = max(longestParallelEndSec, cursorSec + s.estimatedDurationSec)
                cursorSec += 120
            } else {
                cursorSec += min(s.estimatedDurationSec, 10 * 60)
            }
            return OverlayStep(
                id: s.id,
                recipeId: s.recipeId,
                recipeTitle: s.recipeTitle,
                colorIndex: s.colorIndex,
                stepNumber: s.stepNumber,
                totalStepsInRecipe: s.totalStepsInRecipe,
                phase: s.phase,
                text: s.text,
                simplifiedSteps: s.simplifiedSteps,
                subInstructions: s.subInstructions,
                notes: s.notes,
                temperature: s.temperature,
                durations: s.durations,
                estimatedDurationSec: s.estimatedDurationSec,
                ingredientRefs: s.ingredientRefs,
                suggestedStartMinutes: startMin
            )
        }

        let totalEstimatedMinutes = max(1, Int((Double(max(cursorSec, longestParallelEndSec)) / 60.0).rounded()))

        return MulticookOverlayResult(
            preparedRecipes: preparedRecipes,
            ingredients: ingredients,
            sharedIngredientCount: ingredients.filter(\.isShared).count,
            equipment: equipment,
            totalBowlCount: totalBowlCount,
            conflicts: conflicts,
            timeline: timeline,
            totalEstimatedMinutes: totalEstimatedMinutes,
            linkedSuggestions: linkedSuggestions,
            fingerprint: fingerprint(entries: entries, recipesById: recipesById)
        )
    }

    // MARK: - Helpers

    private static func preferredDisplayUnit(dimension: UnitDimension, totalInBase: Double, baseUnit: String) -> (Double, String) {
        switch dimension {
        case .volume:
            if baseUnit == "teaspoon" {
                if totalInBase >= 48 { return (totalInBase / 48.0, "cup") }
                if totalInBase >= 3 { return (totalInBase / 3.0, "tablespoon") }
                return (totalInBase, "teaspoon")
            }
            if baseUnit == "milliliter" {
                if totalInBase >= 1000 { return (totalInBase / 1000.0, "liter") }
                return (totalInBase, "milliliter")
            }
        case .weight:
            if baseUnit == "gram" {
                if totalInBase >= 1000 { return (totalInBase / 1000.0, "kilogram") }
                return (totalInBase, "gram")
            }
            if baseUnit == "ounce" {
                if totalInBase >= 16 { return (totalInBase / 16.0, "pound") }
                return (totalInBase, "ounce")
            }
        case .count, .taste:
            break
        }
        return (totalInBase, baseUnit)
    }

    private static func combineQuantities(
        _ quantities: [Quantity],
        ingredientName: String,
        registry: ConversionRegistry
    ) -> String {
        guard !quantities.isEmpty else { return "as needed" }
        if quantities.count == 1 { return quantities[0].formatted }

        struct Bucket {
            var unit: String
            let dimension: UnitDimension?
            var amount: Double
        }

        var buckets: [Bucket] = []
        for q in quantities {
            let canon = Units.canonicalName(q.unit)
            let def = Units.byCanonicalName(canon) ?? Units.find(canon)
            let dim = def?.dimension
            let val = q.numericValue

            var merged = false
            for i in buckets.indices {
                if buckets[i].unit == canon {
                    buckets[i].amount += val
                    merged = true
                    break
                }
                if let dim, buckets[i].dimension == dim {
                    if let f = registry.findFactor(from: canon, to: buckets[i].unit, ingredientName: ingredientName) {
                        buckets[i].amount += val * f
                        merged = true
                        break
                    }
                    if let rev = registry.findFactor(from: buckets[i].unit, to: canon, ingredientName: ingredientName) {
                        buckets[i].amount = buckets[i].amount * rev + val
                        buckets[i].unit = canon
                        merged = true
                        break
                    }
                }
            }
            if !merged {
                buckets.append(Bucket(unit: canon, dimension: dim, amount: val))
            }
        }

        return buckets.map { b in
            if let dim = b.dimension, let def = Units.byCanonicalName(b.unit) {
                if dim == .volume && def.system == .imperial {
                    let toTsp = b.unit == "teaspoon" ? 1.0 : registry.findFactor(from: b.unit, to: "teaspoon", ingredientName: ingredientName)
                    if let toTsp {
                        let (amt, u) = preferredDisplayUnit(dimension: .volume, totalInBase: b.amount * toTsp, baseUnit: "teaspoon")
                        return Quantity.exact(amount: (amt * 100).rounded() / 100, unit: u).formatted
                    }
                } else if dim == .volume && def.system == .metric {
                    let toMl = b.unit == "milliliter" ? 1.0 : registry.findFactor(from: b.unit, to: "milliliter", ingredientName: ingredientName)
                    if let toMl {
                        let (amt, u) = preferredDisplayUnit(dimension: .volume, totalInBase: b.amount * toMl, baseUnit: "milliliter")
                        return Quantity.exact(amount: (amt * 100).rounded() / 100, unit: u).formatted
                    }
                } else if dim == .weight && def.system == .metric {
                    let toG = b.unit == "gram" ? 1.0 : registry.findFactor(from: b.unit, to: "gram", ingredientName: ingredientName)
                    if let toG {
                        let (amt, u) = preferredDisplayUnit(dimension: .weight, totalInBase: b.amount * toG, baseUnit: "gram")
                        return Quantity.exact(amount: (amt * 100).rounded() / 100, unit: u).formatted
                    }
                } else if dim == .weight && def.system == .imperial {
                    let toOz = b.unit == "ounce" ? 1.0 : registry.findFactor(from: b.unit, to: "ounce", ingredientName: ingredientName)
                    if let toOz {
                        let (amt, u) = preferredDisplayUnit(dimension: .weight, totalInBase: b.amount * toOz, baseUnit: "ounce")
                        return Quantity.exact(amount: (amt * 100).rounded() / 100, unit: u).formatted
                    }
                }
            }
            return Quantity.exact(amount: (b.amount * 100).rounded() / 100, unit: b.unit).formatted
        }.joined(separator: " + ")
    }

    private static func detectBatchPrepHint(_ contributions: [OverlayIngredientContribution]) -> String? {
        var byPrep: [String: [String]] = [:]
        var byPrepSet: [String: Set<String>] = [:]
        for c in contributions {
            guard let prep = c.preparation?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  !prep.isEmpty
            else { continue }
            var set = byPrepSet[prep] ?? []
            if set.insert(c.recipeTitle).inserted {
                byPrepSet[prep] = set
                byPrep[prep, default: []].append(c.recipeTitle)
            }
        }
        for (prep, titles) in byPrep where titles.count >= 2 {
            return "Prep together (\(prep)): \(titles.joined(separator: " + "))"
        }
        return nil
    }

    private static func parseExplicitCount(_ token: String?) -> Int {
        guard let token, !token.isEmpty else { return 1 }
        let lower = token.lowercased()
        if let mapped = wordCounts[lower] { return mapped }
        if let n = Int(lower), (1...12).contains(n) { return n }
        return 1
    }

    private static func normalizeSizeLabel(_ raw: String?) -> String {
        guard let raw, !raw.isEmpty else { return "standard" }
        let lower = raw.lowercased().components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
        if lower.contains("extra") || lower == "xl" { return "extra-large" }
        if lower.contains("large") { return "large" }
        if lower.contains("medium") { return "medium" }
        if lower.contains("small") || lower.contains("tiny") { return "small" }
        return lower
    }

    private static func extractEquipmentRollup(
        prepared: [PreparedMulticookRecipe]
    ) -> ([EquipmentRollupItem], Int, [ResourceConflict]) {
        struct RecipeUse {
            var sizeCounts: [String: Int] = [:]
            var minCount: Int = 0
        }
        struct Entry {
            let key: String
            let name: String
            let category: EquipmentCategory
            let singleUnitContention: Bool
            var perRecipe: [String: RecipeUse] = [:]
            var recipeOrder: [String] = []
        }

        var byKey: [String: Entry] = [:]

        func record(key: String, name: String, category: EquipmentCategory, singleContention: Bool, recipeId: String, size: String, count: Int) {
            var entry = byKey[key] ?? Entry(key: key, name: name, category: category, singleUnitContention: singleContention)
            if entry.perRecipe[recipeId] == nil {
                entry.recipeOrder.append(recipeId)
            }
            var use = entry.perRecipe[recipeId] ?? RecipeUse()
            use.sizeCounts[size] = max(use.sizeCounts[size] ?? 0, count)
            let distinctSum = use.sizeCounts.reduce(0) { acc, pair in
                if pair.key == "standard" && use.sizeCounts.count > 1 { return acc }
                return acc + pair.value
            }
            use.minCount = max(use.minCount, count, distinctSum)
            entry.perRecipe[recipeId] = use
            byKey[key] = entry
        }

        for item in prepared {
            let recipe = item.recipe
            var parts: [String] = []
            if let eq = recipe.equipment { parts.append(contentsOf: eq) }
            for step in recipe.instructions {
                parts.append(step.text)
                for ss in step.simplifiedSteps ?? [] { parts.append(ss.text) }
            }
            let corpus = parts.joined(separator: "\n")
            let ns = corpus as NSString

            for spec in equipmentCatalog {
                guard let regex = try? NSRegularExpression(pattern: spec.pattern, options: .caseInsensitive) else { continue }
                let matches = regex.matches(in: corpus, range: NSRange(location: 0, length: ns.length))
                for m in matches {
                    let countStr = (m.numberOfRanges > 1 && m.range(at: 1).location != NSNotFound) ? ns.substring(with: m.range(at: 1)) : nil
                    let sizeStr = (spec.supportsSize && m.numberOfRanges > 2 && m.range(at: 2).location != NSNotFound) ? ns.substring(with: m.range(at: 2)) : nil
                    record(
                        key: spec.key,
                        name: spec.name,
                        category: spec.category,
                        singleContention: spec.singleUnitContention,
                        recipeId: recipe.id,
                        size: spec.supportsSize ? normalizeSizeLabel(sizeStr) : "standard",
                        count: parseExplicitCount(countStr)
                    )
                }
            }

            for rawItem in recipe.equipment ?? [] {
                let cleaned = rawItem.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cleaned.isEmpty else { continue }
                let matched = equipmentCatalog.contains { spec in
                    matchesRegex(cleaned, pattern: spec.pattern)
                }
                if !matched {
                    record(
                        key: "custom:\(cleaned.lowercased())",
                        name: titleCaseFirst(cleaned),
                        category: .tool,
                        singleContention: false,
                        recipeId: recipe.id,
                        size: "standard",
                        count: 1
                    )
                }
            }
        }

        let titleById = Dictionary(uniqueKeysWithValues: prepared.map { ($0.recipe.id, $0.recipe.title) })
        var equipment: [EquipmentRollupItem] = []
        var totalBowlCount = 0
        var conflicts: [ResourceConflict] = []

        for entry in byKey.values {
            let recipeIds = entry.recipeOrder
            var sizeAccum: [String: (count: Int, recipeIds: [String], set: Set<String>)] = [:]
            var recommendedCount = 0

            for rid in recipeIds {
                guard let use = entry.perRecipe[rid] else { continue }
                let named = use.sizeCounts.filter { $0.key != "standard" }
                let pairs = named.isEmpty ? use.sizeCounts : named
                for (sz, c) in pairs {
                    var cur = sizeAccum[sz] ?? (0, [], [])
                    if entry.category == .bowl || entry.category == .cookware || entry.category == .bakeware {
                        cur.count += c
                    } else {
                        cur.count = max(cur.count, c)
                    }
                    if cur.set.insert(rid).inserted { cur.recipeIds.append(rid) }
                    sizeAccum[sz] = cur
                }
                if entry.category == .bowl || entry.category == .cookware || entry.category == .bakeware {
                    recommendedCount += max(1, use.minCount)
                } else {
                    recommendedCount = max(recommendedCount, use.minCount, 1)
                }
            }

            let sizeBreakdown: [EquipmentSizeBreakdown] = sizeAccum
                .filter { $0.key != "standard" }
                .map { EquipmentSizeBreakdown(size: $0.key, count: $0.value.count, recipeIds: $0.value.recipeIds) }
                .sorted { a, b in
                    if a.count != b.count { return a.count > b.count }
                    return a.size < b.size
                }

            if entry.key == "bowl" {
                totalBowlCount += recommendedCount
            }

            let notes: String?
            if entry.key == "bowl", recommendedCount > 1 {
                let sizesText = sizeBreakdown.isEmpty ? "" : " (\(sizeBreakdown.map { "\($0.count) \($0.size)" }.joined(separator: ", ")))"
                notes = "Pull out \(recommendedCount) bowls upfront\(sizesText)"
            } else {
                notes = nil
            }

            equipment.append(EquipmentRollupItem(
                key: entry.key,
                name: entry.name,
                category: entry.category,
                recommendedCount: recommendedCount,
                sizeBreakdown: sizeBreakdown,
                recipeIds: recipeIds,
                isShared: recipeIds.count > 1,
                notes: notes
            ))

            if entry.singleUnitContention, entry.key != "oven", recipeIds.count > 1 {
                let names = recipeIds.map { titleById[$0] ?? "Recipe" }.joined(separator: " and ")
                conflicts.append(ResourceConflict(
                    id: "appliance:\(entry.key)",
                    kind: .sharedAppliance,
                    severity: .warning,
                    title: "Shared \(entry.name.lowercased())",
                    detail: "\(names) both use a \(entry.name.lowercased()). Plan to sequence or wash between uses.",
                    recipeIds: recipeIds
                ))
            }
        }

        equipment.sort { a, b in
            if a.category.sortRank != b.category.sortRank { return a.category.sortRank < b.category.sortRank }
            if a.isShared != b.isShared { return a.isShared }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }

        // Oven temperature coordination
        var ovenTempsByRecipe: [(rid: String, title: String, tempF: Int)] = []
        for item in prepared {
            let recipe = item.recipe
            var temps: Set<Int> = []
            for step in recipe.instructions {
                guard let t = extractTemperature(for: step) else { continue }
                let f = toFahrenheit(t)
                if (200...550).contains(f) { temps.insert(f) }
            }
            if let primary = temps.min() {
                ovenTempsByRecipe.append((recipe.id, recipe.title, primary))
            }
        }

        if ovenTempsByRecipe.count >= 2 {
            let distinct = Array(Set(ovenTempsByRecipe.map(\.tempF))).sorted()
            let rids = ovenTempsByRecipe.map(\.rid)
            if distinct.count == 1, let temp = distinct.first {
                conflicts.insert(ResourceConflict(
                    id: "oven:match",
                    kind: .ovenMatch,
                    severity: .info,
                    title: "Shared oven at \(temp)°F",
                    detail: "\(ovenTempsByRecipe.map(\.title).joined(separator: " and ")) both bake at \(temp)°F — they can share the oven.",
                    recipeIds: rids,
                    temperaturesF: distinct
                ), at: 0)
            } else if let lo = distinct.first, let hi = distinct.last {
                let spread = hi - lo
                let summary = ovenTempsByRecipe.map { "\($0.title): \($0.tempF)°F" }.joined(separator: " · ")
                let advice = spread <= 25
                    ? "Within 25°F — you can likely split the difference and check early."
                    : "Start the higher-temp or longer dish first, or plan to bake sequentially."
                conflicts.insert(ResourceConflict(
                    id: "oven:conflict",
                    kind: .ovenTempConflict,
                    severity: .warning,
                    title: "Oven temperature conflict (\(distinct.map { "\($0)°F" }.joined(separator: " vs ")))",
                    detail: "\(summary). \(advice)",
                    recipeIds: rids,
                    temperaturesF: distinct
                ), at: 0)
            }
        }

        return (equipment, totalBowlCount, conflicts)
    }

    private static func matchesRegex(_ text: String, pattern: String) -> Bool {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else {
            return false
        }
        let ns = text as NSString
        return regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) != nil
    }

    private static func classifyPhase(step: Instruction, index: Int, total: Int, maxDurationSec: Int) -> MulticookPhase {
        let text = step.text
        if index == 0 && matchesRegex(text, pattern: #"\bpreheat\b"#) {
            return .preheatAndPrep
        }
        let finishPattern = #"\b(garnish|serve|plate|sprinkle\s+(?:with|on\s+top)|drizzle|slice\s+and\s+serve|let\s+(?:it\s+)?rest|cool\s+completely|cool\s+on\s+a\s+wire|transfer\s+to\s+(?:a\s+)?serving|top\s+with|enjoy)\b"#
        if index == total - 1 && matchesRegex(text, pattern: finishPattern) && maxDurationSec < 15 * 60 {
            return .finishAndServe
        }
        let longPassivePattern = #"\b(bake|roast|simmer|braise|slow\s+cook|chill|refrigerate|freeze|rise|proof|steep|marinate|rest)\b"#
        if maxDurationSec >= 15 * 60 && matchesRegex(text, pattern: longPassivePattern) {
            return .longCook
        }
        let prepPattern = #"\b(preheat|grease|line\s+(?:a|the)|parchment|chop|dice|mince|slice|grate|shred|peel|trim|whisk|mix\s+together|combine\s+(?:the\s+)?dry|sift|measure|wash|rinse|pat\s+dry|season|marinate|soak|bring\s+to\s+room)\b"#
        if index <= total / 3 && matchesRegex(text, pattern: prepPattern) && maxDurationSec < 15 * 60 {
            return .preheatAndPrep
        }
        if maxDurationSec >= 20 * 60 {
            return .longCook
        }
        if index == total - 1 && total > 2 && maxDurationSec <= 5 * 60 {
            return .finishAndServe
        }
        return .activeCook
    }

    /// JSON payload sent to `multicook_plan_start` (`import-worker`).
    public static func buildAIPayloadData(
        session: MulticookSession,
        overlay: MulticookOverlayResult
    ) throws -> Data {
        struct SharedContrib: Encodable {
            let recipeId: String
            let recipeTitle: String
            let quantity: String
            let preparation: String?
        }
        struct SharedSummary: Encodable {
            let name: String
            let combinedQuantity: String
            let contributions: [SharedContrib]
        }
        struct EquipSize: Encodable {
            let size: String
            let count: Int
            let recipeIds: [String]
        }
        struct EquipSummary: Encodable {
            let name: String
            let category: String
            let recommendedCount: Int
            let sizes: [EquipSize]
            let recipeIds: [String]
        }
        struct ConflictSummary: Encodable {
            let kind: String
            let title: String
            let detail: String
        }
        struct IngPayload: Encodable {
            let name: String
            let quantity: String
            let preparation: String?
        }
        struct StepPayload: Encodable {
            let stepNumber: Int
            let text: String
            let temperature: Temperature?
            let notes: String?
        }
        struct RecipePayload: Encodable {
            let id: String
            let title: String
            let scaleFactor: Double
            let timeEstimate: String?
            let equipment: [String]
            let ingredients: [IngPayload]
            let instructions: [StepPayload]
        }
        struct RootPayload: Encodable {
            let title: String
            let targetServeTime: String?
            let notes: String?
            let sharedIngredientsSummary: [SharedSummary]
            let detectedEquipment: [EquipSummary]
            let detectedConflicts: [ConflictSummary]
            let recipes: [RecipePayload]
        }

        let payload = RootPayload(
            title: session.title,
            targetServeTime: session.targetServeTime,
            notes: session.notes,
            sharedIngredientsSummary: overlay.ingredients.filter(\.isShared).map { g in
                SharedSummary(
                    name: g.displayName,
                    combinedQuantity: g.combinedQuantityText,
                    contributions: g.contributions.map {
                        SharedContrib(recipeId: $0.recipeId, recipeTitle: $0.recipeTitle, quantity: $0.quantityText, preparation: $0.preparation)
                    }
                )
            },
            detectedEquipment: overlay.equipment.map { e in
                EquipSummary(
                    name: e.name,
                    category: e.category.rawValue,
                    recommendedCount: e.recommendedCount,
                    sizes: e.sizeBreakdown.map { EquipSize(size: $0.size, count: $0.count, recipeIds: $0.recipeIds) },
                    recipeIds: e.recipeIds
                )
            },
            detectedConflicts: overlay.conflicts.map { c in
                ConflictSummary(kind: c.kind.rawValue, title: c.title, detail: c.detail)
            },
            recipes: overlay.preparedRecipes.map { item in
                RecipePayload(
                    id: item.recipe.id,
                    title: item.recipe.title,
                    scaleFactor: item.entry.scaleFactor,
                    timeEstimate: item.recipe.timeEstimate,
                    equipment: item.recipe.equipment ?? [],
                    ingredients: item.recipe.ingredients.map { ing in
                        IngPayload(
                            name: ing.name,
                            quantity: ing.isMeasured ? (ing.quantity?.formatted ?? "as needed") : (ing.description ?? "as needed"),
                            preparation: ing.preparation
                        )
                    },
                    instructions: item.recipe.instructions.map { s in
                        StepPayload(stepNumber: s.stepNumber, text: s.text, temperature: s.temperature, notes: s.notes)
                    }
                )
            }
        )
        return try JSONEncoder().encode(payload)
    }
}
