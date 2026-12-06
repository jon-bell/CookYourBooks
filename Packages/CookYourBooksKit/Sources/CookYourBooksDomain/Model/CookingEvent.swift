import Foundation

public enum CookingEventStatus: String, Sendable, Codable, Hashable {
    case planned = "PLANNED"
    case cooked = "COOKED"
}

public enum OccasionCategory: String, Sendable, Codable, CaseIterable, Hashable {
    case meal = "MEAL"
    case celebration = "CELEBRATION"
    case practice = "PRACTICE"
    case mealPrep = "MEAL_PREP"
    case other = "OTHER"
}

public enum MealSlot: String, Sendable, Codable, CaseIterable, Hashable {
    case breakfast = "BREAKFAST"
    case lunch = "LUNCH"
    case dinner = "DINNER"
    case snack = "SNACK"
}

public enum RecipeAdjustment: Sendable, Hashable {
    case ingredientSwap(ingredientId: String, fromName: String, toText: String, note: String? = nil)
    case ingredientOmit(ingredientId: String, fromName: String, note: String? = nil)
    case ingredientAdd(toText: String, note: String? = nil)
    case instructionSwap(instructionId: String, stepNumber: Int, fromText: String, toText: String, note: String? = nil)
    case instructionSkip(instructionId: String, stepNumber: Int, fromText: String, note: String? = nil)
}

extension RecipeAdjustment: Codable {
    private enum CodingKeys: String, CodingKey {
        case type, ingredientId, fromName, toText, note, instructionId, stepNumber, fromText
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decode(String.self, forKey: .type)
        let note = try c.decodeIfPresent(String.self, forKey: .note)
        switch type {
        case "INGREDIENT_SWAP":
            self = .ingredientSwap(
                ingredientId: try c.decode(String.self, forKey: .ingredientId),
                fromName: try c.decode(String.self, forKey: .fromName),
                toText: try c.decode(String.self, forKey: .toText),
                note: note
            )
        case "INGREDIENT_OMIT":
            self = .ingredientOmit(
                ingredientId: try c.decode(String.self, forKey: .ingredientId),
                fromName: try c.decode(String.self, forKey: .fromName),
                note: note
            )
        case "INGREDIENT_ADD":
            self = .ingredientAdd(
                toText: try c.decode(String.self, forKey: .toText),
                note: note
            )
        case "INSTRUCTION_SWAP":
            self = .instructionSwap(
                instructionId: try c.decode(String.self, forKey: .instructionId),
                stepNumber: try c.decode(Int.self, forKey: .stepNumber),
                fromText: try c.decode(String.self, forKey: .fromText),
                toText: try c.decode(String.self, forKey: .toText),
                note: note
            )
        case "INSTRUCTION_SKIP":
            self = .instructionSkip(
                instructionId: try c.decode(String.self, forKey: .instructionId),
                stepNumber: try c.decode(Int.self, forKey: .stepNumber),
                fromText: try c.decode(String.self, forKey: .fromText),
                note: note
            )
        default:
            throw DecodingError.dataCorruptedError(forKey: .type, in: c, debugDescription: "Unknown adjustment: \(type)")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .ingredientSwap(let ingredientId, let fromName, let toText, let note):
            try c.encode("INGREDIENT_SWAP", forKey: .type)
            try c.encode(ingredientId, forKey: .ingredientId)
            try c.encode(fromName, forKey: .fromName)
            try c.encode(toText, forKey: .toText)
            try c.encodeIfPresent(note, forKey: .note)
        case .ingredientOmit(let ingredientId, let fromName, let note):
            try c.encode("INGREDIENT_OMIT", forKey: .type)
            try c.encode(ingredientId, forKey: .ingredientId)
            try c.encode(fromName, forKey: .fromName)
            try c.encodeIfPresent(note, forKey: .note)
        case .ingredientAdd(let toText, let note):
            try c.encode("INGREDIENT_ADD", forKey: .type)
            try c.encode(toText, forKey: .toText)
            try c.encodeIfPresent(note, forKey: .note)
        case .instructionSwap(let instructionId, let stepNumber, let fromText, let toText, let note):
            try c.encode("INSTRUCTION_SWAP", forKey: .type)
            try c.encode(instructionId, forKey: .instructionId)
            try c.encode(stepNumber, forKey: .stepNumber)
            try c.encode(fromText, forKey: .fromText)
            try c.encode(toText, forKey: .toText)
            try c.encodeIfPresent(note, forKey: .note)
        case .instructionSkip(let instructionId, let stepNumber, let fromText, let note):
            try c.encode("INSTRUCTION_SKIP", forKey: .type)
            try c.encode(instructionId, forKey: .instructionId)
            try c.encode(stepNumber, forKey: .stepNumber)
            try c.encode(fromText, forKey: .fromText)
            try c.encodeIfPresent(note, forKey: .note)
        }
    }
}

public struct RecipeSnapshotIngredient: Sendable, Codable, Hashable {
    public let name: String
    public let quantityText: String?
    public let preparation: String?

    public init(name: String, quantityText: String? = nil, preparation: String? = nil) {
        self.name = name
        self.quantityText = quantityText
        self.preparation = preparation
    }
}

public struct RecipeSnapshotInstruction: Sendable, Codable, Hashable {
    public let stepNumber: Int
    public let text: String

    public init(stepNumber: Int, text: String) {
        self.stepNumber = stepNumber
        self.text = text
    }
}

public struct RecipeSnapshot: Sendable, Codable, Hashable {
    public let title: String
    public let ingredients: [RecipeSnapshotIngredient]
    public let instructions: [RecipeSnapshotInstruction]

    public init(title: String, ingredients: [RecipeSnapshotIngredient], instructions: [RecipeSnapshotInstruction]) {
        self.title = title
        self.ingredients = ingredients
        self.instructions = instructions
    }

    public static func of(_ recipe: Recipe) -> RecipeSnapshot {
        RecipeSnapshot(
            title: recipe.title,
            ingredients: recipe.ingredients.map { ing in
                RecipeSnapshotIngredient(
                    name: ing.name,
                    quantityText: ing.isMeasured ? ing.quantity?.formatted : nil,
                    preparation: ing.preparation
                )
            },
            instructions: recipe.instructions.map { step in
                RecipeSnapshotInstruction(stepNumber: step.stepNumber, text: step.text)
            }
        )
    }
}

public struct CookingEvent: Sendable, Codable, Hashable, Identifiable {
    public let id: String
    public let ownerId: String
    public let recipeId: String?
    public let status: CookingEventStatus
    /// ISO day-only date `'YYYY-MM-DD'`.
    public let eventDate: String
    public let occasionCategory: OccasionCategory?
    public let mealSlot: MealSlot?
    public let occasionNote: String?
    public let notes: String?
    public let adjustments: [RecipeAdjustment]
    public let photoPaths: [String]
    public let recipeSnapshot: RecipeSnapshot?
    public let sharedWithHouseholdId: String?

    public init(
        id: String = UUID().uuidString.lowercased(),
        ownerId: String = "",
        recipeId: String?,
        status: CookingEventStatus,
        eventDate: String,
        occasionCategory: OccasionCategory? = nil,
        mealSlot: MealSlot? = nil,
        occasionNote: String? = nil,
        notes: String? = nil,
        adjustments: [RecipeAdjustment] = [],
        photoPaths: [String] = [],
        recipeSnapshot: RecipeSnapshot? = nil,
        sharedWithHouseholdId: String? = nil
    ) {
        self.id = id
        self.ownerId = ownerId
        self.recipeId = recipeId
        self.status = status
        self.eventDate = eventDate
        self.occasionCategory = occasionCategory
        self.mealSlot = mealSlot
        self.occasionNote = occasionNote
        self.notes = notes
        self.adjustments = adjustments
        self.photoPaths = photoPaths
        self.recipeSnapshot = recipeSnapshot
        self.sharedWithHouseholdId = sharedWithHouseholdId
    }

    public static func plan(
        id: String = UUID().uuidString.lowercased(),
        ownerId: String = "",
        recipeId: String,
        eventDate: String,
        occasionCategory: OccasionCategory? = nil,
        mealSlot: MealSlot? = nil,
        occasionNote: String? = nil,
        notes: String? = nil
    ) -> CookingEvent {
        CookingEvent(
            id: id,
            ownerId: ownerId,
            recipeId: recipeId,
            status: .planned,
            eventDate: eventDate,
            occasionCategory: occasionCategory,
            mealSlot: mealSlot,
            occasionNote: occasionNote,
            notes: notes
        )
    }

    public static func logCooked(
        id: String = UUID().uuidString.lowercased(),
        ownerId: String = "",
        recipe: Recipe,
        eventDate: String,
        occasionCategory: OccasionCategory? = nil,
        mealSlot: MealSlot? = nil,
        occasionNote: String? = nil,
        notes: String? = nil,
        adjustments: [RecipeAdjustment] = [],
        photoPaths: [String] = []
    ) -> CookingEvent {
        CookingEvent(
            id: id,
            ownerId: ownerId,
            recipeId: recipe.id,
            status: .cooked,
            eventDate: eventDate,
            occasionCategory: occasionCategory,
            mealSlot: mealSlot,
            occasionNote: occasionNote,
            notes: notes,
            adjustments: adjustments,
            photoPaths: photoPaths,
            recipeSnapshot: .of(recipe)
        )
    }

    public func markedCooked(snapshot: RecipeSnapshot) -> CookingEvent {
        CookingEvent(
            id: id,
            ownerId: ownerId,
            recipeId: recipeId,
            status: .cooked,
            eventDate: eventDate,
            occasionCategory: occasionCategory,
            mealSlot: mealSlot,
            occasionNote: occasionNote,
            notes: notes,
            adjustments: adjustments,
            photoPaths: photoPaths,
            recipeSnapshot: snapshot,
            sharedWithHouseholdId: sharedWithHouseholdId
        )
    }
}
