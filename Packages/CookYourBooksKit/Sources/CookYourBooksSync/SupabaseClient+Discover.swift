import CookYourBooksData
import CookYourBooksDomain
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(CryptoKit)
import CryptoKit
#endif

// Online-only surfaces that bypass the local-first cache, mirroring the web:
// Discover (`public_collections` + `fork_collection`), author blocks
// (`moderation/api.ts`), the admin-curated global cookbook catalog
// (`data/globalCookbookLookup.ts`), collection cover uploads
// (`books/cover.ts` + `recipe/coverImage.ts`), and the ToS / public-share
// attestation RPCs (`household/api.ts`).

/// A row of the `public_collections` view (`packages/db/src/fork.ts`).
public struct PublicCollectionSummary: Sendable, Codable, Identifiable, Hashable {
    public let id: String
    public let title: String
    public let sourceType: String
    public let author: String?
    public let coverImagePath: String?
    public let ownerName: String?
    public let recipeCount: Int

    enum CodingKeys: String, CodingKey {
        case id, title, author
        case sourceType = "source_type"
        case coverImagePath = "cover_image_path"
        case ownerName = "owner_name"
        case recipeCount = "recipe_count"
    }

    public init(
        id: String,
        title: String,
        sourceType: String,
        author: String? = nil,
        coverImagePath: String? = nil,
        ownerName: String? = nil,
        recipeCount: Int = 0
    ) {
        self.id = id
        self.title = title
        self.sourceType = sourceType
        self.author = author
        self.coverImagePath = coverImagePath
        self.ownerName = ownerName
        self.recipeCount = recipeCount
    }
}

/// Read-only preview of a recipe inside a public collection.
public struct PublicRecipePreview: Sendable, Codable, Identifiable, Hashable {
    public let id: String
    public let collectionId: String
    public let title: String
    public let sortOrder: Int
    public let description: String?
    public let timeEstimate: String?
    public let pageNumbers: [Int]?
    public let hasContent: Bool

    enum CodingKeys: String, CodingKey {
        case id, title, description
        case collectionId = "collection_id"
        case sortOrder = "sort_order"
        case timeEstimate = "time_estimate"
        case pageNumbers = "page_numbers"
        case hasContent = "has_content"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        collectionId = try c.decode(String.self, forKey: .collectionId)
        title = try c.decode(String.self, forKey: .title)
        sortOrder = try c.decodeIfPresent(Int.self, forKey: .sortOrder) ?? 0
        description = try c.decodeIfPresent(String.self, forKey: .description)
        timeEstimate = try c.decodeIfPresent(String.self, forKey: .timeEstimate)
        // `page_numbers` is jsonb; tolerate legacy non-array values.
        pageNumbers = (try? c.decodeIfPresent([Int].self, forKey: .pageNumbers)) ?? nil
        hasContent = try c.decodeIfPresent(Bool.self, forKey: .hasContent) ?? false
    }

    public init(
        id: String,
        collectionId: String,
        title: String,
        sortOrder: Int = 0,
        description: String? = nil,
        timeEstimate: String? = nil,
        pageNumbers: [Int]? = nil,
        hasContent: Bool = false
    ) {
        self.id = id
        self.collectionId = collectionId
        self.title = title
        self.sortOrder = sortOrder
        self.description = description
        self.timeEstimate = timeEstimate
        self.pageNumbers = pageNumbers
        self.hasContent = hasContent
    }
}

/// A row of `list_my_blocks()`.
public struct BlockedUser: Sendable, Codable, Identifiable, Hashable {
    public let blockedId: String
    public let displayName: String?
    public let createdAt: String?

    public var id: String { blockedId }

    enum CodingKeys: String, CodingKey {
        case blockedId = "blocked_id"
        case displayName = "display_name"
        case createdAt = "created_at"
    }

    public init(blockedId: String, displayName: String? = nil, createdAt: String? = nil) {
        self.blockedId = blockedId
        self.displayName = displayName
        self.createdAt = createdAt
    }
}

/// A row of the admin-curated `global_cookbooks` catalog.
public struct GlobalCookbookSummary: Sendable, Codable, Identifiable, Hashable {
    public let id: String
    public let isbn: String?
    public let title: String
    public let author: String?
    public let publisher: String?
    public let publicationYear: Int?
    public let coverImagePath: String?

    enum CodingKeys: String, CodingKey {
        case id, isbn, title, author, publisher
        case publicationYear = "publication_year"
        case coverImagePath = "cover_image_path"
    }

    public init(
        id: String,
        isbn: String? = nil,
        title: String,
        author: String? = nil,
        publisher: String? = nil,
        publicationYear: Int? = nil,
        coverImagePath: String? = nil
    ) {
        self.id = id
        self.isbn = isbn
        self.title = title
        self.author = author
        self.publisher = publisher
        self.publicationYear = publicationYear
        self.coverImagePath = coverImagePath
    }
}

/// A row of `global_toc_entries`.
public struct GlobalTocEntry: Sendable, Codable, Hashable {
    public let title: String
    public let pageNumber: Int?
    public let sortOrder: Int

    enum CodingKeys: String, CodingKey {
        case title
        case pageNumber = "page_number"
        case sortOrder = "sort_order"
    }

    public init(title: String, pageNumber: Int? = nil, sortOrder: Int = 0) {
        self.title = title
        self.pageNumber = pageNumber
        self.sortOrder = sortOrder
    }
}

// MARK: - Moderation reports (`moderation/api.ts` `submitReport`)

/// `reports.reason` check constraint (`20260419000400_moderation.sql`).
public enum ContentReportReason: String, Sendable, Codable, Hashable, CaseIterable, Identifiable {
    case spam = "SPAM"
    case offTopic = "OFF_TOPIC"
    case offensive = "OFFENSIVE"
    case copyright = "COPYRIGHT"
    case other = "OTHER"

    public var id: String { rawValue }

    /// `REASON_LABELS` in `apps/web/src/moderation/ReportDialog.tsx`.
    public var label: String {
        switch self {
        case .spam: "Spam or scam"
        case .offTopic: "Not a recipe / off-topic"
        case .offensive: "Offensive content"
        case .copyright: "Copyright violation"
        case .other: "Other"
        }
    }
}

/// `reports.target_type` check constraint.
public enum ContentReportTarget: String, Sendable, Codable, Hashable {
    case collection = "COLLECTION"
    case recipe = "RECIPE"
    case user = "USER"
}

// MARK: - Shared recipe (`/r/:recipeId`, `packages/db/src/sharedRecipe.ts`)

/// `SharedRecipeCollectionMeta`: the parent collection's public-safe fields.
public struct SharedRecipeCollectionMeta: Sendable, Hashable, Codable {
    public let id: String
    public let title: String
    /// `PUBLISHED_BOOK` | `WEBSITE` | `PERSONAL`.
    public let sourceType: String
    public let author: String?
    public let siteName: String?
    public let isPublic: Bool

    enum CodingKeys: String, CodingKey {
        case id, title, author
        case sourceType = "source_type"
        case siteName = "site_name"
        case isPublic = "is_public"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        sourceType = try c.decodeIfPresent(String.self, forKey: .sourceType) ?? "PERSONAL"
        author = try c.decodeIfPresent(String.self, forKey: .author)
        siteName = try c.decodeIfPresent(String.self, forKey: .siteName)
        isPublic = try c.decodeIfPresent(Bool.self, forKey: .isPublic) ?? false
    }

    public init(id: String, title: String, sourceType: String, author: String? = nil, siteName: String? = nil, isPublic: Bool = false) {
        self.id = id
        self.title = title
        self.sourceType = sourceType
        self.author = author
        self.siteName = siteName
        self.isPublic = isPublic
    }
}

/// `SharedRecipeResult`: the remote recipe graph plus its collection meta.
public struct SharedRecipeResult: Sendable, Hashable {
    public let recipe: Recipe
    /// The recipe's server `collection_id`.
    public let collectionId: String
    /// nil only if the collection row itself was RLS-filtered (defensive).
    public let collection: SharedRecipeCollectionMeta?

    public init(recipe: Recipe, collectionId: String, collection: SharedRecipeCollectionMeta?) {
        self.recipe = recipe
        self.collectionId = collectionId
        self.collection = collection
    }
}

/// Where `saveSharedRecipeToLibrary` put the fork.
public struct SavedSharedRecipe: Sendable, Hashable {
    public let collectionId: String
    public let recipeId: String
    /// True when the default "Saved recipes" collection had to be created.
    public let createdCollection: Bool
}

/// `profiles.tos_version` vs `current_tos_version()`.
public struct TosStatus: Sendable, Hashable {
    public let acceptedVersion: Int
    public let currentVersion: Int
    public let acceptedAt: String?

    public var isCurrent: Bool { acceptedVersion >= currentVersion }

    public init(acceptedVersion: Int, currentVersion: Int, acceptedAt: String? = nil) {
        self.acceptedVersion = acceptedVersion
        self.currentVersion = currentVersion
        self.acceptedAt = acceptedAt
    }
}

extension SupabaseClient {
    /// Matches web `CURRENT_TOS_VERSION` (`apps/web/src/legal/content.ts`).
    public static let currentTosVersion = 1

    /// `COVER_CACHE_CONTROL` as storage-js sends it (`max-age=<value>`).
    static let coverCacheControl = "max-age=31536000, immutable"

    private static let readPageSize = 200

    // MARK: - Discover

    /// `public_collections` view, filtered + paged like `listPublicCollections`.
    public func listPublicCollections(
        search: String? = nil,
        sourceType: String? = nil,
        limit: Int = 50,
        offset: Int = 0
    ) async throws -> [PublicCollectionSummary] {
        var items = [URLQueryItem(name: "select", value: "*")]
        if let sourceType, !sourceType.isEmpty {
            items.append(URLQueryItem(name: "source_type", value: "eq.\(sourceType)"))
        }
        if let search = search?.trimmingCharacters(in: .whitespacesAndNewlines), !search.isEmpty {
            items.append(URLQueryItem(name: "title", value: "imatch.\(Self.literalSearchPattern(search))"))
        }
        items.append(URLQueryItem(name: "order", value: "title.asc,id.asc"))
        items.append(URLQueryItem(name: "offset", value: String(max(0, offset))))
        items.append(URLQueryItem(name: "limit", value: String(max(1, limit))))
        let data = try await discoverSelect(table: "public_collections", queryItems: items)
        return try JSONDecoder().decode([PublicCollectionSummary].self, from: data)
    }

    /// Recipes inside a public collection (RLS admits rows whose parent is public).
    public func listPublicRecipes(collectionId: String) async throws -> [PublicRecipePreview] {
        try await discoverSelectAll(table: "recipes", queryItems: [
            URLQueryItem(name: "select", value: "id,collection_id,title,sort_order,description,time_estimate,page_numbers,has_content,recipe_collections!inner()"),
            URLQueryItem(name: "collection_id", value: "eq.\(collectionId)"),
            URLQueryItem(name: "recipe_collections.is_public", value: "eq.true"),
            URLQueryItem(name: "order", value: "sort_order.asc,title.asc,id.asc"),
        ])
    }

    /// `fork_collection(source_collection_id)` → the new collection id. Callers
    /// should `syncNow()` afterwards to pull the fork into the local cache.
    public func forkCollection(collectionId: String) async throws -> String {
        let body = try JSONSerialization.data(withJSONObject: ["source_collection_id": collectionId])
        let data = try await rpc("fork_collection", jsonBody: body)
        if let id = try? JSONDecoder().decode(String.self, from: data), !id.isEmpty {
            return id
        }
        throw SupabaseError.invalidResponse("fork_collection did not return an id")
    }

    // MARK: - Moderation reports

    /// `submitReport`: inserts into `reports` with `reporter_id = auth.uid()`
    /// (the `reports_insert_own` policy). The rate-limit trigger raises
    /// "Too many reports in the last 24 hours…" which callers show verbatim.
    /// Max `message` length the web form allows (`maxLength={1000}`).
    public static let reportMessageMaxLength = 1000

    public func submitContentReport(
        targetType: ContentReportTarget,
        targetId: String,
        reason: ContentReportReason,
        message: String? = nil
    ) async throws {
        guard let userId = session?.userId, session?.accessToken.isEmpty == false else {
            throw SupabaseError.invalidResponse("Sign in to report content.")
        }
        let trimmed = String((message?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "").prefix(Self.reportMessageMaxLength))
        let row: [String: Any] = [
            "reporter_id": userId,
            "target_type": targetType.rawValue,
            "target_id": targetId,
            "reason": reason.rawValue,
            "message": trimmed.isEmpty ? NSNull() : trimmed,
        ]
        let body = try JSONSerialization.data(withJSONObject: row)
        try await restInsert(table: "reports", jsonBody: body, returnRepresentation: false)
    }

    /// Report a public collection from Discover (web `ReportDialog` on a collection).
    public func reportPublicCollection(collectionId: String, reason: ContentReportReason, details: String? = nil) async throws {
        try await submitContentReport(targetType: .collection, targetId: collectionId, reason: reason, message: details)
    }

    // MARK: - Shared recipe

    private static let uuidPattern = #"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$"#

    /// `UUID_RE` in `SharedRecipePage.tsx`.
    public nonisolated static func isValidSharedRecipeId(_ id: String) -> Bool {
        id.range(of: uuidPattern, options: .regularExpression) != nil
    }

    /// Web `fetchSharedRecipe`: direct PostgREST read of one recipe by bare id,
    /// then its collection meta. RLS decides visibility (owner, household
    /// co-member via JWT claim, or anyone when the collection is public), so
    /// this works signed out. Returns nil when the recipe is invisible or
    /// nonexistent (indistinguishable by design) or the id isn't a UUID.
    public func fetchSharedRecipe(id rawId: String) async throws -> SharedRecipeResult? {
        let id = rawId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard Self.isValidSharedRecipeId(id) else { return nil }
        let recipeData = try await discoverSelect(table: "recipes", queryItems: [
            URLQueryItem(name: "select", value: "*"),
            URLQueryItem(name: "id", value: "eq.\(id)"),
            URLQueryItem(name: "limit", value: "1"),
        ])
        guard let rows = (try? JSONSerialization.jsonObject(with: recipeData)) as? [[String: Any]] else {
            throw SupabaseError.invalidResponse("Unexpected recipe response")
        }
        guard let row = rows.first, let record = Self.sharedRecipeRecord(fromJSON: row) else { return nil }

        var collection: SharedRecipeCollectionMeta?
        if !record.collectionId.isEmpty {
            let collData = try await discoverSelect(table: "recipe_collections", queryItems: [
                URLQueryItem(name: "select", value: "id,title,source_type,author,site_name,is_public"),
                URLQueryItem(name: "id", value: "eq.\(record.collectionId)"),
                URLQueryItem(name: "limit", value: "1"),
            ])
            collection = try JSONDecoder().decode([SharedRecipeCollectionMeta].self, from: collData).first
        }
        return SharedRecipeResult(recipe: record.toDomain(), collectionId: record.collectionId, collection: collection)
    }

    /// Decodes a PostgREST `recipes` row (JSONB children arrive as arrays).
    static func sharedRecipeRecord(fromJSON row: [String: Any]) -> RecipeRecord? {
        guard let id = row["id"] as? String, !id.isEmpty else { return nil }
        func jsonText(_ value: Any?) -> String? {
            switch value {
            case let s as String: return s
            case nil, is NSNull: return nil
            case let v?:
                guard JSONSerialization.isValidJSONObject(v),
                      let d = try? JSONSerialization.data(withJSONObject: v) else { return nil }
                return String(data: d, encoding: .utf8)
            }
        }
        func double(_ value: Any?) -> Double? {
            if let n = value as? NSNumber { return n.doubleValue }
            if let s = value as? String { return Double(s) }
            return nil
        }
        return RecipeRecord(
            id: id,
            collectionId: (row["collection_id"] as? String) ?? "",
            title: (row["title"] as? String) ?? "",
            servingsAmount: double(row["servings_amount"]),
            servingsDescription: row["servings_description"] as? String,
            servingsAmountMax: double(row["servings_amount_max"]),
            sortOrder: (row["sort_order"] as? NSNumber)?.intValue ?? 0,
            notes: row["notes"] as? String,
            parentRecipeId: row["parent_recipe_id"] as? String,
            description: row["description"] as? String,
            timeEstimate: row["time_estimate"] as? String,
            equipment: jsonText(row["equipment"]),
            bookTitle: row["book_title"] as? String,
            pageNumbers: jsonText(row["page_numbers"]),
            sourceImageText: row["source_image_text"] as? String,
            sourceUrl: row["source_url"] as? String,
            starred: false,
            coverImagePath: row["cover_image_path"] as? String,
            ingredients: jsonText(row["ingredients"]) ?? "[]",
            instructions: jsonText(row["instructions"]) ?? "[]"
        )
    }

    /// Title of the auto-created personal collection share-link forks land in
    /// (`SAVED_RECIPES_TITLE` in `SharedRecipePage.tsx`).
    public static let savedRecipesCollectionTitle = "Saved recipes"
    public static let savedRecipesCollectionDescription = "Recipes saved from share links."

    /// Web `forkToLibrary`: entirely client-side — no RPC. Mints fresh ids for
    /// the whole graph via `adapted` (child ids are global), records
    /// provenance in `parentRecipeId`, and saves locally so the outbox pushes
    /// it through `save_recipes_graph`. Without a `targetCollectionId` the
    /// fork lands in the caller's PRIVATE personal "Saved recipes" collection,
    /// which is created on first use (a public collection of that name is
    /// never reused — a private one is created alongside it). Callers should `syncNow()` afterwards.
    @discardableResult
    public nonisolated static func saveSharedRecipeToLibrary(
        _ shared: SharedRecipeResult,
        ownerId: String,
        into repository: LibraryRepository,
        targetCollectionId: String? = nil
    ) throws -> SavedSharedRecipe {
        var created = false
        let targetId: String
        if let targetCollectionId {
            guard let record = try repository.fetchCollectionRecord(id: targetCollectionId),
                  !record.deleted, record.ownerId == ownerId else {
                throw SupabaseError.invalidResponse("Choose one of your own collections.")
            }
            targetId = targetCollectionId
        } else if let existing = try repository.listCollectionSummaries(ownerId: ownerId, includeHousehold: false)
            .first(where: {
                // Never reuse a PUBLIC "Saved recipes": `recipes_read` lets
                // anyone read recipes in a public collection, so the
                // promised private copy would silently be published.
                $0.ownerId == ownerId && $0.sourceType == SourceType.personal.rawValue
                    && $0.title == savedRecipesCollectionTitle && !$0.isPublic
            }) {
            targetId = existing.id
        } else {
            let collection = RecipeCollection.personal(
                ownerId: ownerId,
                title: savedRecipesCollectionTitle,
                description: savedRecipesCollectionDescription
            )
            try repository.saveCollection(collection, ownerId: ownerId)
            targetId = collection.id
            created = true
        }
        let fork = shared.recipe.adapted(title: shared.recipe.title, notes: shared.recipe.notes)
        try repository.saveRecipe(fork, collectionId: targetId)
        return SavedSharedRecipe(collectionId: targetId, recipeId: fork.id, createdCollection: created)
    }

    // MARK: - Author blocks

    public func listBlockedUsers() async throws -> [BlockedUser] {
        let data = try await rpc("list_my_blocks", jsonBody: Data("{}".utf8))
        return try JSONDecoder().decode([BlockedUser].self, from: data)
    }

    /// Blocks whoever owns this public collection. The owner id is never exposed
    /// to clients (the `public_collections` view omits it), so — exactly like the
    /// web — blocking goes through `block_collection_owner`, which resolves it
    /// server-side and files a USER report for moderation.
    public func blockCollectionOwner(collectionId: String) async throws {
        let body = try JSONSerialization.data(withJSONObject: ["p_collection_id": collectionId])
        try await rpc("block_collection_owner", jsonBody: body)
    }

    public func unblockUser(userId: String) async throws {
        try await restDelete(table: "user_blocks", filterQuery: [URLQueryItem(name: "blocked_id", value: "eq.\(userId)")])
    }

    // MARK: - Global cookbook catalog

    /// Mirrors web `normalizeIsbn`: strips spaces/dashes, uppercases, and accepts
    /// only ISBN-10 (last char may be X) or ISBN-13 shapes.
    public static func normalizeIsbn(_ input: String) -> String? {
        let cleaned = input.filter { $0 != "-" && !$0.isWhitespace }.uppercased()
        let chars = Array(cleaned)
        let digits = Set("0123456789")
        if chars.count == 13, chars.allSatisfy({ digits.contains($0) }) { return cleaned }
        if chars.count == 10,
           chars.prefix(9).allSatisfy({ digits.contains($0) }),
           let last = chars.last, digits.contains(last) || last == "X" {
            return cleaned
        }
        return nil
    }

    /// PostgREST maps every asterisk in LIKE values to a wildcard. A quoted,
    /// escaped regex keeps literal substring matching for all title characters.
    private static func literalSearchPattern(_ input: String) -> String {
        let metacharacters = Set(#"\.^$|?*+()[]{}"#)
        return input.reduce(into: "") { pattern, character in
            if metacharacters.contains(character) { pattern.append("\\") }
            pattern.append(character)
        }
    }

    private static func quotedFilterValue(_ value: String) -> String {
        let escaped = value.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }

    /// `global_cookbooks` search over title, author and ISBN (public-readable).
    public func lookupGlobalCookbooks(query: String?, limit: Int = 50, offset: Int = 0) async throws -> [GlobalCookbookSummary] {
        var items = [
            URLQueryItem(name: "select", value: "id,isbn,title,author,publisher,publication_year,cover_image_path"),
            URLQueryItem(name: "order", value: "title.asc,id.asc"),
            URLQueryItem(name: "limit", value: String(max(1, limit))),
            URLQueryItem(name: "offset", value: String(max(0, offset))),
        ]
        if let term = query?.trimmingCharacters(in: .whitespacesAndNewlines), !term.isEmpty {
            let value = Self.quotedFilterValue(Self.literalSearchPattern(term))
            items.append(URLQueryItem(name: "or", value: "(title.imatch.\(value),author.imatch.\(value),isbn.imatch.\(value))"))
        }
        let data = try await discoverSelect(table: "global_cookbooks", queryItems: items)
        return try JSONDecoder().decode([GlobalCookbookSummary].self, from: data)
    }

    /// Exact lookup by normalized ISBN (web `findCookbookByIsbn`). `nil` on bad input or no match.
    public func findGlobalCookbook(isbn rawIsbn: String) async throws -> GlobalCookbookSummary? {
        guard let isbn = Self.normalizeIsbn(rawIsbn) else { return nil }
        let items = [
            URLQueryItem(name: "select", value: "id,isbn,title,author,publisher,publication_year,cover_image_path"),
            URLQueryItem(name: "isbn", value: "eq.\(isbn)"),
            URLQueryItem(name: "limit", value: "1"),
        ]
        let data = try await discoverSelect(table: "global_cookbooks", queryItems: items)
        return try JSONDecoder().decode([GlobalCookbookSummary].self, from: data).first
    }

    public func listGlobalTocEntries(cookbookId: String) async throws -> [GlobalTocEntry] {
        try await discoverSelectAll(table: "global_toc_entries", queryItems: [
            URLQueryItem(name: "select", value: "title,page_number,sort_order"),
            URLQueryItem(name: "cookbook_id", value: "eq.\(cookbookId)"),
            URLQueryItem(name: "order", value: "sort_order.asc,id.asc"),
        ])
    }

    private func discoverSelect(table: String, queryItems: [URLQueryItem]) async throws -> Data {
        let url = Self.restURL(base: config.url, path: "rest/v1/\(table)", queryItems: queryItems)
        let response = try await send(method: "GET", url: url, body: nil, requireAuth: session?.accessToken.isEmpty == false)
        return response.body
    }

    private func discoverSelectAll<Row: Decodable & Sendable>(table: String, queryItems: [URLQueryItem]) async throws -> [Row] {
        var result: [Row] = []
        while true {
            try Task.checkCancellation()
            let items = queryItems + [
                URLQueryItem(name: "offset", value: String(result.count)),
                URLQueryItem(name: "limit", value: String(Self.readPageSize)),
            ]
            let data = try await discoverSelect(table: table, queryItems: items)
            let page = try JSONDecoder().decode([Row].self, from: data)
            result.append(contentsOf: page)
            if page.count < Self.readPageSize { return result }
        }
    }

    /// Seeds a local collection with placeholder recipes from a catalog cookbook's
    /// table of contents. There is no server RPC for this on the web either —
    /// `buildCookbookFromForm({ seedToc: true })` mints the placeholders client-side
    /// and they push through the normal `save_recipes_graph` path.
    @discardableResult
    public func importGlobalToc(
        cookbookId: String,
        collectionId: String,
        into repository: LibraryRepository
    ) async throws -> Int {
        let entries = try await listGlobalTocEntries(cookbookId: cookbookId)
        return try repository.seedPlaceholderRecipes(
            collectionId: collectionId,
            entries: entries.map { ($0.title, $0.pageNumber) }
        )
    }

    // MARK: - Covers

    /// Content-addressed key `${prefix}/${id}-${hash8}.${ext}` (web `coverObjectKey`).
    public static func coverObjectKey(prefix: String, id: String, bytes: Data, ext: String) -> String {
        "\(prefix)/\(id)-\(String(contentHashHex(bytes).prefix(8))).\(ext)"
    }

    /// `${path}.thumb.jpg` (web `thumbPathFor`).
    public static func thumbPath(for path: String) -> String {
        "\(path).thumb.jpg"
    }

    static func contentHashHex(_ bytes: Data) -> String {
        #if canImport(CryptoKit)
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        #else
        // Linux fallback: FNV-1a 64. Only used to cache-bust the key; the web's
        // SHA-256 prefix is not something any reader recomputes.
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in bytes {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return String(format: "%016llx", hash)
        #endif
    }

    /// Uploads an already-downscaled JPEG as a collection cover to the public
    /// `covers` bucket at `<owner>/collections/<id>-<hash>.jpg` and returns the
    /// path to store in `cover_image_path`. A thumbnail (if given) is uploaded
    /// best-effort. The caller can remove replaced objects after persisting the path.
    public func uploadCoverImage(
        ownerId: String,
        entityId: String,
        jpegData: Data,
        thumbnailJpegData: Data? = nil,
        kind: String = "collections"
    ) async throws -> String {
        let path = Self.coverObjectKey(prefix: "\(ownerId)/\(kind)", id: entityId, bytes: jpegData, ext: "jpg")
        try await uploadCoverObject(path: path, data: jpegData)
        if let thumbnailJpegData {
            try? await uploadCoverObject(path: Self.thumbPath(for: path), data: thumbnailJpegData)
        }
        return path
    }

    private func uploadCoverObject(path: String, data: Data) async throws {
        let url = config.url.appendingPathComponent("storage/v1/object/covers/\(path)")
        _ = try await send(
            method: "POST",
            url: url,
            extraHeaders: [
                "Content-Type": "image/jpeg",
                "x-upsert": "true",
                "cache-control": Self.coverCacheControl,
            ],
            body: data,
            requireAuth: true
        )
    }

    /// storage-js `remove(paths)`: `DELETE /storage/v1/object/covers` with `{ prefixes }`.
    public func removeCoverObjects(paths: [String]) async throws {
        guard !paths.isEmpty else { return }
        let url = config.url.appendingPathComponent("storage/v1/object/covers")
        let body = try JSONSerialization.data(withJSONObject: ["prefixes": paths])
        _ = try await send(method: "DELETE", url: url, body: body, requireAuth: true)
    }

    /// Checks that a replacement or removal reached the server before deleting the old object.
    public func collectionHasCoverPath(collectionId: String, path: String?) async throws -> Bool {
        struct CoverRow: Decodable { let cover_image_path: String? }
        let data = try await restSelect(table: "recipe_collections", queryItems: [
            URLQueryItem(name: "id", value: "eq.\(collectionId)"),
            URLQueryItem(name: "select", value: "cover_image_path"),
        ])
        guard let row = try JSONDecoder().decode([CoverRow].self, from: data).first else { return false }
        return row.cover_image_path == path
    }

    // MARK: - ToS + public-share attestation

    /// `accept_tos(p_version)`.
    public func acceptCurrentTos(version: Int = SupabaseClient.currentTosVersion) async throws {
        let body = try JSONSerialization.data(withJSONObject: ["p_version": version])
        try await rpc("accept_tos", jsonBody: body)
    }

    /// `profiles.tos_version` / `tos_accepted_at` vs the server's
    /// `current_tos_version()` (falls back to the bundled constant).
    public func fetchTosStatus() async throws -> TosStatus {
        let uid = try await validSession().userId
        let data = try await restSelect(table: "profiles", queryItems: [
            URLQueryItem(name: "select", value: "tos_version,tos_accepted_at"),
            URLQueryItem(name: "id", value: "eq.\(uid)"),
        ])
        struct Row: Decodable {
            let tos_version: Int?
            let tos_accepted_at: String?
        }
        let row = try JSONDecoder().decode([Row].self, from: data).first
        var current = Self.currentTosVersion
        if let raw = try? await rpc("current_tos_version", jsonBody: Data("{}".utf8)),
           let server = try? JSONDecoder().decode(Int.self, from: raw) {
            current = server
        }
        return TosStatus(acceptedVersion: row?.tos_version ?? 0, currentVersion: current, acceptedAt: row?.tos_accepted_at)
    }

    /// `attest_public_share(p_collection_id, p_attestation)`.
    public func attestPublicShare(collectionId: String, attestation: String) async throws {
        let body = try JSONSerialization.data(withJSONObject: [
            "p_collection_id": collectionId,
            "p_attestation": attestation,
        ])
        try await rpc("attest_public_share", jsonBody: body)
    }

    /// Flips `is_public` on the server directly, so the ToS / attestation
    /// triggers are surfaced to the user synchronously instead of wedging the
    /// FIFO outbox with a permanently-failing `collection_save`. The collection
    /// must already exist server-side (push pending edits first). Throws
    /// `SupabaseError.invalidResponse` when no row matched.
    @discardableResult
    public func setCollectionPublic(collectionId: String, isPublic: Bool) async throws -> Int64 {
        let url = Self.restURL(
            base: config.url,
            path: "rest/v1/recipe_collections",
            queryItems: [
                URLQueryItem(name: "id", value: "eq.\(collectionId)"),
                URLQueryItem(name: "select", value: "is_public,updated_at"),
            ]
        )
        let body = try JSONSerialization.data(withJSONObject: ["is_public": isPublic])
        let resp = try await send(
            method: "PATCH",
            url: url,
            extraHeaders: ["Prefer": "return=representation"],
            body: body,
            requireAuth: true
        )
        struct VisibilityRow: Decodable {
            let is_public: Bool
            let updated_at: String
        }
        guard let row = try JSONDecoder().decode([VisibilityRow].self, from: resp.body).first else {
            throw SupabaseError.invalidResponse("The collection isn't available to update on the server.")
        }
        guard row.is_public == isPublic, let date = parseSupabaseTimestamp(row.updated_at) else {
            throw SupabaseError.invalidResponse("The server did not confirm the requested visibility.")
        }
        return Int64(date.timeIntervalSince1970 * 1000)
    }

    /// True iff the error came from the `require_current_tos()` guard (web `isTosNotAcceptedError`).
    public nonisolated static func isTosNotAcceptedError(_ error: any Error) -> Bool {
        errorMessage(error).contains("TOS_NOT_ACCEPTED")
    }

    /// True iff the cascade trigger rejected publishing a household-shared collection.
    public nonisolated static func isPublicAttestationRequiredError(_ error: any Error) -> Bool {
        errorMessage(error).localizedCaseInsensitiveContains("fresh public attestation")
    }

    private nonisolated static func errorMessage(_ error: any Error) -> String {
        if case SupabaseError.httpError(_, let message) = error { return message }
        return String(describing: error)
    }
}
