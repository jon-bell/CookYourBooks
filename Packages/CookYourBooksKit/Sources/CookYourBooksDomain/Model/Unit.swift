import Foundation

public enum UnitSystem: String, Sendable, Codable, CaseIterable, Hashable {
    case metric = "METRIC"
    case imperial = "IMPERIAL"
    case whole = "WHOLE"
    case special = "SPECIAL"
}

public enum UnitDimension: String, Sendable, Codable, CaseIterable, Hashable {
    case volume = "VOLUME"
    case weight = "WEIGHT"
    case count = "COUNT"
    case taste = "TASTE"
}

public struct UnitDef: Sendable, Codable, Hashable {
    public let name: String
    public let abbreviations: [String]
    public let system: UnitSystem
    public let dimension: UnitDimension

    public init(name: String, abbreviations: [String], system: UnitSystem, dimension: UnitDimension) {
        self.name = name
        self.abbreviations = abbreviations
        self.system = system
        self.dimension = dimension
    }
}

/// Canonical unit catalog matching `@cookyourbooks/domain/model/unit.ts`.
public enum Units {
    // Volume — metric
    public static let milliliter = UnitDef(name: "milliliter", abbreviations: ["ml", "mL"], system: .metric, dimension: .volume)
    public static let liter = UnitDef(name: "liter", abbreviations: ["l", "L"], system: .metric, dimension: .volume)
    // Volume — imperial / US
    public static let teaspoon = UnitDef(name: "teaspoon", abbreviations: ["tsp", "t"], system: .imperial, dimension: .volume)
    public static let tablespoon = UnitDef(name: "tablespoon", abbreviations: ["tbsp", "T", "tbs"], system: .imperial, dimension: .volume)
    public static let cup = UnitDef(name: "cup", abbreviations: ["c"], system: .imperial, dimension: .volume)
    public static let fluidOunce = UnitDef(name: "fluid ounce", abbreviations: ["fl oz", "floz"], system: .imperial, dimension: .volume)
    public static let pint = UnitDef(name: "pint", abbreviations: ["pt"], system: .imperial, dimension: .volume)
    public static let quart = UnitDef(name: "quart", abbreviations: ["qt"], system: .imperial, dimension: .volume)
    public static let gallon = UnitDef(name: "gallon", abbreviations: ["gal"], system: .imperial, dimension: .volume)
    // Weight — metric
    public static let gram = UnitDef(name: "gram", abbreviations: ["g"], system: .metric, dimension: .weight)
    public static let kilogram = UnitDef(name: "kilogram", abbreviations: ["kg"], system: .metric, dimension: .weight)
    // Weight — imperial
    public static let ounce = UnitDef(name: "ounce", abbreviations: ["oz"], system: .imperial, dimension: .weight)
    public static let pound = UnitDef(name: "pound", abbreviations: ["lb", "lbs"], system: .imperial, dimension: .weight)
    // Count
    public static let piece = UnitDef(name: "piece", abbreviations: ["pc", "pcs"], system: .whole, dimension: .count)
    public static let clove = UnitDef(name: "clove", abbreviations: [], system: .whole, dimension: .count)
    public static let bunch = UnitDef(name: "bunch", abbreviations: [], system: .whole, dimension: .count)
    public static let people = UnitDef(name: "people", abbreviations: [], system: .whole, dimension: .count)
    // Taste
    public static let pinch = UnitDef(name: "pinch", abbreviations: [], system: .special, dimension: .taste)
    public static let dash = UnitDef(name: "dash", abbreviations: [], system: .special, dimension: .taste)
    public static let handful = UnitDef(name: "handful", abbreviations: [], system: .special, dimension: .taste)
    public static let toTaste = UnitDef(name: "to taste", abbreviations: [], system: .special, dimension: .taste)

    public static let all: [UnitDef] = [
        milliliter, liter,
        teaspoon, tablespoon, cup, fluidOunce, pint, quart, gallon,
        gram, kilogram, ounce, pound,
        piece, clove, bunch, people,
        pinch, dash, handful, toTaste,
    ]

    private static let byKey: [String: UnitDef] = [
        "milliliter": milliliter,
        "liter": liter,
        "teaspoon": teaspoon,
        "tablespoon": tablespoon,
        "cup": cup,
        "fluid_ounce": fluidOunce,
        "pint": pint,
        "quart": quart,
        "gallon": gallon,
        "gram": gram,
        "kilogram": kilogram,
        "ounce": ounce,
        "pound": pound,
        "piece": piece,
        "whole": piece,
        "clove": clove,
        "bunch": bunch,
        "people": people,
        "pinch": pinch,
        "dash": dash,
        "handful": handful,
        "to_taste": toTaste,
    ]

    private static let byName: [String: UnitDef] = Dictionary(
        uniqueKeysWithValues: all.map { ($0.name.lowercased(), $0) }
    )

    private static let byAbbr: [String: UnitDef] = {
        var map: [String: UnitDef] = [:]
        for u in all {
            for a in u.abbreviations {
                map[a.lowercased()] = u
            }
        }
        return map
    }()

    public static func find(_ token: String) -> UnitDef? {
        let t = token.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return byName[t] ?? byAbbr[t]
    }

    public static func byCanonicalName(_ name: String) -> UnitDef? {
        byName[name.lowercased()]
    }

    public static func canonicalName(_ token: String?) -> String {
        guard let token else { return "" }
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let lower = trimmed.lowercased()
        return byKey[lower]?.name ?? byName[lower]?.name ?? byAbbr[lower]?.name ?? trimmed
    }
}
