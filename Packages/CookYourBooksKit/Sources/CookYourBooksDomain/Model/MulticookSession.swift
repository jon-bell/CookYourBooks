import Foundation

public enum MulticookSessionStatus: String, Sendable, Codable, CaseIterable, Hashable {
    case planned = "PLANNED"
    case active = "ACTIVE"
    case completed = "COMPLETED"
}

public enum MulticookPhase: String, Sendable, Codable, CaseIterable, Hashable {
    case preheatAndPrep = "PREHEAT_AND_PREP"
    case longCook = "LONG_COOK"
    case activeCook = "ACTIVE_COOK"
    case finishAndServe = "FINISH_AND_SERVE"

    public var label: String {
        switch self {
        case .preheatAndPrep: "Preheat & Prep"
        case .longCook: "Long Cook"
        case .activeCook: "Active Cook"
        case .finishAndServe: "Finish & Serve"
        }
    }

    public var sortOrder: Int {
        switch self {
        case .preheatAndPrep: 0
        case .longCook: 1
        case .activeCook: 2
        case .finishAndServe: 3
        }
    }
}

public struct MulticookRecipeEntry: Sendable, Codable, Hashable, Identifiable {
    public var id: String { recipeId }
    public let recipeId: String
    public let scaleFactor: Double
    public let unitSystem: UnitSystem?
    public let colorIndex: Int
    public let cookingEventId: String?

    public init(
        recipeId: String,
        scaleFactor: Double = 1.0,
        unitSystem: UnitSystem? = nil,
        colorIndex: Int = 0,
        cookingEventId: String? = nil
    ) {
        self.recipeId = recipeId
        self.scaleFactor = scaleFactor.isFinite && scaleFactor > 0 ? scaleFactor : 1.0
        self.unitSystem = unitSystem
        self.colorIndex = ((colorIndex % 6) + 6) % 6
        self.cookingEventId = cookingEventId
    }

    private enum CodingKeys: String, CodingKey {
        case recipeId, scaleFactor, unitSystem, colorIndex, cookingEventId
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let recipeId = try c.decode(String.self, forKey: .recipeId)
        let scale = (try? c.decodeIfPresent(Double.self, forKey: .scaleFactor)) ?? 1.0
        let unitSystem = try? c.decodeIfPresent(UnitSystem.self, forKey: .unitSystem)
        let colorIndex = (try? c.decodeIfPresent(Int.self, forKey: .colorIndex)) ?? 0
        let cookingEventId = try? c.decodeIfPresent(String.self, forKey: .cookingEventId)
        self.init(
            recipeId: recipeId,
            scaleFactor: scale,
            unitSystem: unitSystem,
            colorIndex: colorIndex,
            cookingEventId: cookingEventId
        )
    }
}

public struct MulticookProgressState: Sendable, Codable, Hashable {
    public let checkedMiseKeys: [String]
    public let checkedIngredientKeys: [String]
    public let checkedEquipmentKeys: [String]
    public let completedStepKeys: [String]

    public static let empty = MulticookProgressState()

    public init(
        checkedMiseKeys: [String] = [],
        checkedIngredientKeys: [String] = [],
        checkedEquipmentKeys: [String] = [],
        completedStepKeys: [String] = []
    ) {
        self.checkedMiseKeys = checkedMiseKeys
        self.checkedIngredientKeys = checkedIngredientKeys
        self.checkedEquipmentKeys = checkedEquipmentKeys
        self.completedStepKeys = completedStepKeys
    }

    private enum CodingKeys: String, CodingKey {
        case checkedMiseKeys, checkedIngredientKeys, checkedEquipmentKeys, completedStepKeys
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.checkedMiseKeys = (try? c.decodeIfPresent([String].self, forKey: .checkedMiseKeys)) ?? []
        self.checkedIngredientKeys = (try? c.decodeIfPresent([String].self, forKey: .checkedIngredientKeys)) ?? []
        self.checkedEquipmentKeys = (try? c.decodeIfPresent([String].self, forKey: .checkedEquipmentKeys)) ?? []
        self.completedStepKeys = (try? c.decodeIfPresent([String].self, forKey: .completedStepKeys)) ?? []
    }
}

public struct MulticookAIVessel: Sendable, Codable, Hashable, Identifiable {
    public var id: String { "\(name)|\(size ?? "")|\(count)" }
    public let name: String
    public let size: String?
    public let count: Int
    public let recipeIds: [String]
    public let reuseNote: String?

    public init(
        name: String,
        size: String? = nil,
        count: Int = 1,
        recipeIds: [String] = [],
        reuseNote: String? = nil
    ) {
        self.name = name
        self.size = size
        self.count = max(1, count)
        self.recipeIds = recipeIds
        self.reuseNote = reuseNote
    }
}

public struct MulticookAIPrepCallout: Sendable, Codable, Hashable, Identifiable {
    public var id: String { "\(ingredient)|\(totalText)" }
    public let ingredient: String
    public let totalText: String
    public let recipeIds: [String]
    public let tip: String

    public init(ingredient: String, totalText: String, recipeIds: [String] = [], tip: String) {
        self.ingredient = ingredient
        self.totalText = totalText
        self.recipeIds = recipeIds
        self.tip = tip
    }
}

public struct MulticookAIStep: Sendable, Codable, Hashable, Identifiable {
    public let id: String
    public let phase: MulticookPhase
    public let offsetMinutes: Int?
    public let recipeIds: [String]
    public let title: String
    public let instruction: String
    public let ingredientsUsed: [String]
    public let equipmentUsed: [String]
    public let durationSec: Int?
    public let temperature: Temperature?
    public let parallelizable: Bool
    public let whyNow: String?

    public init(
        id: String,
        phase: MulticookPhase = .activeCook,
        offsetMinutes: Int? = nil,
        recipeIds: [String] = [],
        title: String,
        instruction: String,
        ingredientsUsed: [String] = [],
        equipmentUsed: [String] = [],
        durationSec: Int? = nil,
        temperature: Temperature? = nil,
        parallelizable: Bool = false,
        whyNow: String? = nil
    ) {
        self.id = id
        self.phase = phase
        self.offsetMinutes = offsetMinutes
        self.recipeIds = recipeIds
        self.title = title
        self.instruction = instruction
        self.ingredientsUsed = ingredientsUsed
        self.equipmentUsed = equipmentUsed
        self.durationSec = durationSec
        self.temperature = temperature
        self.parallelizable = parallelizable
        self.whyNow = whyNow
    }
}

public struct MulticookAIPlan: Sendable, Codable, Hashable {
    public let summary: String
    public let totalEstimatedMinutes: Int?
    public let vesselPlan: [MulticookAIVessel]
    public let sharedPrepCallouts: [MulticookAIPrepCallout]
    public let ovenStrategy: String?
    public let steps: [MulticookAIStep]
    public let generatedAt: String?

    public init(
        summary: String,
        totalEstimatedMinutes: Int? = nil,
        vesselPlan: [MulticookAIVessel] = [],
        sharedPrepCallouts: [MulticookAIPrepCallout] = [],
        ovenStrategy: String? = nil,
        steps: [MulticookAIStep] = [],
        generatedAt: String? = nil
    ) {
        self.summary = summary
        self.totalEstimatedMinutes = totalEstimatedMinutes
        self.vesselPlan = vesselPlan
        self.sharedPrepCallouts = sharedPrepCallouts
        self.ovenStrategy = ovenStrategy
        self.steps = steps
        self.generatedAt = generatedAt
    }
}

public struct MulticookSession: Sendable, Codable, Hashable, Identifiable {
    public let id: String
    public let ownerId: String
    public let title: String
    public let status: MulticookSessionStatus
    /// Optional ISO day-only date `'YYYY-MM-DD'`.
    public let plannedDate: String?
    public let mealSlot: MealSlot?
    /// Optional `'HH:mm'` serve target.
    public let targetServeTime: String?
    public let notes: String?
    public let recipes: [MulticookRecipeEntry]
    public let progressState: MulticookProgressState
    public let aiPlan: MulticookAIPlan?
    public let aiPlanFingerprint: String?
    public let sharedWithHouseholdId: String?

    public init(
        id: String = UUID().uuidString.lowercased(),
        ownerId: String = "",
        title: String = "",
        status: MulticookSessionStatus = .active,
        plannedDate: String? = nil,
        mealSlot: MealSlot? = nil,
        targetServeTime: String? = nil,
        notes: String? = nil,
        recipes: [MulticookRecipeEntry] = [],
        progressState: MulticookProgressState = .empty,
        aiPlan: MulticookAIPlan? = nil,
        aiPlanFingerprint: String? = nil,
        sharedWithHouseholdId: String? = nil
    ) {
        self.id = id
        self.ownerId = ownerId
        self.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        self.status = status
        self.plannedDate = plannedDate
        self.mealSlot = mealSlot
        self.targetServeTime = targetServeTime
        self.notes = notes
        self.recipes = recipes
        self.progressState = progressState
        self.aiPlan = aiPlan
        self.aiPlanFingerprint = aiPlanFingerprint
        self.sharedWithHouseholdId = sharedWithHouseholdId
    }

    public static func create(
        id: String = UUID().uuidString.lowercased(),
        ownerId: String = "",
        title: String = "",
        status: MulticookSessionStatus? = nil,
        plannedDate: String? = nil,
        mealSlot: MealSlot? = nil,
        targetServeTime: String? = nil,
        notes: String? = nil,
        recipeIds: [String]
    ) -> MulticookSession {
        var seen: Set<String> = []
        let uniqueIds = recipeIds.filter { seen.insert($0).inserted }
        let entries = uniqueIds.enumerated().map { idx, rid in
            MulticookRecipeEntry(recipeId: rid, scaleFactor: 1.0, colorIndex: idx % 6)
        }
        return MulticookSession(
            id: id,
            ownerId: ownerId,
            title: title,
            status: status ?? (plannedDate != nil ? .planned : .active),
            plannedDate: plannedDate,
            mealSlot: mealSlot,
            targetServeTime: targetServeTime,
            notes: notes,
            recipes: entries
        )
    }

    public func nextColorIndex() -> Int {
        let used = Set(recipes.map { $0.colorIndex % 6 })
        for i in 0..<6 where !used.contains(i) { return i }
        return recipes.count % 6
    }

    public func addingRecipe(
        _ recipeId: String,
        scaleFactor: Double = 1.0,
        unitSystem: UnitSystem? = nil,
        cookingEventId: String? = nil
    ) -> MulticookSession {
        guard !recipes.contains(where: { $0.recipeId == recipeId }) else { return self }
        let entry = MulticookRecipeEntry(
            recipeId: recipeId,
            scaleFactor: scaleFactor,
            unitSystem: unitSystem,
            colorIndex: nextColorIndex(),
            cookingEventId: cookingEventId
        )
        return updating(recipes: recipes + [entry])
    }

    public func removingRecipe(_ recipeId: String) -> MulticookSession {
        let next = recipes.filter { $0.recipeId != recipeId }
        guard next.count != recipes.count else { return self }
        let prefix = "\(recipeId):"
        let nextProgress = MulticookProgressState(
            checkedMiseKeys: progressState.checkedMiseKeys,
            checkedIngredientKeys: progressState.checkedIngredientKeys.filter { !$0.hasPrefix(prefix) },
            checkedEquipmentKeys: progressState.checkedEquipmentKeys,
            completedStepKeys: progressState.completedStepKeys.filter { !$0.hasPrefix(prefix) }
        )
        return updating(recipes: next, progressState: nextProgress)
    }

    public func updatingRecipe(
        _ recipeId: String,
        scaleFactor: Double? = nil,
        unitSystem: UnitSystem?? = nil
    ) -> MulticookSession {
        let next = recipes.map { entry -> MulticookRecipeEntry in
            guard entry.recipeId == recipeId else { return entry }
            return MulticookRecipeEntry(
                recipeId: entry.recipeId,
                scaleFactor: scaleFactor ?? entry.scaleFactor,
                unitSystem: unitSystem ?? entry.unitSystem,
                colorIndex: entry.colorIndex,
                cookingEventId: entry.cookingEventId
            )
        }
        return updating(recipes: next)
    }

    public enum ProgressBucket: Sendable {
        case mise, ingredient, equipment, step
    }

    public func togglingProgress(_ bucket: ProgressBucket, key: String) -> MulticookSession {
        func toggle(_ list: [String]) -> [String] {
            if list.contains(key) { return list.filter { $0 != key } }
            return list + [key]
        }
        let nextProgress: MulticookProgressState
        switch bucket {
        case .mise:
            nextProgress = MulticookProgressState(
                checkedMiseKeys: toggle(progressState.checkedMiseKeys),
                checkedIngredientKeys: progressState.checkedIngredientKeys,
                checkedEquipmentKeys: progressState.checkedEquipmentKeys,
                completedStepKeys: progressState.completedStepKeys
            )
        case .ingredient:
            nextProgress = MulticookProgressState(
                checkedMiseKeys: progressState.checkedMiseKeys,
                checkedIngredientKeys: toggle(progressState.checkedIngredientKeys),
                checkedEquipmentKeys: progressState.checkedEquipmentKeys,
                completedStepKeys: progressState.completedStepKeys
            )
        case .equipment:
            nextProgress = MulticookProgressState(
                checkedMiseKeys: progressState.checkedMiseKeys,
                checkedIngredientKeys: progressState.checkedIngredientKeys,
                checkedEquipmentKeys: toggle(progressState.checkedEquipmentKeys),
                completedStepKeys: progressState.completedStepKeys
            )
        case .step:
            nextProgress = MulticookProgressState(
                checkedMiseKeys: progressState.checkedMiseKeys,
                checkedIngredientKeys: progressState.checkedIngredientKeys,
                checkedEquipmentKeys: progressState.checkedEquipmentKeys,
                completedStepKeys: toggle(progressState.completedStepKeys)
            )
        }
        return updating(progressState: nextProgress)
    }

    public func updating(
        title: String? = nil,
        status: MulticookSessionStatus? = nil,
        plannedDate: String?? = nil,
        mealSlot: MealSlot?? = nil,
        targetServeTime: String?? = nil,
        notes: String?? = nil,
        recipes: [MulticookRecipeEntry]? = nil,
        progressState: MulticookProgressState? = nil,
        aiPlan: MulticookAIPlan?? = nil,
        aiPlanFingerprint: String?? = nil
    ) -> MulticookSession {
        MulticookSession(
            id: id,
            ownerId: ownerId,
            title: title ?? self.title,
            status: status ?? self.status,
            plannedDate: plannedDate ?? self.plannedDate,
            mealSlot: mealSlot ?? self.mealSlot,
            targetServeTime: targetServeTime ?? self.targetServeTime,
            notes: notes ?? self.notes,
            recipes: recipes ?? self.recipes,
            progressState: progressState ?? self.progressState,
            aiPlan: aiPlan ?? self.aiPlan,
            aiPlanFingerprint: aiPlanFingerprint ?? self.aiPlanFingerprint,
            sharedWithHouseholdId: sharedWithHouseholdId
        )
    }
}
