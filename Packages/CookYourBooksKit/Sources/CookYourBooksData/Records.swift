import CookYourBooksDomain
import Foundation
import GRDB

// MARK: - CollectionRecord

public struct CollectionRecord: Codable, FetchableRecord, PersistableRecord, Sendable, Hashable {
    public static let databaseTableName = "recipe_collections"

    public var id: String
    public var ownerId: String
    public var title: String
    public var sourceType: String
    public var author: String?
    public var isbn: String?
    public var publisher: String?
    public var publicationYear: Int?
    public var description: String?
    public var notes: String?
    public var sourceUrl: String?
    public var dateAccessed: String?
    public var siteName: String?
    public var isPublic: Bool
    public var forkedFrom: String?
    public var coverImagePath: String?
    public var moderationState: String
    public var moderationReason: String?
    public var sharedWithHouseholdId: String?
    public var updatedAt: Int64
    public var deleted: Bool

    enum CodingKeys: String, CodingKey {
        case id
        case ownerId = "owner_id"
        case title
        case sourceType = "source_type"
        case author, isbn, publisher
        case publicationYear = "publication_year"
        case description, notes
        case sourceUrl = "source_url"
        case dateAccessed = "date_accessed"
        case siteName = "site_name"
        case isPublic = "is_public"
        case forkedFrom = "forked_from"
        case coverImagePath = "cover_image_path"
        case moderationState = "moderation_state"
        case moderationReason = "moderation_reason"
        case sharedWithHouseholdId = "shared_with_household_id"
        case updatedAt = "updated_at"
        case deleted
    }

    public init(
        id: String,
        ownerId: String,
        title: String,
        sourceType: String = "PERSONAL",
        author: String? = nil,
        isbn: String? = nil,
        publisher: String? = nil,
        publicationYear: Int? = nil,
        description: String? = nil,
        notes: String? = nil,
        sourceUrl: String? = nil,
        dateAccessed: String? = nil,
        siteName: String? = nil,
        isPublic: Bool = false,
        forkedFrom: String? = nil,
        coverImagePath: String? = nil,
        moderationState: String = "ACTIVE",
        moderationReason: String? = nil,
        sharedWithHouseholdId: String? = nil,
        updatedAt: Int64 = Int64(Date().timeIntervalSince1970 * 1000),
        deleted: Bool = false
    ) {
        self.id = id
        self.ownerId = ownerId
        self.title = title
        self.sourceType = sourceType
        self.author = author
        self.isbn = isbn
        self.publisher = publisher
        self.publicationYear = publicationYear
        self.description = description
        self.notes = notes
        self.sourceUrl = sourceUrl
        self.dateAccessed = dateAccessed
        self.siteName = siteName
        self.isPublic = isPublic
        self.forkedFrom = forkedFrom
        self.coverImagePath = coverImagePath
        self.moderationState = moderationState
        self.moderationReason = moderationReason
        self.sharedWithHouseholdId = sharedWithHouseholdId
        self.updatedAt = updatedAt
        self.deleted = deleted
    }

    public init(domain: RecipeCollection, ownerId: String, updatedAt: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) {
        self.init(
            id: domain.id,
            ownerId: ownerId.isEmpty ? domain.ownerId : ownerId,
            title: domain.title,
            sourceType: domain.sourceType.rawValue,
            author: domain.author,
            isbn: domain.isbn,
            publisher: domain.publisher,
            publicationYear: domain.publicationYear,
            description: domain.description,
            notes: domain.notes,
            sourceUrl: domain.sourceUrl,
            dateAccessed: domain.dateAccessed,
            siteName: domain.siteName,
            isPublic: domain.isPublic,
            forkedFrom: domain.forkedFrom,
            coverImagePath: domain.coverImagePath,
            moderationState: domain.moderationState.rawValue,
            moderationReason: domain.moderationReason,
            sharedWithHouseholdId: domain.sharedWithHouseholdId,
            updatedAt: updatedAt,
            deleted: false
        )
    }

    public func toDomain(recipes: [Recipe] = []) -> RecipeCollection {
        RecipeCollection(
            id: id,
            ownerId: ownerId,
            title: title,
            sourceType: SourceType(rawValue: sourceType) ?? .personal,
            recipes: recipes,
            coverImagePath: coverImagePath,
            isPublic: isPublic,
            forkedFrom: forkedFrom,
            moderationState: ModerationState(rawValue: moderationState) ?? .active,
            moderationReason: moderationReason,
            sharedWithHouseholdId: sharedWithHouseholdId,
            author: author,
            isbn: isbn,
            publisher: publisher,
            publicationYear: publicationYear,
            description: description,
            notes: notes,
            sourceUrl: sourceUrl,
            dateAccessed: dateAccessed,
            siteName: siteName
        )
    }
}

// MARK: - RecipeRecord

public struct RecipeRecord: Codable, FetchableRecord, PersistableRecord, Sendable, Hashable {
    public static let databaseTableName = "recipes"

    public var id: String
    public var collectionId: String
    public var title: String
    public var servingsAmount: Double?
    public var servingsDescription: String?
    public var servingsAmountMax: Double?
    public var sortOrder: Int
    public var notes: String?
    public var parentRecipeId: String?
    public var description: String?
    public var timeEstimate: String?
    public var equipment: String?
    public var bookTitle: String?
    public var pageNumbers: String?
    public var sourceImageText: String?
    public var sourceUrl: String?
    public var starred: Bool
    public var coverImagePath: String?
    public var hasContent: Bool
    public var ingredients: String?
    public var instructions: String?
    public var ingredientsText: String
    public var updatedAt: Int64
    public var deleted: Bool

    enum CodingKeys: String, CodingKey {
        case id
        case collectionId = "collection_id"
        case title
        case servingsAmount = "servings_amount"
        case servingsDescription = "servings_description"
        case servingsAmountMax = "servings_amount_max"
        case sortOrder = "sort_order"
        case notes
        case parentRecipeId = "parent_recipe_id"
        case description
        case timeEstimate = "time_estimate"
        case equipment
        case bookTitle = "book_title"
        case pageNumbers = "page_numbers"
        case sourceImageText = "source_image_text"
        case sourceUrl = "source_url"
        case starred
        case coverImagePath = "cover_image_path"
        case hasContent = "has_content"
        case ingredients
        case instructions
        case ingredientsText = "ingredients_text"
        case updatedAt = "updated_at"
        case deleted
    }

    public init(
        id: String,
        collectionId: String,
        title: String,
        servingsAmount: Double? = nil,
        servingsDescription: String? = nil,
        servingsAmountMax: Double? = nil,
        sortOrder: Int = 0,
        notes: String? = nil,
        parentRecipeId: String? = nil,
        description: String? = nil,
        timeEstimate: String? = nil,
        equipment: String? = nil,
        bookTitle: String? = nil,
        pageNumbers: String? = nil,
        sourceImageText: String? = nil,
        sourceUrl: String? = nil,
        starred: Bool = false,
        coverImagePath: String? = nil,
        hasContent: Bool = false,
        ingredients: String? = nil,
        instructions: String? = nil,
        ingredientsText: String = "",
        updatedAt: Int64 = Int64(Date().timeIntervalSince1970 * 1000),
        deleted: Bool = false
    ) {
        self.id = id
        self.collectionId = collectionId
        self.title = title
        self.servingsAmount = servingsAmount
        self.servingsDescription = servingsDescription
        self.servingsAmountMax = servingsAmountMax
        self.sortOrder = sortOrder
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
        self.hasContent = hasContent
        self.ingredients = ingredients
        self.instructions = instructions
        self.ingredientsText = ingredientsText
        self.updatedAt = updatedAt
        self.deleted = deleted
    }

    public init(
        domain: Recipe,
        collectionId: String,
        sortOrder: Int = 0,
        updatedAt: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) {
        let eqJson = domain.equipment.flatMap { Self.encodeStringArray($0) }
        let pagesJson = domain.pageNumbers.flatMap { Self.encodeIntArray($0) }
        let ingJson = RecipeJSONCodec.encodeIngredients(domain.ingredients)
        let instJson = RecipeJSONCodec.encodeInstructions(domain.instructions)

        self.init(
            id: domain.id,
            collectionId: collectionId,
            title: domain.title,
            servingsAmount: domain.servings?.amount,
            servingsDescription: domain.servings?.description,
            servingsAmountMax: domain.servings?.amountMax,
            sortOrder: sortOrder,
            notes: domain.notes,
            parentRecipeId: domain.parentRecipeId,
            description: domain.description,
            timeEstimate: domain.timeEstimate,
            equipment: eqJson,
            bookTitle: domain.bookTitle,
            pageNumbers: pagesJson,
            sourceImageText: domain.sourceImageText,
            sourceUrl: domain.sourceUrl,
            starred: domain.starred,
            coverImagePath: domain.coverImagePath,
            hasContent: domain.hasContent,
            ingredients: ingJson,
            instructions: instJson,
            ingredientsText: domain.ingredientsSearchText,
            updatedAt: updatedAt,
            deleted: false
        )
    }

    /// `false` for a progressive-snapshot card whose `ingredients`/`instructions`
    /// JSON hasn't arrived yet. Such a row must never be edited or pushed through
    /// `save_recipes_graph`, which would coalesce the missing arrays to `[]`.
    public var isBodyLoaded: Bool { ingredients != nil && instructions != nil }

    public func toDomain() -> Recipe {
        let servings: Servings? = servingsAmount.flatMap { amt in
            amt > 0 ? Servings(uncheckedAmount: amt, description: servingsDescription, amountMax: servingsAmountMax) : nil
        }
        return Recipe(
            id: id,
            title: title,
            servings: servings,
            ingredients: RecipeJSONCodec.decodeIngredients(from: ingredients),
            instructions: RecipeJSONCodec.decodeInstructions(from: instructions),
            notes: notes,
            parentRecipeId: parentRecipeId,
            description: description,
            timeEstimate: timeEstimate,
            equipment: Self.decodeStringArray(equipment),
            bookTitle: bookTitle,
            pageNumbers: Self.decodeIntArray(pageNumbers),
            sourceImageText: sourceImageText,
            sourceUrl: sourceUrl,
            starred: starred,
            coverImagePath: coverImagePath
        )
    }

    public static func encodeStringArray(_ arr: [String]) -> String? {
        guard let d = try? JSONEncoder().encode(arr) else { return nil }
        return String(data: d, encoding: .utf8)
    }

    public static func encodeIntArray(_ arr: [Int]) -> String? {
        guard let d = try? JSONEncoder().encode(arr) else { return nil }
        return String(data: d, encoding: .utf8)
    }

    public static func decodeStringArray(_ raw: String?) -> [String]? {
        guard let raw, !raw.isEmpty, let d = raw.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode([String].self, from: d)
    }

    public static func decodeIntArray(_ raw: String?) -> [Int]? {
        guard let raw, !raw.isEmpty, let d = raw.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode([Int].self, from: d)
    }
}

// MARK: - Lightweight UI Projections (never decode heavy JSON bodies)

public struct CollectionSummary: FetchableRecord, Decodable, Sendable, Hashable, Identifiable {
    public let id: String
    public let ownerId: String
    public let title: String
    public let sourceType: String
    public let author: String?
    public let coverImagePath: String?
    public let isPublic: Bool
    public let sharedWithHouseholdId: String?
    public let recipeCount: Int
    public let filledCount: Int
    public let starredCount: Int
    public let updatedAt: Int64

    enum CodingKeys: String, CodingKey {
        case id
        case ownerId = "owner_id"
        case title
        case sourceType = "source_type"
        case author
        case coverImagePath = "cover_image_path"
        case isPublic = "is_public"
        case sharedWithHouseholdId = "shared_with_household_id"
        case recipeCount = "recipe_count"
        case filledCount = "filled_count"
        case starredCount = "starred_count"
        case updatedAt = "updated_at"
    }

    public var typedSourceType: SourceType { SourceType(rawValue: sourceType) ?? .personal }
    public var isHouseholdShared: Bool { sharedWithHouseholdId != nil }
}

public struct RecipeCard: FetchableRecord, Decodable, Sendable, Hashable, Identifiable {
    public let id: String
    public let collectionId: String
    public let collectionTitle: String?
    public let title: String
    public let description: String?
    public let timeEstimate: String?
    public let bookTitle: String?
    public let pageNumbers: String?
    public let starred: Bool
    public let coverImagePath: String?
    public let hasContent: Bool
    public let sortOrder: Int
    public let updatedAt: Int64

    enum CodingKeys: String, CodingKey {
        case id
        case collectionId = "collection_id"
        case collectionTitle = "collection_title"
        case title, description
        case timeEstimate = "time_estimate"
        case bookTitle = "book_title"
        case pageNumbers = "page_numbers"
        case starred
        case coverImagePath = "cover_image_path"
        case hasContent = "has_content"
        case sortOrder = "sort_order"
        case updatedAt = "updated_at"
    }

    public var isPlaceholder: Bool { !hasContent }
    public var parsedPageNumbers: [Int] { RecipeRecord.decodeIntArray(pageNumbers) ?? [] }
}

public struct RecipeSearchHit: FetchableRecord, Decodable, Sendable, Hashable, Identifiable {
    public var id: String { recipeId }
    public let recipeId: String
    public let collectionId: String
    public let collectionTitle: String
    public let title: String
    public let bookTitle: String?
    public let coverImagePath: String?
    public let starred: Bool
    public let hasContent: Bool
    public let isHouseholdShared: Bool
    public let score: Double?

    public var isPlaceholder: Bool { !hasContent }

    public init(
        recipeId: String,
        collectionId: String,
        collectionTitle: String,
        title: String,
        bookTitle: String? = nil,
        coverImagePath: String? = nil,
        starred: Bool = false,
        hasContent: Bool = true,
        isHouseholdShared: Bool = false,
        score: Double? = nil
    ) {
        self.recipeId = recipeId
        self.collectionId = collectionId
        self.collectionTitle = collectionTitle
        self.title = title
        self.bookTitle = bookTitle
        self.coverImagePath = coverImagePath
        self.starred = starred
        self.hasContent = hasContent
        self.isHouseholdShared = isHouseholdShared
        self.score = score
    }

    enum CodingKeys: String, CodingKey {
        case recipeId = "recipe_id"
        case collectionId = "collection_id"
        case collectionTitle = "collection_title"
        case title
        case bookTitle = "book_title"
        case coverImagePath = "cover_image_path"
        case starred
        case hasContent = "has_content"
        case isHouseholdShared = "is_household_shared"
        case score
    }
}

// MARK: - Supporting Records

public struct CookingEventRecord: Codable, FetchableRecord, PersistableRecord, Sendable, Hashable {
    public static let databaseTableName = "cooking_events"

    public var id: String
    public var ownerId: String
    public var recipeId: String?
    public var status: String
    public var eventDate: String
    public var occasionCategory: String?
    public var mealSlot: String?
    public var occasionNote: String?
    public var notes: String?
    public var adjustments: String
    public var recipeSnapshot: String?
    public var photoPaths: String
    public var sharedWithHouseholdId: String?
    public var updatedAt: Int64
    public var deleted: Bool

    enum CodingKeys: String, CodingKey {
        case id
        case ownerId = "owner_id"
        case recipeId = "recipe_id"
        case status
        case eventDate = "event_date"
        case occasionCategory = "occasion_category"
        case mealSlot = "meal_slot"
        case occasionNote = "occasion_note"
        case notes, adjustments
        case recipeSnapshot = "recipe_snapshot"
        case photoPaths = "photo_paths"
        case sharedWithHouseholdId = "shared_with_household_id"
        case updatedAt = "updated_at"
        case deleted
    }

    public init(
        id: String,
        ownerId: String,
        recipeId: String? = nil,
        status: String,
        eventDate: String,
        occasionCategory: String? = nil,
        mealSlot: String? = nil,
        occasionNote: String? = nil,
        notes: String? = nil,
        adjustments: String = "[]",
        recipeSnapshot: String? = nil,
        photoPaths: String = "[]",
        sharedWithHouseholdId: String? = nil,
        updatedAt: Int64,
        deleted: Bool = false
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
        self.recipeSnapshot = recipeSnapshot
        self.photoPaths = photoPaths
        self.sharedWithHouseholdId = sharedWithHouseholdId
        self.updatedAt = updatedAt
        self.deleted = deleted
    }

    public init(domain: CookingEvent, ownerId: String, updatedAt: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) {
        let enc = JSONEncoder()
        self.id = domain.id
        self.ownerId = ownerId.isEmpty ? domain.ownerId : ownerId
        self.recipeId = domain.recipeId
        self.status = domain.status.rawValue
        self.eventDate = domain.eventDate
        self.occasionCategory = domain.occasionCategory?.rawValue
        self.mealSlot = domain.mealSlot?.rawValue
        self.occasionNote = domain.occasionNote
        self.notes = domain.notes
        self.adjustments = (try? String(data: enc.encode(domain.adjustments), encoding: .utf8)) ?? "[]"
        self.recipeSnapshot = domain.recipeSnapshot.flatMap { try? String(data: enc.encode($0), encoding: .utf8) }
        self.photoPaths = (try? String(data: enc.encode(domain.photoPaths), encoding: .utf8)) ?? "[]"
        self.sharedWithHouseholdId = domain.sharedWithHouseholdId
        self.updatedAt = updatedAt
        self.deleted = false
    }

    public func toDomain() -> CookingEvent {
        let dec = JSONDecoder()
        let adj = adjustments.data(using: .utf8).flatMap { try? dec.decode([RecipeAdjustment].self, from: $0) } ?? []
        let snap = recipeSnapshot?.data(using: .utf8).flatMap { try? dec.decode(RecipeSnapshot.self, from: $0) }
        let photos = photoPaths.data(using: .utf8).flatMap { try? dec.decode([String].self, from: $0) } ?? []
        return CookingEvent(
            id: id,
            ownerId: ownerId,
            recipeId: recipeId,
            status: CookingEventStatus(rawValue: status) ?? .planned,
            eventDate: eventDate,
            occasionCategory: occasionCategory.flatMap(OccasionCategory.init(rawValue:)),
            mealSlot: mealSlot.flatMap(MealSlot.init(rawValue:)),
            occasionNote: occasionNote,
            notes: notes,
            adjustments: adj,
            photoPaths: photos,
            recipeSnapshot: snap,
            sharedWithHouseholdId: sharedWithHouseholdId
        )
    }
}

public struct RecipeTagRecord: Codable, FetchableRecord, PersistableRecord, Sendable, Hashable {
    public static let databaseTableName = "recipe_tags"

    public var id: String
    public var ownerId: String
    public var recipeId: String
    public var label: String
    public var sharedWithHouseholdId: String?
    public var updatedAt: Int64
    public var deleted: Bool

    enum CodingKeys: String, CodingKey {
        case id
        case ownerId = "owner_id"
        case recipeId = "recipe_id"
        case label
        case sharedWithHouseholdId = "shared_with_household_id"
        case updatedAt = "updated_at"
        case deleted
    }

    public init(id: String, ownerId: String, recipeId: String, label: String, sharedWithHouseholdId: String? = nil, updatedAt: Int64 = Int64(Date().timeIntervalSince1970 * 1000), deleted: Bool = false) {
        self.id = id
        self.ownerId = ownerId
        self.recipeId = recipeId
        self.label = label
        self.sharedWithHouseholdId = sharedWithHouseholdId
        self.updatedAt = updatedAt
        self.deleted = deleted
    }

    public func toDomain() -> RecipeTag {
        RecipeTag(uncheckedId: id, ownerId: ownerId, recipeId: recipeId, label: label, sharedWithHouseholdId: sharedWithHouseholdId)
    }
}

public struct CollectionNoteRecord: Codable, FetchableRecord, PersistableRecord, Sendable, Hashable {
    public static let databaseTableName = "collection_notes"

    public var id: String
    public var collectionId: String?
    public var ownerId: String
    public var importItemId: String?
    public var title: String
    public var body: String
    public var sourceImageText: String?
    public var pageNumbers: String
    public var sortOrder: Int
    public var sharedWithHouseholdId: String?
    public var updatedAt: Int64
    public var deleted: Bool

    enum CodingKeys: String, CodingKey {
        case id
        case collectionId = "collection_id"
        case ownerId = "owner_id"
        case importItemId = "import_item_id"
        case title, body
        case sourceImageText = "source_image_text"
        case pageNumbers = "page_numbers"
        case sortOrder = "sort_order"
        case sharedWithHouseholdId = "shared_with_household_id"
        case updatedAt = "updated_at"
        case deleted
    }

    public init(
        id: String,
        collectionId: String?,
        ownerId: String,
        importItemId: String? = nil,
        title: String,
        body: String,
        sourceImageText: String? = nil,
        pageNumbers: String = "[]",
        sortOrder: Int = 0,
        sharedWithHouseholdId: String? = nil,
        updatedAt: Int64,
        deleted: Bool = false
    ) {
        self.id = id
        self.collectionId = collectionId
        self.ownerId = ownerId
        self.importItemId = importItemId
        self.title = title
        self.body = body
        self.sourceImageText = sourceImageText
        self.pageNumbers = pageNumbers
        self.sortOrder = sortOrder
        self.sharedWithHouseholdId = sharedWithHouseholdId
        self.updatedAt = updatedAt
        self.deleted = deleted
    }

    public init(domain: CollectionNote, ownerId: String, updatedAt: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) {
        self.id = domain.id
        self.collectionId = domain.collectionId
        self.ownerId = ownerId.isEmpty ? domain.ownerId : ownerId
        self.importItemId = domain.importItemId
        self.title = domain.title
        self.body = domain.body
        self.sourceImageText = domain.sourceImageText
        self.pageNumbers = domain.pageNumbers.flatMap(RecipeRecord.encodeIntArray) ?? "[]"
        self.sortOrder = domain.sortOrder
        self.sharedWithHouseholdId = domain.sharedWithHouseholdId
        self.updatedAt = updatedAt
        self.deleted = false
    }

    public func toDomain() -> CollectionNote {
        CollectionNote(
            id: id,
            collectionId: collectionId,
            ownerId: ownerId,
            importItemId: importItemId,
            title: title,
            body: body,
            pageNumbers: RecipeRecord.decodeIntArray(pageNumbers),
            sourceImageText: sourceImageText,
            sortOrder: sortOrder,
            sharedWithHouseholdId: sharedWithHouseholdId
        )
    }
}

public struct ConversionRuleRecord: Codable, FetchableRecord, PersistableRecord, Sendable, Hashable {
    public static let databaseTableName = "conversion_rules"

    public var id: String
    public var ownerId: String
    public var recipeId: String?
    public var fromUnit: String
    public var toUnit: String
    public var factor: Double
    public var ingredientName: String?
    public var notes: String?
    public var priority: String
    public var updatedAt: Int64
    public var deleted: Bool

    enum CodingKeys: String, CodingKey {
        case id
        case ownerId = "owner_id"
        case recipeId = "recipe_id"
        case fromUnit = "from_unit"
        case toUnit = "to_unit"
        case factor
        case ingredientName = "ingredient_name"
        case notes, priority
        case updatedAt = "updated_at"
        case deleted
    }

    public init(
        id: String,
        ownerId: String,
        recipeId: String? = nil,
        fromUnit: String,
        toUnit: String,
        factor: Double,
        ingredientName: String? = nil,
        notes: String? = nil,
        priority: String = "HOUSE",
        updatedAt: Int64,
        deleted: Bool = false
    ) {
        self.id = id
        self.ownerId = ownerId
        self.recipeId = recipeId
        self.fromUnit = fromUnit
        self.toUnit = toUnit
        self.factor = factor
        self.ingredientName = ingredientName
        self.notes = notes
        self.priority = priority
        self.updatedAt = updatedAt
        self.deleted = deleted
    }

    public init(domain: ConversionRule, ownerId: String, recipeId: String? = nil, updatedAt: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) {
        self.id = domain.id
        self.ownerId = ownerId
        self.recipeId = recipeId
        self.fromUnit = domain.fromUnit
        self.toUnit = domain.toUnit
        self.factor = domain.factor
        self.ingredientName = domain.ingredientName
        self.notes = domain.notes
        self.priority = domain.priority.rawValue
        self.updatedAt = updatedAt
        self.deleted = false
    }

    public func toDomain() -> ConversionRule? {
        try? ConversionRule(
            id: id,
            fromUnit: fromUnit,
            toUnit: toUnit,
            factor: factor,
            ingredientName: ingredientName,
            notes: notes,
            priority: ConversionRulePriority(rawValue: priority) ?? .house
        )
    }
}

public struct RecipeEmbeddingRecord: Codable, FetchableRecord, PersistableRecord, Sendable, Hashable {
    public static let databaseTableName = "recipe_embeddings"

    public var recipeId: String
    public var embedding: Data
    public var textHash: String
    public var model: String
    public var updatedAt: Int64

    enum CodingKeys: String, CodingKey {
        case recipeId = "recipe_id"
        case embedding
        case textHash = "text_hash"
        case model
        case updatedAt = "updated_at"
    }

    public init(recipeId: String, vector: [Float], textHash: String, model: String = EmbeddingModel.storedModel, updatedAt: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) {
        self.recipeId = recipeId
        self.embedding = Self.packFloat32(vector)
        self.textHash = textHash
        self.model = model
        self.updatedAt = updatedAt
    }

    public init(recipeId: String, embedding: Data, textHash: String, model: String, updatedAt: Int64) {
        self.recipeId = recipeId
        self.embedding = embedding
        self.textHash = textHash
        self.model = model
        self.updatedAt = updatedAt
    }

    public var vector: [Float] {
        Self.unpackFloat32(embedding)
    }

    public static func packFloat32(_ floats: [Float]) -> Data {
        var littleEndian = floats.map { $0.bitPattern.littleEndian }
        return Data(bytes: &littleEndian, count: littleEndian.count * MemoryLayout<UInt32>.size)
    }

    public static func unpackFloat32(_ data: Data) -> [Float] {
        let count = data.count / MemoryLayout<UInt32>.size
        guard count > 0 else { return [] }
        return data.withUnsafeBytes { raw in
            let ptr = raw.bindMemory(to: UInt32.self)
            return (0..<count).map { Float(bitPattern: UInt32(littleEndian: ptr[$0])) }
        }
    }
}

public struct ImportBatchRecord: Codable, FetchableRecord, PersistableRecord, Sendable, Hashable, Identifiable {
    public static let databaseTableName = "import_batches"

    public var id: String
    public var ownerId: String
    public var name: String
    public var sourceKind: String
    public var targetCollectionId: String?
    public var defaultModel: String
    public var defaultProvider: String
    public var fallbackModel: String?
    public var fallbackProvider: String?
    public var recitationPolicy: String
    public var status: String
    public var totalItems: Int
    public var batchKind: String
    public var isPlanner: Bool
    public var defaultPrompt: String?
    public var keyOwnerId: String?
    public var defaultEndpoint: String?
    public var fallbackEndpoint: String?
    public var updatedAt: Int64
    public var deleted: Bool

    enum CodingKeys: String, CodingKey {
        case id
        case ownerId = "owner_id"
        case name
        case sourceKind = "source_kind"
        case targetCollectionId = "target_collection_id"
        case defaultModel = "default_model"
        case defaultProvider = "default_provider"
        case fallbackModel = "fallback_model"
        case fallbackProvider = "fallback_provider"
        case recitationPolicy = "recitation_policy"
        case status
        case totalItems = "total_items"
        case batchKind = "batch_kind"
        case isPlanner = "is_planner"
        case defaultPrompt = "default_prompt"
        case keyOwnerId = "key_owner_id"
        case defaultEndpoint = "default_endpoint"
        case fallbackEndpoint = "fallback_endpoint"
        case updatedAt = "updated_at"
        case deleted
    }
}

public struct ImportItemRecord: Codable, FetchableRecord, PersistableRecord, Sendable, Hashable, Identifiable {
    public static let databaseTableName = "import_items"

    public var id: String
    public var batchId: String
    public var ownerId: String
    public var pageIndex: Int
    public var storagePath: String
    public var thumbPath: String?
    public var sourcePdfPath: String?
    public var sourcePdfPage: Int?
    public var assignedCollectionId: String?
    public var assignedPageNumber: Int?
    public var assignedRecipeId: String?
    public var isToc: Bool
    public var kind: String
    public var status: String
    public var claimExpiresAt: Int64
    public var attempts: Int
    public var lastError: String?
    public var parsedDraftsJson: String?
    public var modelUsed: String?
    public var promptTokens: Int
    public var completionTokens: Int
    public var costUsdMicros: Int
    public var createdRecipeIds: String
    public var selectedVariantId: String?
    public var needsFallback: Bool
    public var extraStoragePaths: String
    public var updatedAt: Int64
    public var deleted: Bool

    enum CodingKeys: String, CodingKey {
        case id
        case batchId = "batch_id"
        case ownerId = "owner_id"
        case pageIndex = "page_index"
        case storagePath = "storage_path"
        case thumbPath = "thumb_path"
        case sourcePdfPath = "source_pdf_path"
        case sourcePdfPage = "source_pdf_page"
        case assignedCollectionId = "assigned_collection_id"
        case assignedPageNumber = "assigned_page_number"
        case assignedRecipeId = "assigned_recipe_id"
        case isToc = "is_toc"
        case kind, status
        case claimExpiresAt = "claim_expires_at"
        case attempts
        case lastError = "last_error"
        case parsedDraftsJson = "parsed_drafts_json"
        case modelUsed = "model_used"
        case promptTokens = "prompt_tokens"
        case completionTokens = "completion_tokens"
        case costUsdMicros = "cost_usd_micros"
        case createdRecipeIds = "created_recipe_ids"
        case selectedVariantId = "selected_variant_id"
        case needsFallback = "needs_fallback"
        case extraStoragePaths = "extra_storage_paths"
        case updatedAt = "updated_at"
        case deleted
    }
}

public struct SyncStateRecord: Codable, FetchableRecord, PersistableRecord, Sendable, Hashable {
    public static let databaseTableName = "sync_state"

    public var topic: String
    public var highWaterMark: Int64
    public var highWaterTs: String
    public var highWaterId: String
    public var lastError: String?

    enum CodingKeys: String, CodingKey {
        case topic
        case highWaterMark = "high_water_mark"
        case highWaterTs = "high_water_ts"
        case highWaterId = "high_water_id"
        case lastError = "last_error"
    }

    public init(topic: String, highWaterMark: Int64 = 0, highWaterTs: String = "", highWaterId: String = "", lastError: String? = nil) {
        self.topic = topic
        self.highWaterMark = highWaterMark
        self.highWaterTs = highWaterTs
        self.highWaterId = highWaterId
        self.lastError = lastError
    }
}

public enum OutboxKind: String, Sendable, Codable, Hashable {
    case collectionSave = "collection_save"
    case collectionDelete = "collection_delete"
    case recipeSave = "recipe_save"
    case recipeDelete = "recipe_delete"
    case recipeReorder = "recipe_reorder"
    case importBatchInsert = "import_batch_insert"
    case importBatchUpdate = "import_batch_update"
    case importItemInsert = "import_item_insert"
    case importItemUpdate = "import_item_update"
    case conversionRuleSave = "conversion_rule_save"
    case conversionRuleDelete = "conversion_rule_delete"
    case embeddingPush = "embedding_push"
    case cookingEventSave = "cooking_event_save"
    case cookingEventDelete = "cooking_event_delete"
    case recipeTagSave = "recipe_tag_save"
    case recipeTagDelete = "recipe_tag_delete"
    case collectionNoteSave = "collection_note_save"
    case collectionNoteDelete = "collection_note_delete"
    case multicookSessionSave = "multicook_session_save"
    case multicookSessionDelete = "multicook_session_delete"

    public var isHardDelete: Bool {
        switch self {
        case .conversionRuleDelete, .cookingEventDelete, .recipeTagDelete, .collectionNoteDelete, .multicookSessionDelete:
            return true
        default:
            return false
        }
    }
}

public struct MulticookSessionRecord: Codable, FetchableRecord, PersistableRecord, Sendable, Hashable {
    public static let databaseTableName = "multicook_sessions"

    public var id: String
    public var ownerId: String
    public var title: String
    public var status: String
    public var plannedDate: String?
    public var mealSlot: String?
    public var targetServeTime: String?
    public var notes: String?
    public var recipes: String
    public var progressState: String
    public var aiPlan: String?
    public var aiPlanFingerprint: String?
    public var sharedWithHouseholdId: String?
    public var updatedAt: Int64
    public var deleted: Bool

    enum CodingKeys: String, CodingKey {
        case id
        case ownerId = "owner_id"
        case title, status
        case plannedDate = "planned_date"
        case mealSlot = "meal_slot"
        case targetServeTime = "target_serve_time"
        case notes, recipes
        case progressState = "progress_state"
        case aiPlan = "ai_plan"
        case aiPlanFingerprint = "ai_plan_fingerprint"
        case sharedWithHouseholdId = "shared_with_household_id"
        case updatedAt = "updated_at"
        case deleted
    }

    public init(
        id: String,
        ownerId: String,
        title: String,
        status: String,
        plannedDate: String? = nil,
        mealSlot: String? = nil,
        targetServeTime: String? = nil,
        notes: String? = nil,
        recipes: String = "[]",
        progressState: String = "{}",
        aiPlan: String? = nil,
        aiPlanFingerprint: String? = nil,
        sharedWithHouseholdId: String? = nil,
        updatedAt: Int64,
        deleted: Bool = false
    ) {
        self.id = id
        self.ownerId = ownerId
        self.title = title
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
        self.updatedAt = updatedAt
        self.deleted = deleted
    }

    public init(domain: MulticookSession, ownerId: String, updatedAt: Int64) {
        let enc = JSONEncoder()
        let recipesStr = (try? enc.encode(domain.recipes)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
        let progressStr = (try? enc.encode(domain.progressState)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        let aiStr = domain.aiPlan.flatMap { try? enc.encode($0) }.flatMap { String(data: $0, encoding: .utf8) }
        self.init(
            id: domain.id,
            ownerId: ownerId,
            title: domain.title,
            status: domain.status.rawValue,
            plannedDate: domain.plannedDate,
            mealSlot: domain.mealSlot?.rawValue,
            targetServeTime: domain.targetServeTime,
            notes: domain.notes,
            recipes: recipesStr,
            progressState: progressStr,
            aiPlan: aiStr,
            aiPlanFingerprint: domain.aiPlanFingerprint,
            sharedWithHouseholdId: domain.sharedWithHouseholdId,
            updatedAt: updatedAt,
            deleted: false
        )
    }

    public func toDomain() -> MulticookSession {
        let dec = JSONDecoder()
        let decodedRecipes: [MulticookRecipeEntry] = recipes.data(using: .utf8)
            .flatMap { try? dec.decode([MulticookRecipeEntry].self, from: $0) } ?? []
        let decodedProgress: MulticookProgressState = progressState.data(using: .utf8)
            .flatMap { try? dec.decode(MulticookProgressState.self, from: $0) } ?? .empty
        let decodedAI: MulticookAIPlan? = aiPlan?.data(using: .utf8)
            .flatMap { try? dec.decode(MulticookAIPlan.self, from: $0) }
        return MulticookSession(
            id: id,
            ownerId: ownerId,
            title: title,
            status: MulticookSessionStatus(rawValue: status) ?? .active,
            plannedDate: plannedDate,
            mealSlot: mealSlot.flatMap { MealSlot(rawValue: $0) },
            targetServeTime: targetServeTime,
            notes: notes,
            recipes: decodedRecipes,
            progressState: decodedProgress,
            aiPlan: decodedAI,
            aiPlanFingerprint: aiPlanFingerprint,
            sharedWithHouseholdId: sharedWithHouseholdId
        )
    }
}

public struct OutboxRecord: Codable, FetchableRecord, MutablePersistableRecord, Sendable, Hashable, Identifiable {
    public static let databaseTableName = "outbox"

    public var id: Int64?
    public var kind: String
    public var entityId: String
    public var collectionId: String?
    public var enqueuedAt: Int64
    public var attempts: Int
    public var lastError: String?

    enum CodingKeys: String, CodingKey {
        case id, kind
        case entityId = "entity_id"
        case collectionId = "collection_id"
        case enqueuedAt = "enqueued_at"
        case attempts
        case lastError = "last_error"
    }

    public var typedKind: OutboxKind? { OutboxKind(rawValue: kind) }

    public mutating func didInsert(_ inserted: InsertionSuccess) {
        id = inserted.rowID
    }
}
