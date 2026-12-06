import Foundation

public enum TemperatureUnit: String, Sendable, Codable, Hashable {
    case fahrenheit = "FAHRENHEIT"
    case celsius = "CELSIUS"

    public var symbol: String {
        switch self {
        case .fahrenheit: "°F"
        case .celsius: "°C"
        }
    }
}

public struct Temperature: Sendable, Codable, Hashable {
    public let value: Double
    public let unit: TemperatureUnit

    public init(value: Double, unit: TemperatureUnit) {
        self.value = value
        self.unit = unit
    }

    public var formatted: String {
        "\(Quantity.formatNumber(value))\(unit.symbol)"
    }
}

public struct SimplifiedStep: Sendable, Codable, Hashable {
    public let text: String
    public let durationSec: Int?
    public let temperature: Temperature?
    public let notes: String?

    public init(text: String, durationSec: Int? = nil, temperature: Temperature? = nil, notes: String? = nil) {
        self.text = text
        self.durationSec = durationSec
        self.temperature = temperature
        self.notes = notes
    }
}

/// Wire-compatible Instruction matching `StoredInstruction` in `packages/db/src/recipeJson.ts`.
public struct Instruction: Sendable, Hashable, Identifiable {
    public let id: String
    public let stepNumber: Int
    public let text: String
    public let ingredientRefs: [IngredientRef]
    public let temperature: Temperature?
    public let subInstructions: [String]?
    public let simplifiedSteps: [SimplifiedStep]?
    public let notes: String?

    public init(
        id: String = UUID().uuidString.lowercased(),
        stepNumber: Int,
        text: String,
        ingredientRefs: [IngredientRef] = [],
        temperature: Temperature? = nil,
        subInstructions: [String]? = nil,
        simplifiedSteps: [SimplifiedStep]? = nil,
        notes: String? = nil
    ) {
        self.id = id
        self.stepNumber = stepNumber
        self.text = text
        self.ingredientRefs = ingredientRefs
        self.temperature = temperature
        self.subInstructions = subInstructions
        self.simplifiedSteps = simplifiedSteps
        self.notes = notes
    }
}

extension Instruction: Codable {
    private enum CodingKeys: String, CodingKey {
        case id, stepNumber, text, ingredientRefs, temperature, subInstructions, simplifiedSteps, notes
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = (try? c.decode(String.self, forKey: .id)).flatMap { $0.isEmpty ? nil : $0 } ?? UUID().uuidString.lowercased()
        self.stepNumber = (try? c.decode(Int.self, forKey: .stepNumber)) ?? 1
        self.text = (try? c.decode(String.self, forKey: .text)) ?? ""
        self.ingredientRefs = (try? c.decodeIfPresent([IngredientRef].self, forKey: .ingredientRefs)) ?? []
        self.temperature = try? c.decodeIfPresent(Temperature.self, forKey: .temperature)
        let subs = try? c.decodeIfPresent([String].self, forKey: .subInstructions)
        self.subInstructions = (subs?.isEmpty == false) ? subs : nil
        self.simplifiedSteps = try? c.decodeIfPresent([SimplifiedStep].self, forKey: .simplifiedSteps)
        self.notes = (try? c.decodeIfPresent(String.self, forKey: .notes)).flatMap { $0.isEmpty ? nil : $0 }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(stepNumber, forKey: .stepNumber)
        try c.encode(text, forKey: .text)
        if let temperature { try c.encode(temperature, forKey: .temperature) }
        if let subInstructions, !subInstructions.isEmpty { try c.encode(subInstructions, forKey: .subInstructions) }
        if let simplifiedSteps { try c.encode(simplifiedSteps, forKey: .simplifiedSteps) }
        if let notes, !notes.isEmpty { try c.encode(notes, forKey: .notes) }
        if !ingredientRefs.isEmpty { try c.encode(ingredientRefs, forKey: .ingredientRefs) }
    }
}
