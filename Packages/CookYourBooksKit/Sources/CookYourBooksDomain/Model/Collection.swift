import Foundation

public enum SourceType: String, Sendable, Codable, CaseIterable, Hashable {
    case publishedBook = "PUBLISHED_BOOK"
    case personal = "PERSONAL"
    case website = "WEBSITE"
}

public enum ModerationState: String, Sendable, Codable, Hashable {
    case active = "ACTIVE"
    case takenDown = "TAKEN_DOWN"
}

public struct RecipeCollection: Sendable, Codable, Hashable, Identifiable {
    public let id: String
    public let ownerId: String
    public let title: String
    public let sourceType: SourceType
    public let recipes: [Recipe]
    public let coverImagePath: String?
    public let isPublic: Bool
    public let forkedFrom: String?
    public let moderationState: ModerationState
    public let moderationReason: String?
    public let sharedWithHouseholdId: String?

    // Published book fields
    public let author: String?
    public let isbn: String?
    public let publisher: String?
    public let publicationYear: Int?

    // Personal collection fields
    public let description: String?
    public let notes: String?

    // Website collection fields
    public let sourceUrl: String?
    public let dateAccessed: String?
    public let siteName: String?

    public init(
        id: String = UUID().uuidString.lowercased(),
        ownerId: String = "",
        title: String,
        sourceType: SourceType = .personal,
        recipes: [Recipe] = [],
        coverImagePath: String? = nil,
        isPublic: Bool = false,
        forkedFrom: String? = nil,
        moderationState: ModerationState = .active,
        moderationReason: String? = nil,
        sharedWithHouseholdId: String? = nil,
        author: String? = nil,
        isbn: String? = nil,
        publisher: String? = nil,
        publicationYear: Int? = nil,
        description: String? = nil,
        notes: String? = nil,
        sourceUrl: String? = nil,
        dateAccessed: String? = nil,
        siteName: String? = nil
    ) {
        self.id = id
        self.ownerId = ownerId
        self.title = title
        self.sourceType = sourceType
        self.recipes = recipes
        self.coverImagePath = coverImagePath
        self.isPublic = isPublic
        self.forkedFrom = forkedFrom
        self.moderationState = moderationState
        self.moderationReason = moderationReason
        self.sharedWithHouseholdId = sharedWithHouseholdId
        self.author = author
        self.isbn = isbn
        self.publisher = publisher
        self.publicationYear = publicationYear
        self.description = description
        self.notes = notes
        self.sourceUrl = sourceUrl
        self.dateAccessed = dateAccessed
        self.siteName = siteName
    }

    public static func cookbook(
        id: String = UUID().uuidString.lowercased(),
        ownerId: String = "",
        title: String,
        author: String? = nil,
        isbn: String? = nil,
        publisher: String? = nil,
        publicationYear: Int? = nil,
        coverImagePath: String? = nil,
        isPublic: Bool = false,
        recipes: [Recipe] = []
    ) -> RecipeCollection {
        RecipeCollection(
            id: id,
            ownerId: ownerId,
            title: title,
            sourceType: .publishedBook,
            recipes: recipes,
            coverImagePath: coverImagePath,
            isPublic: isPublic,
            author: author,
            isbn: isbn,
            publisher: publisher,
            publicationYear: publicationYear
        )
    }

    public static func personal(
        id: String = UUID().uuidString.lowercased(),
        ownerId: String = "",
        title: String,
        description: String? = nil,
        notes: String? = nil,
        coverImagePath: String? = nil,
        isPublic: Bool = false,
        recipes: [Recipe] = []
    ) -> RecipeCollection {
        RecipeCollection(
            id: id,
            ownerId: ownerId,
            title: title,
            sourceType: .personal,
            recipes: recipes,
            coverImagePath: coverImagePath,
            isPublic: isPublic,
            description: description,
            notes: notes
        )
    }

    public static func web(
        id: String = UUID().uuidString.lowercased(),
        ownerId: String = "",
        title: String,
        sourceUrl: String? = nil,
        dateAccessed: String? = nil,
        siteName: String? = nil,
        coverImagePath: String? = nil,
        isPublic: Bool = false,
        recipes: [Recipe] = []
    ) -> RecipeCollection {
        RecipeCollection(
            id: id,
            ownerId: ownerId,
            title: title,
            sourceType: .website,
            recipes: recipes,
            coverImagePath: coverImagePath,
            isPublic: isPublic,
            sourceUrl: sourceUrl,
            dateAccessed: dateAccessed,
            siteName: siteName
        )
    }

    public var isHouseholdShared: Bool {
        sharedWithHouseholdId != nil
    }
}
