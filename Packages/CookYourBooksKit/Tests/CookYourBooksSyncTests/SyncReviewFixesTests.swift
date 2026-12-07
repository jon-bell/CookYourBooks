import CookYourBooksData
import CookYourBooksDomain
import CookYourBooksSync
import Foundation
import Testing

/// Scriptable transport: one routing closure sees every request; all requests are recorded.
actor RoutingTransport: HTTPTransport {
    private let route: @Sendable (HTTPRequest) -> HTTPResponse
    private(set) var requests: [HTTPRequest] = []

    init(route: @escaping @Sendable (HTTPRequest) -> HTTPResponse) {
        self.route = route
    }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        requests.append(request)
        return route(request)
    }
}

private func json(_ obj: Any, status: Int = 200, headers: [String: String] = [:]) -> HTTPResponse {
    HTTPResponse(statusCode: status, headers: headers, body: (try? JSONSerialization.data(withJSONObject: obj)) ?? Data())
}

private func count(_ n: Int) -> HTTPResponse {
    HTTPResponse(statusCode: 200, headers: ["content-range": n == 0 ? "*/0" : "0-0/\(n)"])
}

private func jwt(_ claims: [String: Any]) -> String {
    let data = try! JSONSerialization.data(withJSONObject: claims)
    let b64 = data.base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
    return "header.\(b64).sig"
}

private func makeClient(
    _ transport: RoutingTransport,
    claims: [String: Any] = ["sub": "user-42"],
    expiresIn: TimeInterval = 3600
) -> SupabaseClient {
    SupabaseClient(
        config: SupabaseConfig(url: URL(string: "https://example.supabase.co")!, anonKey: "anon"),
        transport: transport,
        session: AuthSession(
            accessToken: jwt(claims),
            refreshToken: "refresh-1",
            expiresAt: Date().addingTimeInterval(expiresIn),
            userId: claims["sub"] as? String ?? "user-42"
        )
    )
}

/// Engine with delete reconciliation disabled (tests that aren't about it serve partial servers).
private func engine(_ transport: RoutingTransport, _ repo: LibraryRepository, claims: [String: Any] = ["sub": "user-42"]) -> SyncEngine {
    SyncEngine(client: makeClient(transport, claims: claims), repository: repo, reconcileIntervalMs: .max)
}

private func path(_ req: HTTPRequest) -> String { req.url.path }
private func query(_ req: HTTPRequest) -> String { req.url.query ?? "" }
private func bodyString(_ req: HTTPRequest) -> String {
    req.body.flatMap { String(data: $0, encoding: .utf8) } ?? ""
}

/// Default route: no snapshot function (forces keyset path), empty tables, zero counts.
private func emptyServer(_ req: HTTPRequest) -> HTTPResponse {
    if path(req).contains("functions/v1/library-snapshot") { return HTTPResponse(statusCode: 404) }
    if req.method == "HEAD" { return count(0) }
    return json([Any]())
}

private final class Box<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ v: T) { value = v }
    func get() -> T { lock.lock(); defer { lock.unlock() }; return value }
    func set(_ v: T) { lock.lock(); value = v; lock.unlock() }
}

@Suite("Sync review fixes")
struct SyncReviewFixesTests {
    // MARK: 1. Token refresh

    @Test("Expired session is refreshed before the request, and the rotated session is reported")
    func refreshesExpiredSession() async throws {
        let newToken = jwt(["sub": "user-42", "v": 2])
        let transport = RoutingTransport { req in
            if path(req).hasSuffix("auth/v1/token") {
                return json(["access_token": newToken, "refresh_token": "refresh-2", "expires_in": 3600, "user": ["id": "user-42"]])
            }
            return json([Any]())
        }
        let client = makeClient(transport, expiresIn: -7200) // restored from Keychain, 2h stale
        let refreshed = Box<String?>(nil)
        await client.setSessionRefreshHandler { refreshed.set($0.refreshToken) }

        _ = try await client.restSelect(table: "recipes", queryItems: [])

        let reqs = await transport.requests
        #expect(reqs.count == 2)
        #expect(path(reqs[0]).hasSuffix("auth/v1/token"))
        #expect(reqs[1].headers["Authorization"] == "Bearer \(newToken)")
        #expect(refreshed.get() == "refresh-2")
        #expect(await client.session?.refreshToken == "refresh-2")
    }

    @Test("A 401 triggers one refresh and a retry")
    func retriesOnceAfter401() async throws {
        let newToken = jwt(["sub": "user-42", "v": 2])
        let transport = RoutingTransport { req in
            if path(req).hasSuffix("auth/v1/token") {
                return json(["access_token": newToken, "refresh_token": "refresh-2", "expires_in": 3600])
            }
            if req.headers["Authorization"] == "Bearer \(newToken)" { return json([["id": "r1"]]) }
            return json(["message": "JWT expired"], status: 401)
        }
        let client = makeClient(transport)
        let data = try await client.restSelect(table: "recipes", queryItems: [])
        #expect(String(data: data, encoding: .utf8)?.contains("r1") == true)
        #expect(await transport.requests.count == 3)
    }

    // MARK: 2. `+` encoding

    @Test("`+` in query values is percent-encoded and cursors use Z")
    func plusIsEncoded() async throws {
        let url = SupabaseClient.restURL(
            base: URL(string: "https://x.co")!,
            path: "rest/v1/recipes",
            queryItems: [URLQueryItem(name: "updated_at", value: "gt.2026-07-08T12:00:00.123456+05:30")]
        )
        #expect(url.absoluteString.contains("%2B05:30"))
        #expect(!url.absoluteString.contains("+"))

        let db = try CookYourBooksDatabase.inMemory()
        let repo = LibraryRepository(database: db)
        try repo.saveSyncState(SyncStateRecord(topic: "recipes:user-42", highWaterTs: "2026-07-08T12:00:00.123456+00:00", highWaterId: "r9"))
        let transport = RoutingTransport(route: emptyServer)
        _ = try await engine(transport, repo).syncNow()
        let recipeQuery = await transport.requests.first { path($0).hasSuffix("rest/v1/recipes") && $0.method == "GET" }.map(query)
        #expect(recipeQuery?.contains("updated_at.gt.2026-07-08T12:00:00.123456Z") == true)
        #expect(recipeQuery?.contains("+") == false)
    }

    // MARK: 3. Push failure doesn't block pulls

    @Test("A failing outbox entry is reported but the cycle still pulls")
    func pushFailureStillPulls() async throws {
        let db = try CookYourBooksDatabase.inMemory()
        let repo = LibraryRepository(database: db)
        try repo.saveCollection(.personal(id: "c1", ownerId: "user-42", title: "Mine"), ownerId: "user-42")
        try repo.markOutboxDone(ids: repo.listPendingOutbox().compactMap(\.id))
        try repo.saveRecipe(Recipe(id: "r-local", title: "Local edit"), collectionId: "c1")

        let transport = RoutingTransport { req in
            if path(req).hasSuffix("rpc/save_recipes_graph") { return json(["message": "denied"], status: 403) }
            if path(req).hasSuffix("rest/v1/recipes"), req.method == "GET" {
                return json([
                    ["id": "r-local", "collection_id": "c1", "title": "Server version", "updated_at": "2026-12-06T10:00:00Z", "ingredients": [], "instructions": []],
                    ["id": "r-remote", "collection_id": "c1", "title": "From web", "updated_at": "2026-12-06T10:00:01Z", "ingredients": [], "instructions": []],
                ])
            }
            return emptyServer(req)
        }
        let report = try await engine(transport, repo).syncNow()

        #expect(report.pushError != nil)
        #expect(report.recipesPulled == 2)
        #expect(try repo.fetchRecipe(id: "r-remote")?.recipe.title == "From web")
        // The unpushed local edit is protected from the pulled server row.
        #expect(try repo.fetchRecipe(id: "r-local")?.recipe.title == "Local edit")
        #expect(try repo.countPendingOutbox() == 1)
    }

    @Test("Household co-member content is read-only locally")
    func householdContentIsReadOnly() throws {
        let db = try CookYourBooksDatabase.inMemory()
        let repo = LibraryRepository(database: db)
        try repo.upsertCollectionsBatch([CollectionRecord(id: "hc", ownerId: "partner", title: "Theirs", sharedWithHouseholdId: "hh-1")])
        try repo.upsertRecipeCardsBatch([RecipeRecord(id: "hr", collectionId: "hc", title: "Their recipe", ingredients: "[]", instructions: "[]")])

        #expect(throws: LibraryRepositoryError.readOnlyHouseholdContent) { try repo.toggleStarred(recipeId: "hr") }
        #expect(throws: LibraryRepositoryError.readOnlyHouseholdContent) {
            try repo.saveRecipe(Recipe(id: "new", title: "Adapted"), collectionId: "hc")
        }
        #expect(try repo.fetchRecipeDetail(id: "hr")?.isHouseholdShared == true)
        #expect(try repo.countPendingOutbox() == 0)
    }

    // MARK: 4. Household incremental pulls + eviction

    @Test("Household content is pulled incrementally and evicted after leaving")
    func householdIncrementalAndEviction() async throws {
        let db = try CookYourBooksDatabase.inMemory()
        let repo = LibraryRepository(database: db)
        let round = Box(1)
        let transport = RoutingTransport { req in
            let q = query(req)
            if path(req).hasSuffix("household_members") {
                return json([["user_id": "user-42", "library_shared": true], ["user_id": "partner", "library_shared": true]])
            }
            let isHousehold = q.contains("household_id=eq.hh-1")
            if path(req).hasSuffix("rest/v1/recipe_collections"), req.method == "GET", isHousehold {
                return json([["id": "hc", "owner_id": "partner", "title": "Partner Book", "updated_at": "2026-12-06T09:00:00Z"]])
            }
            if path(req).hasSuffix("rest/v1/recipes"), req.method == "GET", isHousehold {
                var rows: [[String: Any]] = [["id": "hr1", "collection_id": "hc", "title": "Day one", "updated_at": "2026-12-06T09:00:00Z", "ingredients": [], "instructions": []]]
                if round.get() >= 2, q.contains("or=") {
                    rows = [["id": "hr2", "collection_id": "hc", "title": "Added next day", "updated_at": "2026-12-07T09:00:00Z", "ingredients": [], "instructions": []]]
                }
                return json(rows)
            }
            return emptyServer(req)
        }
        let inHousehold = makeClient(transport, claims: ["sub": "user-42", "household_id": "hh-1"])
        let engine = SyncEngine(client: inHousehold, repository: repo)

        _ = try await engine.syncNow()
        #expect(try repo.fetchRecipeDetail(id: "hr1")?.isHouseholdShared == true)

        round.set(2)
        _ = try await engine.syncNow()
        #expect(try repo.fetchRecipe(id: "hr2")?.recipe.title == "Added next day")
        #expect(try repo.listCollectionSummaries(ownerId: "user-42").map(\.id) == ["hc"])

        // Leave the household: the claim disappears and the cached shared content goes.
        await inHousehold.setSession(AuthSession(accessToken: jwt(["sub": "user-42"]), refreshToken: "r", expiresAt: Date().addingTimeInterval(3600), userId: "user-42"))
        let report = try await engine.syncNow()
        #expect(report.rowsRemoved >= 1)
        #expect(try repo.listCollectionSummaries(ownerId: "user-42").isEmpty)
        #expect(try repo.fetchRecipe(id: "hr1") == nil)
    }

    // MARK: 5. Cleared fields reach the server

    @Test("Collection, cooking-event and note payloads send null for cleared fields")
    func clearedFieldsSendNull() async throws {
        let db = try CookYourBooksDatabase.inMemory()
        let repo = LibraryRepository(database: db)
        try repo.saveCollection(.cookbook(id: "c1", ownerId: "user-42", title: "Book", author: nil, isbn: nil), ownerId: "user-42")
        let event = CookingEvent.logCooked(ownerId: "user-42", recipe: Recipe(id: "r1", title: "Chili"), eventDate: "2026-12-06", mealSlot: nil)
        try repo.saveCookingEvent(event, ownerId: "user-42")

        let transport = RoutingTransport(route: emptyServer)
        _ = try await engine(transport, repo).syncNow()
        let reqs = await transport.requests
        let colBody = reqs.first { path($0).hasSuffix("rest/v1/recipe_collections") && $0.method == "POST" }.map(bodyString) ?? ""
        #expect(colBody.contains("\"isbn\":null"))
        #expect(colBody.contains("\"author\":null"))
        let evBody = reqs.first { path($0).hasSuffix("rest/v1/cooking_events") && $0.method == "POST" }.map(bodyString) ?? ""
        #expect(evBody.contains("\"meal_slot\":null"))
        #expect(evBody.contains("\"notes\":null"))
    }

    // MARK: 6. Progressive load: body-less cards

    @Test("Body-less cards can't be edited, metadata edits PATCH, and stage-2 never clobbers a local edit")
    func bodylessCardsAreSafe() async throws {
        let db = try CookYourBooksDatabase.inMemory()
        let repo = LibraryRepository(database: db)
        try repo.upsertCollectionsBatch([CollectionRecord(id: "c1", ownerId: "user-42", title: "Mine")])
        try repo.upsertRecipeCardsBatch([
            RecipeRecord(id: "card", collectionId: "c1", title: "Card only", hasContent: true),
            RecipeRecord(id: "full", collectionId: "c1", title: "Loaded", ingredients: "[]", instructions: "[]"),
        ])

        #expect(try repo.fetchRecipeDetail(id: "card")?.isBodyLoaded == false)
        #expect(throws: LibraryRepositoryError.recipeBodyNotLoaded) {
            try repo.saveRecipe(Recipe(id: "card", title: "Edited"), collectionId: "c1")
        }

        // Local edit to a loaded recipe between stages survives stage 2.
        let edited = Recipe(id: "full", title: "Loaded", ingredients: [.vague(name: "salt")])
        try repo.saveRecipe(edited, collectionId: "c1")
        try repo.updateRecipeBodiesBatch([
            RecipeBodyUpdate(id: "full", ingredientsJson: "[]", instructionsJson: "[]", ingredientsText: "", hasContent: false),
        ])
        #expect(try repo.fetchRecipe(id: "full")?.recipe.ingredients.count == 1)

        // A star toggle on the body-less card is pushed as a PATCH, never through save_recipes_graph.
        try repo.markOutboxDone(ids: repo.listPendingOutbox().compactMap(\.id))
        _ = try repo.toggleStarred(recipeId: "card")
        let transport = RoutingTransport(route: emptyServer)
        _ = try await engine(transport, repo).syncNow()
        let reqs = await transport.requests
        #expect(!reqs.contains { path($0).hasSuffix("rpc/save_recipes_graph") })
        let patch = reqs.first { $0.method == "PATCH" && path($0).hasSuffix("rest/v1/recipes") }
        #expect(patch.map(bodyString)?.contains("\"starred\":true") == true)
        #expect(patch.map(bodyString)?.contains("ingredients") == false)
    }

    // MARK: 7. LWW uses server order, not device clock

    @Test("Pulled rows win over a fast-clock local stamp when nothing is pending; timestamps parse to µs")
    func pulledRowsWinWithoutPendingEdit() throws {
        let db = try CookYourBooksDatabase.inMemory()
        let repo = LibraryRepository(database: db)
        let farFuture = Int64(Date().addingTimeInterval(86_400).timeIntervalSince1970 * 1000)
        try repo.upsertCollectionsBatch([CollectionRecord(id: "c1", ownerId: "u", title: "Fast clock", updatedAt: farFuture)])
        try repo.upsertCollectionsBatch([CollectionRecord(id: "c1", ownerId: "u", title: "Server newer", updatedAt: 1)])
        #expect(try repo.fetchCollection(id: "c1")?.title == "Server newer")

        #expect(SyncEngine.parseTimestampMs("1970-01-01T00:00:01.123456+00:00") == 1123)
        #expect(SyncEngine.parseTimestampMs("2026-07-08 12:00:00.5+02") == SyncEngine.parseTimestampMs("2026-07-08T10:00:00.500Z"))
        #expect(SyncEngine.parseTimestampMicros("2026-07-08T12:00:00.123456Z")! % 1_000_000 == 123_456)
        #expect(SyncEngine.parseTimestampMs("2026-07-08T12:00:00Z") == 1_783_512_000_000)
        #expect(SyncEngine.parseTimestampMs("garbage") == 0)
    }

    // MARK: 8. Remote deletes

    @Test("Rows deleted on the server are removed locally when counts disagree")
    func reconcilesRemoteDeletes() async throws {
        let db = try CookYourBooksDatabase.inMemory()
        let repo = LibraryRepository(database: db)
        try repo.upsertCollectionsBatch([CollectionRecord(id: "c1", ownerId: "user-42", title: "Mine")])
        try repo.upsertRecipeCardsBatch([
            RecipeRecord(id: "keep", collectionId: "c1", title: "Keep", ingredients: "[]", instructions: "[]"),
            RecipeRecord(id: "gone", collectionId: "c1", title: "Deleted on web", ingredients: "[]", instructions: "[]"),
        ])
        try repo.saveSyncState(SyncStateRecord(topic: "recipes:user-42", highWaterTs: "2026-12-06T00:00:00Z", highWaterId: "z"))

        let transport = RoutingTransport { req in
            let p = path(req)
            if req.method == "HEAD" {
                if p.hasSuffix("recipe_collections") { return count(1) }
                if p.hasSuffix("recipes") { return count(1) }
                return count(0)
            }
            if p.hasSuffix("rest/v1/recipes"), query(req).contains("select=id") { return json([["id": "keep"]]) }
            return emptyServer(req)
        }
        let report = try await SyncEngine(client: makeClient(transport), repository: repo).syncNow()
        #expect(report.rowsRemoved == 1)
        #expect(try repo.fetchRecipe(id: "gone") == nil)
        #expect(try repo.fetchRecipe(id: "keep") != nil)
        #expect(report.warnings.isEmpty)
    }

    // MARK: 9. Tail topics are pulled

    @Test("Tags, cooking events, notes, conversion rules and embeddings are pulled")
    func pullsTailTopics() async throws {
        let db = try CookYourBooksDatabase.inMemory()
        let repo = LibraryRepository(database: db)
        try repo.upsertCollectionsBatch([CollectionRecord(id: "c1", ownerId: "user-42", title: "Mine")])
        try repo.upsertRecipeCardsBatch([RecipeRecord(id: "r1", collectionId: "c1", title: "Chili", ingredients: "[]", instructions: "[]")])
        let ts = "2026-12-06T10:00:00.123456+00:00"
        let vector = "[" + Array(repeating: "0.5", count: 384).joined(separator: ",") + "]"
        let transport = RoutingTransport { req in
            guard req.method == "GET" else { return emptyServer(req) }
            switch path(req) {
            case let p where p.hasSuffix("recipe_tags"):
                return json([["id": "t1", "owner_id": "user-42", "recipe_id": "r1", "label": "weeknight", "updated_at": ts]])
            case let p where p.hasSuffix("cooking_events"):
                return json([["id": "e1", "owner_id": "user-42", "recipe_id": "r1", "status": "COOKED", "event_date": "2026-12-05", "adjustments": [], "updated_at": ts]])
            case let p where p.hasSuffix("collection_notes"):
                return json([["id": "n1", "owner_id": "user-42", "collection_id": "c1", "title": "Oven runs hot", "body": "", "page_numbers": [12], "sort_order": 0, "updated_at": ts]])
            case let p where p.hasSuffix("conversion_rules"):
                return json([["id": "cr1", "owner_id": "user-42", "from_unit": "cup", "to_unit": "gram", "factor": 120, "ingredient_name": "flour", "priority": "HOUSE", "updated_at": ts]])
            case let p where p.hasSuffix("recipe_embeddings"):
                return json([["recipe_id": "r1", "embedding": vector, "text_hash": "h", "model": "gte-small", "updated_at": ts]])
            default:
                return emptyServer(req)
            }
        }
        let report = try await engine(transport, repo).syncNow()
        #expect(report.auxiliaryRowsPulled == 5)
        #expect(try repo.listTags(forRecipeId: "r1").map(\.label) == ["weeknight"])
        #expect(try repo.listCookingEvents(ownerId: "user-42").count == 1)
        #expect(try repo.listCollectionNotes(collectionId: "c1").first?.pageNumbers == [12])
        #expect(try repo.listHouseConversionRules(ownerId: "user-42").first?.factor == 120)
        #expect(try repo.listEmbeddingVectors(ownerId: "user-42").first?.embedding.count == 384 * 4)
        #expect(try repo.getSyncState(topic: "recipe_tags:user-42").highWaterTs == ts)
    }

    @Test("A locally deleted tag is not resurrected by a pull")
    func tombstoneBlocksResurrection() throws {
        let db = try CookYourBooksDatabase.inMemory()
        let repo = LibraryRepository(database: db)
        try repo.removeTag(id: "t1")
        try repo.markOutboxDone(ids: repo.listPendingOutbox().compactMap(\.id))
        let applied = try repo.applyPulledRecipeTags([RecipeTagRecord(id: "t1", ownerId: "u", recipeId: "r1", label: "x")])
        #expect(applied == 0)
    }

    // MARK: 10. Literal search

    @Test("LIKE fallback matches wildcards literally and folds non-ASCII case")
    func likeSearchIsLiteralAndUnicodeAware() throws {
        let db = try CookYourBooksDatabase.inMemory()
        let repo = LibraryRepository(database: db)
        try repo.upsertCollectionsBatch([CollectionRecord(id: "c1", ownerId: "u", title: "Bread")])
        try repo.upsertRecipeCardsBatch([
            RecipeRecord(id: "a", collectionId: "c1", title: "500g rye loaf", ingredients: "[]", instructions: "[]"),
            RecipeRecord(id: "b", collectionId: "c1", title: "50% rye", ingredients: "[]", instructions: "[]"),
            RecipeRecord(id: "c", collectionId: "c1", title: "ÉLAN BREAD", ingredients: "[]", instructions: "[]"),
            RecipeRecord(id: "d", collectionId: "c1", title: "a_b test", ingredients: "[]", instructions: "[]"),
            RecipeRecord(id: "e", collectionId: "c1", title: "axb test", ingredients: "[]", instructions: "[]"),
        ])
        #expect(try repo.searchRecipesFTS(ownerId: "u", query: "0% ry").map(\.recipeId) == ["b"])
        #expect(try repo.searchRecipesFTS(ownerId: "u", query: "élan").map(\.recipeId).contains("c"))
        #expect(try repo.searchRecipesFTS(ownerId: "u", query: "a_b").map(\.recipeId).contains("e") == false)
    }
}
