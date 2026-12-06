import Foundation

public struct IngredientTerms: Sendable, Hashable {
    public let normalized: String
    public let compound: Bool
    public let terms: [String]
    public let core: [String]
    public let modifiers: [String]

    public init(normalized: String, compound: Bool, terms: [String], core: [String], modifiers: [String]) {
        self.normalized = normalized
        self.compound = compound
        self.terms = terms
        self.core = core
        self.modifiers = modifiers
    }
}

/// Ingredient term normalization for USDA / local essentials food matching.
public enum IngredientTermExtractor {
    private static let prepWords: Set<String> = [
        "minced", "chopped", "diced", "grated", "shredded", "sliced", "sifted",
        "melted", "softened", "drained", "rinsed", "beaten", "peeled", "trimmed",
        "halved", "quartered", "crushed", "seeded", "cored", "cubed", "mashed",
        "crumbled", "cracked", "separated", "divided", "packed", "rolled", "cut",
        "into", "inch", "inches", "cm", "removed", "discarded", "reserved",
        "finely", "coarsely", "roughly", "thinly", "freshly", "lightly", "well",
        "fine", "coarse", "room", "temperature", "plus", "more", "for", "serving",
        "garnish", "optional", "preferably", "about", "approx", "approximately",
        "cooled", "warmed", "chilled", "thawed", "toasted", "roasted", "blanched",
    ]

    private static let containerAndSizeWords: Set<String> = [
        "small", "medium", "large", "extra", "big", "little", "jumbo",
        "clove", "cloves", "sprig", "sprigs", "stalk", "stalks", "head", "heads",
        "bunch", "bunches", "can", "cans", "jar", "jars", "package", "packages",
        "pkg", "bag", "bags", "box", "boxes", "piece", "pieces", "slice", "slices",
        "strip", "strips", "leaf", "leaves", "rib", "ribs", "ear", "ears",
        "pinch", "dash", "handful", "taste", "needed",
    ]

    private static let nutritionModifiers: Set<String> = [
        "whole", "skim", "nonfat", "lowfat", "low", "fat", "reduced", "full",
        "raw", "cooked", "dried", "canned", "frozen", "fresh", "unsalted", "salted",
        "unsweetened", "sweetened", "all", "purpose", "wheat", "white", "brown",
        "dark", "light", "heavy", "virgin", "extra", "lean", "boneless", "skinless",
    ]

    public static func extract(_ raw: String) -> IngredientTerms {
        // Strip parentheticals
        var cleaned = raw.replacingOccurrences(of: #"\([^)]*\)"#, with: " ", options: .regularExpression)
        // Drop "or other ..." alternatives
        cleaned = cleaned.replacingOccurrences(of: #"\bor\s+other\b.*$"#, with: "", options: [.regularExpression, .caseInsensitive])

        // Detect simple compound ("salt and pepper")
        let lowerRaw = cleaned.lowercased()
        let compound = lowerRaw.contains(" and ")
            && !lowerRaw.contains("melted and")
            && !lowerRaw.contains("peeled and")
            && !lowerRaw.contains("cored and")
            && !lowerRaw.contains("seeded and")
            && !lowerRaw.contains("halved and")

        // Keep comma segments that contain non-prep tokens
        let segments = cleaned.components(separatedBy: ",")
        var keptTokens: [String] = []
        for (idx, seg) in segments.enumerated() {
            let tokens = NutritionMath.tokenizeIngredient(seg)
            let meaningful = tokens.filter { !prepWords.contains($0) && !containerAndSizeWords.contains($0) || nutritionModifiers.contains($0) }
            if idx == 0 || !meaningful.isEmpty {
                keptTokens.append(contentsOf: meaningful)
            }
        }

        // Deduplicate preserving order
        var seen: Set<String> = []
        var terms: [String] = []
        for t in keptTokens where t.count > 1 || t == "a" {
            if seen.insert(t).inserted {
                terms.append(t)
            }
        }

        let mods = terms.filter { nutritionModifiers.contains($0) }
        let nonMods = terms.filter { !nutritionModifiers.contains($0) }
        let core = nonMods.isEmpty ? terms : [nonMods.last!]

        return IngredientTerms(
            normalized: terms.joined(separator: " "),
            compound: compound,
            terms: terms,
            core: core,
            modifiers: mods
        )
    }
}
