import Foundation

public struct Recipe: Sendable, Codable, Hashable, Identifiable {
    public let id: String
    public let title: String
    public let servings: Servings?
    public let ingredients: [Ingredient]
    public let instructions: [Instruction]
    public let notes: String?
    public let parentRecipeId: String?
    public let description: String?
    public let timeEstimate: String?
    public let equipment: [String]?
    public let bookTitle: String?
    public let pageNumbers: [Int]?
    public let sourceImageText: String?
    public let sourceUrl: String?
    public let starred: Bool
    public let coverImagePath: String?

    public var hasContent: Bool {
        !ingredients.isEmpty || !instructions.isEmpty
    }

    public init(
        id: String = UUID().uuidString.lowercased(),
        title: String,
        servings: Servings? = nil,
        ingredients: [Ingredient] = [],
        instructions: [Instruction] = [],
        notes: String? = nil,
        parentRecipeId: String? = nil,
        description: String? = nil,
        timeEstimate: String? = nil,
        equipment: [String]? = nil,
        bookTitle: String? = nil,
        pageNumbers: [Int]? = nil,
        sourceImageText: String? = nil,
        sourceUrl: String? = nil,
        starred: Bool = false,
        coverImagePath: String? = nil
    ) {
        self.id = id
        self.title = title
        self.servings = servings
        self.ingredients = ingredients
        self.instructions = instructions
        self.notes = notes
        self.parentRecipeId = parentRecipeId
        self.description = description
        self.timeEstimate = timeEstimate
        self.equipment = equipment
        self.bookTitle = bookTitle
        self.pageNumbers = pageNumbers
        self.sourceImageText = sourceImageText
        self.sourceUrl = sourceUrl
        self.starred = starred
        self.coverImagePath = coverImagePath
    }

    /// Return a new Recipe scaled by `factor` (immutable transformation).
    public func scaled(by factor: Double) throws -> Recipe {
        guard factor.isFinite, factor > 0 else {
            throw DomainError.invalidScaleFactor(factor)
        }
        let newIngredients: [Ingredient] = try ingredients.map { ing in
            if ing.isMeasured, let qty = ing.quantity {
                return .measured(
                    id: ing.id,
                    name: ing.name,
                    quantity: try qty.scaled(by: factor),
                    preparation: ing.preparation,
                    notes: ing.notes,
                    linkedRecipeId: ing.linkedRecipeId,
                    linkSource: ing.linkSource
                )
            }
            return ing
        }
        let newServings: Servings? = try servings.map { s in
            try Servings(
                amount: s.amount * factor,
                description: s.description,
                amountMax: s.amountMax.map { $0 * factor }
            )
        }
        return Recipe(
            id: id,
            title: title,
            servings: newServings,
            ingredients: newIngredients,
            instructions: instructions,
            notes: notes,
            parentRecipeId: parentRecipeId,
            description: description,
            timeEstimate: timeEstimate,
            equipment: equipment,
            bookTitle: bookTitle,
            pageNumbers: pageNumbers,
            sourceImageText: sourceImageText,
            sourceUrl: sourceUrl,
            starred: starred,
            coverImagePath: coverImagePath
        )
    }

    /// Convert all eligible ingredients to `targetSystem` using a layered `ConversionRegistry`.
    public func converted(to targetSystem: UnitSystem, using registry: ConversionRegistry) -> Recipe {
        let targetVolume = targetSystem == .metric ? "milliliter" : "cup"
        let targetWeight = targetSystem == .metric ? "gram" : "ounce"

        let newIngredients: [Ingredient] = ingredients.map { ing in
            guard ing.isMeasured, let qty = ing.quantity else { return ing }
            let canonical = Units.canonicalName(qty.unit)
            guard let unitDef = Units.byCanonicalName(canonical), unitDef.system != targetSystem else {
                return ing
            }
            let targetUnit: String
            switch unitDef.dimension {
            case .volume: targetUnit = targetVolume
            case .weight: targetUnit = targetWeight
            case .count, .taste: return ing
            }
            guard let factor = registry.findFactor(from: canonical, to: targetUnit, ingredientName: ing.name),
                  let converted = try? qty.converted(factor: factor, toUnit: targetUnit)
            else {
                return ing
            }
            return .measured(
                id: ing.id,
                name: ing.name,
                quantity: converted,
                preparation: ing.preparation,
                notes: ing.notes,
                linkedRecipeId: ing.linkedRecipeId,
                linkSource: ing.linkSource
            )
        }

        return Recipe(
            id: id,
            title: title,
            servings: servings,
            ingredients: newIngredients,
            instructions: instructions,
            notes: notes,
            parentRecipeId: parentRecipeId,
            description: description,
            timeEstimate: timeEstimate,
            equipment: equipment,
            bookTitle: bookTitle,
            pageNumbers: pageNumbers,
            sourceImageText: sourceImageText,
            sourceUrl: sourceUrl,
            starred: starred,
            coverImagePath: coverImagePath
        )
    }

    /// Clone into a fresh adaptation with remapped ingredient/instruction UUIDs.
    public func adapted(title overrideTitle: String? = nil, notes overrideNotes: String? = nil) -> Recipe {
        var ingredientIdMap: [String: String] = [:]
        let newIngredients: [Ingredient] = ingredients.map { ing in
            let newId = UUID().uuidString.lowercased()
            ingredientIdMap[ing.id] = newId
            if ing.isMeasured, let qty = ing.quantity {
                return .measured(
                    id: newId,
                    name: ing.name,
                    quantity: qty,
                    preparation: ing.preparation,
                    notes: ing.notes
                )
            }
            return .vague(
                id: newId,
                name: ing.name,
                preparation: ing.preparation,
                notes: ing.notes,
                description: ing.description
            )
        }
        let newInstructions: [Instruction] = instructions.map { step in
            let mappedRefs = step.ingredientRefs.compactMap { ref -> IngredientRef? in
                guard let newId = ingredientIdMap[ref.ingredientId] else { return nil }
                return IngredientRef(ingredientId: newId, quantity: ref.quantity)
            }
            return Instruction(
                id: UUID().uuidString.lowercased(),
                stepNumber: step.stepNumber,
                text: step.text,
                ingredientRefs: mappedRefs,
                temperature: step.temperature,
                subInstructions: step.subInstructions,
                simplifiedSteps: step.simplifiedSteps,
                notes: step.notes
            )
        }
        return Recipe(
            title: overrideTitle ?? "\(title) (adaptation)",
            servings: servings,
            ingredients: newIngredients,
            instructions: newInstructions,
            notes: overrideNotes,
            parentRecipeId: id,
            description: description,
            timeEstimate: timeEstimate,
            equipment: equipment,
            bookTitle: bookTitle,
            pageNumbers: pageNumbers,
            sourceImageText: sourceImageText,
            sourceUrl: sourceUrl,
            starred: false,
            coverImagePath: nil
        )
    }

    /// Lowercased, space-joined ingredient names used for fast local search.
    public var ingredientsSearchText: String {
        ingredients
            .map { $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}
