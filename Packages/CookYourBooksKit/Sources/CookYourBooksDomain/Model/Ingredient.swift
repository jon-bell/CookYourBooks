import Foundation

public enum LinkSource: String, Sendable, Codable, Hashable {
    case auto
    case manual
    case dismissed
}

public enum IngredientType: String, Sendable, Codable, Hashable {
    case measured = "MEASURED"
    case vague = "VAGUE"
}

/// Wire-compatible Ingredient matching `StoredIngredient` in `packages/db/src/recipeJson.ts`.
public struct Ingredient: Sendable, Hashable, Identifiable {
    public let id: String
    public let type: IngredientType
    public let name: String
    public let quantity: Quantity?
    public let preparation: String?
    public let notes: String?
    public let description: String?
    public let linkedRecipeId: String?
    public let linkSource: LinkSource?

    public var isMeasured: Bool { type == .measured && quantity != nil }

    public init(
        id: String = UUID().uuidString.lowercased(),
        type: IngredientType,
        name: String,
        quantity: Quantity? = nil,
        preparation: String? = nil,
        notes: String? = nil,
        description: String? = nil,
        linkedRecipeId: String? = nil,
        linkSource: LinkSource? = nil
    ) {
        self.id = id
        self.type = type
        self.name = name
        self.quantity = quantity
        self.preparation = preparation
        self.notes = notes
        self.description = description
        self.linkedRecipeId = linkedRecipeId
        self.linkSource = linkSource
    }

    public static func measured(
        id: String = UUID().uuidString.lowercased(),
        name: String,
        quantity: Quantity,
        preparation: String? = nil,
        notes: String? = nil,
        linkedRecipeId: String? = nil,
        linkSource: LinkSource? = nil
    ) -> Ingredient {
        Ingredient(
            id: id,
            type: .measured,
            name: name,
            quantity: quantity,
            preparation: preparation,
            notes: notes,
            description: nil,
            linkedRecipeId: linkedRecipeId,
            linkSource: linkSource
        )
    }

    public static func vague(
        id: String = UUID().uuidString.lowercased(),
        name: String,
        preparation: String? = nil,
        notes: String? = nil,
        description: String? = nil,
        linkedRecipeId: String? = nil,
        linkSource: LinkSource? = nil
    ) -> Ingredient {
        Ingredient(
            id: id,
            type: .vague,
            name: name,
            quantity: nil,
            preparation: preparation,
            notes: notes,
            description: description,
            linkedRecipeId: linkedRecipeId,
            linkSource: linkSource
        )
    }
}

extension Ingredient: Codable {
    private enum CodingKeys: String, CodingKey {
        case id, type, name, quantity, preparation, notes, description, linkedRecipeId, linkSource
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let id = (try? c.decode(String.self, forKey: .id)).flatMap { $0.isEmpty ? nil : $0 } ?? UUID().uuidString.lowercased()
        let name = (try? c.decode(String.self, forKey: .name)) ?? ""
        let rawType = (try? c.decode(String.self, forKey: .type)) ?? "VAGUE"
        let preparation = (try? c.decodeIfPresent(String.self, forKey: .preparation)).flatMap { $0.isEmpty ? nil : $0 }
        let notes = (try? c.decodeIfPresent(String.self, forKey: .notes)).flatMap { $0.isEmpty ? nil : $0 }
        let description = (try? c.decodeIfPresent(String.self, forKey: .description)).flatMap { $0.isEmpty ? nil : $0 }
        let linkedRecipeId = (try? c.decodeIfPresent(String.self, forKey: .linkedRecipeId)).flatMap { $0.isEmpty ? nil : $0 }
        let linkSource = try? c.decodeIfPresent(LinkSource.self, forKey: .linkSource)
        let quantity = try? c.decodeIfPresent(Quantity.self, forKey: .quantity)

        if rawType == "MEASURED", let quantity {
            self = .measured(
                id: id,
                name: name,
                quantity: quantity,
                preparation: preparation,
                notes: notes,
                linkedRecipeId: linkedRecipeId,
                linkSource: linkSource
            )
        } else {
            self = .vague(
                id: id,
                name: name,
                preparation: preparation,
                notes: notes,
                description: description,
                linkedRecipeId: linkedRecipeId,
                linkSource: linkSource
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(type.rawValue, forKey: .type)
        try c.encode(name, forKey: .name)
        if let preparation, !preparation.isEmpty { try c.encode(preparation, forKey: .preparation) }
        if let notes, !notes.isEmpty { try c.encode(notes, forKey: .notes) }
        if type == .measured, let quantity {
            try c.encode(quantity, forKey: .quantity)
        } else if let description, !description.isEmpty {
            try c.encode(description, forKey: .description)
        }
        if let linkedRecipeId, !linkedRecipeId.isEmpty { try c.encode(linkedRecipeId, forKey: .linkedRecipeId) }
        if let linkSource { try c.encode(linkSource, forKey: .linkSource) }
    }
}

public struct IngredientRef: Sendable, Codable, Hashable {
    public let ingredientId: String
    public let quantity: Quantity?

    public init(ingredientId: String, quantity: Quantity? = nil) {
        self.ingredientId = ingredientId
        self.quantity = quantity
    }
}
