import CookYourBooksData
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
