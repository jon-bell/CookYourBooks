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

/// Allows a test to interleave a second operation with a suspended response.
private actor HoldingTransport: HTTPTransport {
    private var blocked: CheckedContinuation<HTTPResponse, Never>?
    private var waiting: CheckedContinuation<Void, Never>?
    private var didHold = false
    private let holdPath: String
    private let route: @Sendable (HTTPRequest) -> HTTPResponse
    private(set) var requests: [HTTPRequest] = []

    init(holdPath: String, route: @escaping @Sendable (HTTPRequest) -> HTTPResponse) {
        self.holdPath = holdPath
        self.route = route
    }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        requests.append(request)
        if !didHold && path(request).hasSuffix(holdPath) {
            didHold = true
            return await withCheckedContinuation { continuation in
                blocked = continuation
                waiting?.resume()
                waiting = nil
            }
        }
        return route(request)
    }

    func waitUntilHeld() async {
        guard !didHold else { return }
        await withCheckedContinuation { waiting = $0 }
    }

    func respond(_ response: HTTPResponse) {
        blocked?.resume(returning: response)
        blocked = nil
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
    _ transport: any HTTPTransport,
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
                if round.get() == 3 { return json([["user_id": "partner", "library_shared": true]]) }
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

        // Rejoining the same household must read rows older than its old cursor.
        await inHousehold.setSession(AuthSession(
            accessToken: jwt(["sub": "user-42", "household_id": "hh-1"]), refreshToken: "r",
            expiresAt: Date().addingTimeInterval(3600), userId: "user-42"
        ))
        _ = try await engine.syncNow()
        #expect(try repo.fetchRecipe(id: "hr1")?.recipe.title == "Day one")

        // A removal from another client leaves a stale JWT claim temporarily.
        round.set(3)
        _ = try await engine.syncNow()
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

    @Test("Sign-out invalidates an in-flight refresh and clears local auth before the response")
    func refreshCannotRestoreSignedOutSession() async throws {
        let transport = HoldingTransport(holdPath: "auth/v1/token", route: emptyServer)
        let client = makeClient(transport, expiresIn: -60)
        let refreshCallback = Box(false)
        await client.setSessionRefreshHandler { _ in refreshCallback.set(true) }
        let refresh = Task { try await client.refreshSession() }
        await transport.waitUntilHeld()
        await client.signOut()
        #expect(await client.session == nil)
        await transport.respond(json([
            "access_token": jwt(["sub": "user-42"]), "refresh_token": "old-refresh", "expires_in": 3600,
        ]))
        await #expect(throws: CancellationError.self) { try await refresh.value }
        #expect(await client.session == nil)
        #expect(!refreshCallback.get())
        #expect(await transport.requests.contains { query($0) == "scope=local" })
    }

    @Test("A 401 for a rotated token uses the newer session without refreshing twice")
    func delayed401UsesAlreadyRefreshedToken() async throws {
        let rotated = jwt(["sub": "user-42", "v": 2])
        let transport = HoldingTransport(holdPath: "rest/v1/recipes") { req in
            if path(req).hasSuffix("auth/v1/token") {
                return json(["access_token": rotated, "refresh_token": "new-refresh", "expires_in": 3600])
            }
            return json([Any]())
        }
        let client = makeClient(transport)
        let request = Task { try await client.restSelect(table: "recipes", queryItems: []) }
        await transport.waitUntilHeld()
        _ = try await client.refreshSession()
        await transport.respond(json(["message": "expired"], status: 401))
        _ = try await request.value
        let requests = await transport.requests
        #expect(requests.filter { path($0).hasSuffix("auth/v1/token") }.count == 1)
        #expect(requests.last?.headers["Authorization"] == "Bearer \(rotated)")
    }

    @Test("A request from the previous account cannot retry with the next account")
    func requestCannotCrossAccounts() async throws {
        let transport = HoldingTransport(holdPath: "rest/v1/recipes", route: emptyServer)
        let client = makeClient(transport)
        let request = Task { try await client.restSelect(table: "recipes", queryItems: []) }
        await transport.waitUntilHeld()
        await client.setSession(AuthSession(
            accessToken: jwt(["sub": "other-account"]), refreshToken: "other",
            expiresAt: Date().addingTimeInterval(3600), userId: "other-account"
        ))
        await transport.respond(json(["message": "expired"], status: 401))
        await #expect(throws: CancellationError.self) { try await request.value }
        #expect(await transport.requests.count == 1)
    }

    @Test("Signup distinguishes email confirmation from malformed auth and recovery sends JSON")
    func authWireContract() async throws {
        let transport = RoutingTransport { req in
            if path(req).hasSuffix("/signup") {
                if bodyString(req).contains("confirm@example.com") { return json(["id": "user-42"]) }
                return json(["access_token": "invalid", "refresh_token": "refresh"])
            }
            return HTTPResponse(statusCode: 200)
        }
        let client = SupabaseClient(config: SupabaseConfig(url: URL(string: "https://example.com")!, anonKey: "anon"), transport: transport)
        #expect(try await client.signUp(email: "confirm@example.com", password: "password") == nil)
        await #expect(throws: SupabaseError.self) {
            try await client.signUp(email: "invalid@example.com", password: "password")
        }
        try await client.resetPasswordForEmail("confirm@example.com")
        let requests = await transport.requests
        #expect(path(try #require(requests.last)) == "/auth/v1/recover")
        #expect(requests.allSatisfy { $0.method == "POST" && $0.headers["apikey"] == "anon" && $0.headers["Content-Type"] == "application/json" })
        #expect(requests.allSatisfy { $0.headers["Authorization"] == nil })
    }

    @Test("Nested storage paths, signed proxy URLs and REST headers preserve wire values")
    func storageAndRestWireContract() async throws {
        let transport = RoutingTransport { req in
            if path(req).contains("/object/sign/") {
                return json(["signedURL": "/object/sign/cover-files/dir/Cr%C3%A8me%20%23%3F%252F.png?token=a%2Bb"])
            }
            if req.method == "HEAD" { return HTTPResponse(statusCode: 200, headers: ["Content-Range": "0-0/42"]) }
            return HTTPResponse(statusCode: 200, body: Data([1, 2, 3]))
        }
        let base = URL(string: "https://example.com/proxy/")!
        let token = jwt(["sub": "user-42"])
        let client = SupabaseClient(
            config: SupabaseConfig(url: base, anonKey: "anon"), transport: transport,
            session: AuthSession(accessToken: token, refreshToken: "refresh", expiresAt: .distantFuture, userId: "user-42")
        )
        let key = "/dir/Crème #?%2F.png"
        try await client.storageUpload(bucket: "cover-files", path: key, data: Data([1]), contentType: "image/png", upsert: false)
        #expect(try await client.storageDownload(bucket: "cover-files", path: key) == Data([1, 2, 3]))
        let url = try await client.storageSignedURL(bucket: "cover-files", path: key, expiresIn: 300)
        #expect(url.absoluteString == "https://example.com/proxy/storage/v1/object/sign/cover-files/dir/Cr%C3%A8me%20%23%3F%252F.png?token=a%2Bb")
        let body = Data("{}".utf8)
        _ = try await client.restInsert(table: "notes", jsonBody: body, returnRepresentation: false)
        #expect(try await client.restCount(table: "notes", queryItems: []) == 42)
        let requests = await transport.requests
        try #require(requests.count == 5)
        #expect(requests.prefix(3).allSatisfy { $0.url.absoluteString.hasSuffix("/cover-files/dir/Cr%C3%A8me%20%23%3F%252F.png") })
        #expect(requests.allSatisfy { $0.headers["apikey"] == "anon" && $0.headers["Authorization"] == "Bearer \(token)" })
        #expect(requests[0].headers["Content-Type"] == "image/png")
        #expect(requests[0].headers["x-upsert"] == nil)
        #expect(requests[2].headers["Content-Type"] == "application/json")
        #expect(bodyString(requests[2]).contains("\"expiresIn\":300"))
        #expect(requests[3].headers["Prefer"] == "return=minimal")
        #expect(requests[3].body == body)
    }

    @Test("Recipe moves replay the original save and dependencies before entering the new collection")
    func queuedMovePreservesDependencyOrder() async throws {
        let repo = LibraryRepository(database: try CookYourBooksDatabase.inMemory())
        let owner = "user-42"
        try repo.saveCollection(.personal(id: "source", ownerId: owner, title: "Source"), ownerId: owner)
        try repo.saveRecipe(Recipe(id: "r1", title: "Chili"), collectionId: "source")
        let tag = try repo.addTag(recipeId: "r1", label: "dinner", ownerId: owner)
        try repo.saveCollection(.personal(id: "destination", ownerId: owner, title: "Destination"), ownerId: owner)
        try repo.moveRecipe(recipeId: "r1", toCollectionId: "destination")
        try repo.deleteCollection(id: "source")

        let transport = RoutingTransport { req in
            if path(req).hasSuffix("recipe_tags") { return json([["id": tag.id]]) }
            return emptyServer(req)
        }
        #expect(try await engine(transport, repo).pushOutbox(ownerId: owner) == 6)
        let requests = await transport.requests
        try #require(requests.count == 6)
        let destCreateIdx = try #require(requests.firstIndex { bodyString($0).contains("\"id\":\"destination\"") })
        let firstRecipeIdx = try #require(requests.firstIndex { path($0).hasSuffix("save_recipes_graph") })
        let tagIdx = try #require(requests.firstIndex { path($0).hasSuffix("recipe_tags") })
        let finalMoveIdx = try #require(requests.lastIndex { path($0).hasSuffix("save_recipes_graph") && bodyString($0).contains("\"collection_id\":\"destination\"") })
        #expect(destCreateIdx < finalMoveIdx)
        #expect(firstRecipeIdx < tagIdx)
        #expect(finalMoveIdx < 5)
        #expect(requests[5].method == "DELETE")
        #expect(query(requests[5]) == "id=eq.source")
        #expect(try repo.fetchRecipe(id: "r1")?.collectionId == "destination")
    }

    @Test("A move of a progressive card sends its destination without replacing the body")
    func bodylessMoveUsesPatch() async throws {
        let repo = LibraryRepository(database: try CookYourBooksDatabase.inMemory())
        try repo.upsertCollectionsBatch([
            CollectionRecord(id: "c1", ownerId: "user-42", title: "One"),
            CollectionRecord(id: "c2", ownerId: "user-42", title: "Two"),
        ])
        try repo.upsertRecipeCardsBatch([RecipeRecord(id: "r1", collectionId: "c1", title: "Card", hasContent: true)])
        try repo.moveRecipe(recipeId: "r1", toCollectionId: "c2")
        let transport = RoutingTransport(route: emptyServer)
        _ = try await engine(transport, repo).pushOutbox(ownerId: "user-42")
        let patch = try #require(await transport.requests.first)
        #expect(patch.method == "PATCH")
        #expect(bodyString(patch).contains("\"collection_id\":\"c2\""))
        #expect(!bodyString(patch).contains("ingredients"))
    }

    @Test("A bulk rename of a progressive card sends its new title without replacing the body")
    func bodylessRenameUsesPatch() async throws {
        let repo = LibraryRepository(database: try CookYourBooksDatabase.inMemory())
        try repo.upsertCollectionsBatch([
            CollectionRecord(id: "c1", ownerId: "user-42", title: "One"),
        ])
        try repo.upsertRecipeCardsBatch([RecipeRecord(id: "r1", collectionId: "c1", title: "OLD TITLE", hasContent: true)])
        try repo.renameRecipes(collectionId: "c1", renames: [(recipeId: "r1", title: "Old Title")], ownerId: "user-42")
        let transport = RoutingTransport(route: emptyServer)
        _ = try await engine(transport, repo).pushOutbox(ownerId: "user-42")
        let patch = try #require(await transport.requests.first)
        #expect(patch.method == "PATCH")
        #expect(bodyString(patch).contains("\"title\":\"Old Title\""))
        #expect(!bodyString(patch).contains("ingredients"))
    }

    @Test("A newly filed note respects the queued creation of its collection")
    func noteFilingRespectsDependencyOrder() async throws {
        let repo = LibraryRepository(database: try CookYourBooksDatabase.inMemory())
        let owner = "user-42"
        try repo.saveCollectionNote(CollectionNote(id: "n1", collectionId: nil, body: "Try less salt"), ownerId: owner)
        try repo.saveCollection(.personal(id: "new", ownerId: owner, title: "New book"), ownerId: owner)
        try repo.saveCollectionNote(CollectionNote(id: "n1", collectionId: "new", body: "Try less salt"), ownerId: owner)
        let transport = RoutingTransport(route: emptyServer)
        #expect(try await engine(transport, repo).pushOutbox(ownerId: owner) == 3)
        let requests = await transport.requests
        try #require(requests.count == 3)
        #expect(bodyString(requests[0]).contains("\"collection_id\":null"))
        #expect(path(requests[1]).hasSuffix("recipe_collections"))
        #expect(bodyString(requests[2]).contains("\"collection_id\":\"new\""))
    }

    @Test("Pending star and reorder edits retain remote fields and push narrowly scoped PATCHes")
    func metadataChangesPreserveRemoteFields() async throws {
        let repo = LibraryRepository(database: try CookYourBooksDatabase.inMemory())
        try repo.upsertCollectionsBatch([
            CollectionRecord(id: "c1", ownerId: "user-42", title: "One"),
            CollectionRecord(id: "c2", ownerId: "user-42", title: "Two"),
        ])
        try repo.upsertRecipeCardsBatch([
            RecipeRecord(id: "r1", collectionId: "c1", title: "Local title", ingredients: "[]", instructions: "[]"),
            RecipeRecord(id: "r2", collectionId: "c2", title: "Other collection", ingredients: "[]", instructions: "[]"),
        ])
        _ = try repo.toggleStarred(recipeId: "r1")
        try repo.reorderRecipes(collectionId: "c1", orderedRecipeIds: ["r1", "r2", "missing"])
        try repo.upsertRecipeCardsBatch([
            RecipeRecord(id: "r1", collectionId: "c1", title: "Remote title", sortOrder: 4, ingredients: "[]", instructions: "[]"),
        ])
        let record = try repo.fetchRecipeRecord(id: "r1")
        let merged = try #require(record)
        #expect(merged.title == "Remote title")
        #expect(merged.starred)
        #expect(merged.sortOrder == 0)

        let transport = RoutingTransport(route: emptyServer)
        #expect(try await engine(transport, repo).pushOutbox(ownerId: "user-42") == 2)
        let requests = await transport.requests
        #expect(requests.map(\.method) == ["PATCH", "PATCH"])
        #expect(requests.map(bodyString) == ["{\"starred\":true}", "{\"sort_order\":0}"])
    }

    @Test("Concurrent pushes serialize and drain the full queue beyond the first thousand entries")
    func concurrentPushesDrainFullOutbox() async throws {
        let repo = LibraryRepository(database: try CookYourBooksDatabase.inMemory())
        for _ in 0..<1001 { try repo.saveRecipe(Recipe(id: "r1", title: "Edited"), collectionId: "c1") }
        let transport = HoldingTransport(holdPath: "rpc/save_recipes_graph", route: emptyServer)
        let sync = SyncEngine(client: makeClient(transport), repository: repo)
        let first = Task { try await sync.pushOutbox(ownerId: "user-42") }
        await transport.waitUntilHeld()
        let second = Task { try await sync.pushOutbox(ownerId: "user-42") }
        await transport.respond(HTTPResponse(statusCode: 200))
        #expect(try await first.value == 1001)
        #expect(try await second.value == 0)
        #expect(try repo.countPendingOutbox() == 0)
        #expect(await transport.requests.count == 41)
    }

    @Test("A deleted collection blocks stale notes and recipes and keeps cooking snapshots")
    func deletionMirrorsDependentRows() async throws {
        let repo = LibraryRepository(database: try CookYourBooksDatabase.inMemory())
        let owner = "user-42"
        let recipe = Recipe(id: "r1", title: "Chili")
        try repo.saveCollection(.personal(id: "c1", ownerId: owner, title: "Mine"), ownerId: owner)
        try repo.saveRecipe(recipe, collectionId: "c1")
        try repo.saveCollectionNote(CollectionNote(id: "n1", collectionId: "c1", body: "Note"), ownerId: owner)
        _ = try repo.addTag(recipeId: recipe.id, label: "dinner", ownerId: owner)
        try repo.saveCookingEvent(.logCooked(ownerId: owner, recipe: recipe, eventDate: "2026-12-07"), ownerId: owner)
        try repo.deleteCollection(id: "c1")
        try repo.upsertRecipeCardsBatch([RecipeRecord(id: "r2", collectionId: "c1", title: "Stale")])
        try repo.applyPulledCollectionNotes([
            CollectionNoteRecord(id: "n2", collectionId: "c1", ownerId: owner, title: "Stale", body: "Old note", updatedAt: 1),
        ])
        #expect(try repo.fetchRecipe(id: "r2") == nil)
        #expect(try repo.listCollectionNotes(collectionId: "c1").isEmpty)
        #expect(try repo.listTags(forRecipeId: recipe.id).isEmpty)
        let event = try #require(repo.listCookingEvents(ownerId: owner).first)
        #expect(event.recipeId == nil)
        #expect(event.recipeSnapshot?.title == "Chili")

        let transport = RoutingTransport(route: emptyServer)
        _ = try await engine(transport, repo).pushOutbox(ownerId: owner)
        let requests = await transport.requests
        #expect(!requests.contains { path($0).hasSuffix("recipe_tags") || path($0).hasSuffix("collection_notes") })
        let cooked = try #require(requests.first { path($0).hasSuffix("cooking_events") })
        #expect(bodyString(cooked).contains("\"recipe_id\":null"))
    }

    @Test("Tombstones are scoped to their table and a saved replacement can be pulled after push")
    func tombstonesTrackEntityKindAndRecreation() throws {
        let repo = LibraryRepository(database: try CookYourBooksDatabase.inMemory())
        let owner = "user-42"
        try repo.removeTag(id: "same-id")
        try repo.deleteCollectionNote(id: "same-id")
        try repo.deleteHouseConversionRule(id: "same-id")
        try repo.markOutboxDone(ids: repo.listPendingOutbox().compactMap(\.id))
        #expect(try repo.locallyDeletedIds(kind: .recipeTagDelete, ids: ["same-id"]) == ["same-id"])
        #expect(try repo.locallyDeletedIds(kind: .collectionNoteDelete, ids: ["same-id"]) == ["same-id"])

        let rule = try ConversionRule(id: "same-id", fromUnit: "cup", toUnit: "gram", factor: 50, priority: .house)
        try repo.saveHouseConversionRule(rule, ownerId: owner)
        try repo.markOutboxDone(ids: repo.listPendingOutbox().compactMap(\.id))
        let updated = try ConversionRule(id: "same-id", fromUnit: "cup", toUnit: "gram", factor: 60, priority: .house)
        #expect(try repo.applyPulledConversionRules([ConversionRuleRecord(domain: updated, ownerId: owner)]) == 1)
        #expect(try repo.listHouseConversionRules(ownerId: owner).first?.factor == 60)
    }

    @Test("A pulled tag replaces a duplicate local ID for the same owner, recipe and label")
    func tagIdentityConverges() throws {
        let repo = LibraryRepository(database: try CookYourBooksDatabase.inMemory())
        let owner = "user-42"
        _ = try repo.addTag(recipeId: "r1", label: "Dinner", ownerId: owner)
        try repo.markOutboxDone(ids: repo.listPendingOutbox().compactMap(\.id))
        try repo.applyPulledRecipeTags([RecipeTagRecord(id: "server-tag", ownerId: owner, recipeId: "r1", label: "dinner")])
        #expect(try repo.listTags(forRecipeId: "r1").map(\.id) == ["server-tag"])
    }

    @Test("An existing server tag retains its ID and a concurrent local delete follows it")
    func tagConflictPreservesServerId() async throws {
        let repo = LibraryRepository(database: try CookYourBooksDatabase.inMemory())
        let owner = "user-42"
        let tag = try repo.addTag(recipeId: "r1", label: "Dinner", ownerId: owner)
        let transport = HoldingTransport(holdPath: "rest/v1/recipe_tags") { req in
            if req.method == "GET" { return json([["id": "server-tag"]]) }
            return HTTPResponse(statusCode: 204)
        }
        let sync = SyncEngine(client: makeClient(transport), repository: repo)
        let push = Task { try await sync.pushOutbox(ownerId: owner) }
        await transport.waitUntilHeld()
        try repo.removeTag(id: tag.id)
        await transport.respond(json([Any](), status: 201))
        #expect(try await push.value == 2)
        let requests = await transport.requests
        #expect(requests.first?.headers["Prefer"] == "resolution=ignore-duplicates,return=representation")
        #expect(requests.last?.method == "DELETE")
        #expect(requests.last.map(query) == "id=eq.server-tag")
        #expect(try repo.locallyDeletedIds(kind: .recipeTagDelete, ids: [tag.id, "server-tag"]) == ["server-tag"])
    }

    @Test("Delete reconciliation preserves pending children and declines incomplete server ID sets")
    func reconciliationDoesNotDropUnconfirmedRows() async throws {
        let repo = LibraryRepository(database: try CookYourBooksDatabase.inMemory())
        let owner = "user-42"
        try repo.upsertCollectionsBatch([CollectionRecord(id: "c1", ownerId: owner, title: "Pending recipe")])
        try repo.saveRecipe(Recipe(id: "local", title: "Unsynced"), collectionId: "c1")
        #expect(try repo.removeRowsMissingOnServer(.ownCollections(ownerId: owner), serverIds: []) == 0)
        try repo.markOutboxDone(ids: repo.listPendingOutbox().compactMap(\.id))
        let transport = RoutingTransport { req in
            if req.method == "HEAD", path(req).hasSuffix("recipes") { return count(2) }
            if req.method == "HEAD", path(req).hasSuffix("recipe_collections") { return count(1) }
            return emptyServer(req)
        }
        let sync = SyncEngine(client: makeClient(transport), repository: repo)
        let report = try await sync.syncNow()
        #expect(report.warnings.contains { $0.contains("Incomplete ID list for recipes") })
        #expect(try repo.fetchRecipe(id: "local") != nil)
    }

    @Test("Empty snapshots pull again without using the later response timestamp as a cursor")
    func emptySnapshotKeepsRecipeCursorOpen() async throws {
        let repo = LibraryRepository(database: try CookYourBooksDatabase.inMemory())
        let emptyTable: MessagePackValue = .map(["cols": .array([]), "rows": .array([])])
        let transport = RoutingTransport { req in
            if path(req).contains("library-snapshot") {
                let meta = bodyString(req).contains("\"meta\"")
                let envelope: [String: MessagePackValue] = meta
                    ? ["schemaVersion": .int(1), "generatedAt": .string("2026-12-06T12:00:00Z"), "collections": emptyTable, "recipes": emptyTable]
                    : ["schemaVersion": .int(1), "recipeBodies": emptyTable]
                return HTTPResponse(statusCode: 200, body: MessagePackCodec.encode(.map(envelope)))
            }
            if path(req).hasSuffix("rest/v1/recipes") && !query(req).contains("updated_at=gte.") {
                return json([["id": "r1", "collection_id": "c1", "title": "Arrived during snapshot", "updated_at": "2026-12-06T11:59:59Z"]])
            }
            return emptyServer(req)
        }
        let sync = engine(transport, repo)
        #expect(try await sync.syncNow().usedSnapshot)
        #expect(try await sync.syncNow().recipesPulled == 1)
        #expect(try repo.fetchRecipe(id: "r1")?.recipe.title == "Arrived during snapshot")
        #expect(await transport.requests.filter { path($0).contains("library-snapshot") }.count == 2)
    }

    @Test("Malformed household membership leaves the existing cache available")
    func invalidMembershipCannotEvict() async throws {
        let repo = LibraryRepository(database: try CookYourBooksDatabase.inMemory())
        try repo.upsertCollectionsBatch([CollectionRecord(id: "hc", ownerId: "partner", title: "Shared", sharedWithHouseholdId: "hh-1")])
        let transport = RoutingTransport { req in
            if path(req).hasSuffix("household_members") { return json(["error": "not an array"]) }
            return emptyServer(req)
        }
        let report = try await engine(transport, repo, claims: ["sub": "user-42", "household_id": "hh-1"]).syncNow()
        #expect(report.warnings.contains { $0.contains("Household membership could not be refreshed") })
        #expect(try repo.fetchCollection(id: "hc") != nil)
    }

    @Test("Account database filenames stay isolated and preserve existing UUID filenames")
    func accountPathsAreLossless() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: dir) }
        let first = try CookYourBooksDatabase.open(directory: dir, accountId: "user/one")
        let second = try CookYourBooksDatabase.open(directory: dir, accountId: "user_one")
        let firstPath = try #require(first.path)
        #expect(first.path != second.path)
        #expect(URL(fileURLWithPath: firstPath).deletingLastPathComponent().path == dir.path)
        try first.checkpoint()

        let uuid = UUID()
        let existing = try CookYourBooksDatabase.open(path: dir.appending(path: "cyb_\(uuid.uuidString.lowercased()).sqlite").path)
        try LibraryRepository(database: existing).saveCollection(
            .personal(id: "c1", ownerId: uuid.uuidString, title: "Before update"), ownerId: uuid.uuidString
        )
        let reopened = try CookYourBooksDatabase.open(directory: dir, accountId: uuid.uuidString)
        #expect(reopened.path == existing.path)
        #expect(try LibraryRepository(database: reopened).fetchCollection(id: "c1")?.title == "Before update")
    }

    @Test("Delete reconciliation uses batched sync_entity_counts RPC without HEAD probes")
    func reconcilesDeletesViaBatchedCountsRPC() async throws {
        let db = try CookYourBooksDatabase.inMemory()
        let repo = LibraryRepository(database: db)
        try repo.upsertCollectionsBatch([CollectionRecord(id: "c1", ownerId: "user-42", title: "Mine")])
        try repo.upsertRecipeCardsBatch([
            RecipeRecord(id: "keep", collectionId: "c1", title: "Keep", ingredients: "[]", instructions: "[]"),
            RecipeRecord(id: "gone", collectionId: "c1", title: "Deleted remotely", ingredients: "[]", instructions: "[]"),
        ])
        try repo.saveSyncState(SyncStateRecord(topic: "recipes:user-42", highWaterTs: "2026-12-06T00:00:00Z", highWaterId: "z"))

        let transport = RoutingTransport { req in
            let p = path(req)
            if p.hasSuffix("rpc/sync_entity_counts") {
                return json([
                    "own": [
                        "recipe_collections": 1,
                        "recipes": 1,
                        "recipe_tags": 0,
                        "cooking_events": 0,
                        "multicook_sessions": 0,
                        "collection_notes": 0,
                        "conversion_rules": 0,
                    ],
                    "household": NSNull(),
                ] as [String: Any])
            }
            if p.hasSuffix("rest/v1/recipes"), query(req).contains("select=id") {
                return json([["id": "keep"]])
            }
            return emptyServer(req)
        }
        let report = try await SyncEngine(client: makeClient(transport), repository: repo).syncNow()
        #expect(report.rowsRemoved == 1)
        #expect(try repo.fetchRecipe(id: "gone") == nil)
        #expect(try repo.fetchRecipe(id: "keep") != nil)
        #expect(report.warnings.isEmpty)
        let reqs = await transport.requests
        #expect(reqs.filter { $0.method == "HEAD" }.isEmpty)
        #expect(reqs.filter { path($0).hasSuffix("rpc/sync_entity_counts") }.count == 1)
    }

    @Test("Embedding keyset pull uses smaller embeddingPageSize (250) to stay within statement timeout")
    func embeddingPullUsesSmallerPageSize() async throws {
        let db = try CookYourBooksDatabase.inMemory()
        let repo = LibraryRepository(database: db)
        try repo.saveSyncState(SyncStateRecord(topic: "recipes:user-42", highWaterTs: "2026-12-06T00:00:00Z", highWaterId: "z"))
        let transport = RoutingTransport { req in emptyServer(req) }
        _ = try await engine(transport, repo).syncNow()
        let embedReq = await transport.requests.first { path($0).hasSuffix("rest/v1/recipe_embeddings") }
        let q = try #require(embedReq.map(query))
        #expect(q.contains("limit=\(SyncEngine.embeddingPageSize)"))
        #expect(SyncEngine.embeddingPageSize == 250)
    }

}
