import CookYourBooksData
import CookYourBooksDomain
@testable import CookYourBooksSync
import Foundation
import Testing

private actor ParityMockTransport: HTTPTransport {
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

private func respond(_ obj: Any, status: Int = 200) -> HTTPResponse {
    HTTPResponse(statusCode: status, body: (try? JSONSerialization.data(withJSONObject: obj, options: [.fragmentsAllowed])) ?? Data())
}

private let testConfig = SupabaseConfig(url: URL(string: "https://example.supabase.co")!, anonKey: "anon")

private func makeClient(_ transport: ParityMockTransport, signedIn: Bool = true) -> SupabaseClient {
    SupabaseClient(
        config: testConfig,
        transport: transport,
        session: signedIn ? AuthSession(
            accessToken: "token", refreshToken: "refresh",
            expiresAt: Date().addingTimeInterval(3600), userId: "user-1"
        ) : nil
    )
}

private func bodyJSON(_ req: HTTPRequest) -> [String: Any] {
    guard let body = req.body, let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return [:] }
    return obj
}

private func query(_ url: URL) -> [String: String] {
    var out: [String: String] = [:]
    for item in URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [] { out[item.name] = item.value ?? "" }
    return out
}

/// Unsigned JWT with the given `sub` — enough for `JWTClaims.parse`.
private func fakeJWT(sub: String, email: String) -> String {
    let payload = try! JSONSerialization.data(withJSONObject: ["sub": sub, "email": email])
    return "eyJhbGciOiJIUzI1NiJ9.\(SupabaseClient.base64URLEncoded(payload)).sig"
}

@Suite("Google OAuth (PKCE)")
struct OAuthPKCETests {
    @Test func challengeIsBase64URLSHA256OfVerifier() {
        // Cross-checked with:
        //   printf %s <verifier> | openssl dgst -sha256 -binary | base64 | tr '+/' '-_' | tr -d '='
        let verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r7wW1gFWFOEjXk"
        #expect(SupabaseClient.pkceCodeChallenge(for: verifier) == "bwWFMyPfdG9qreDhH2lmftFx_dFeLDalzcT1gb_j68g")
    }

    @Test func portableSHA256MatchesKnownDigests() {
        func hex(_ bytes: [UInt8]) -> String { bytes.map { String(format: "%02x", $0) }.joined() }
        #expect(hex(PortableSHA256.hash([])) == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        #expect(hex(PortableSHA256.hash(Array("abc".utf8))) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        // Two-block message (56 bytes forces padding into a second block).
        let two = Array("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq".utf8)
        #expect(hex(PortableSHA256.hash(two)) == "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1")
    }

    @Test func verifierIsUnpaddedBase64URLWithinSpecLength() {
        let a = SupabaseClient.makePKCECodeVerifier()
        let b = SupabaseClient.makePKCECodeVerifier()
        #expect(a != b)
        #expect((43...128).contains(a.count))
        let allowed = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        #expect(a.allSatisfy { allowed.contains($0) })
    }

    @Test func authorizeURLMatchesGoTrueContract() {
        let client = SupabaseClient(config: testConfig, transport: ParityMockTransport { _ in respond([:]) })
        let verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r7wW1gFWFOEjXk"
        let request = client.makeOAuthRequest(provider: .google, codeVerifier: verifier)
        #expect(request.authorizeURL.host == "example.supabase.co")
        #expect(request.authorizeURL.path == "/auth/v1/authorize")
        let q = query(request.authorizeURL)
        #expect(q["provider"] == "google")
        #expect(q["redirect_to"] == "cookyourbooks://auth/callback")
        #expect(q["code_challenge"] == "bwWFMyPfdG9qreDhH2lmftFx_dFeLDalzcT1gb_j68g")
        #expect(q["code_challenge_method"]?.lowercased() == "s256")
        #expect(q["scopes"] == nil)
        #expect(request.codeVerifier == verifier)
        #expect(request.callbackURLScheme == "cookyourbooks")
    }

    @Test func callbackParsingHandlesCodeErrorsAndForeignURLs() throws {
        #expect(try SupabaseClient.oauthAuthCode(fromCallback: URL(string: "cookyourbooks://auth/callback?code=abc-123")!) == "abc-123")
        #expect(throws: OAuthFlowError.provider(code: "access_denied", description: "User cancelled")) {
            try SupabaseClient.oauthAuthCode(fromCallback: URL(string: "cookyourbooks://auth/callback?error=access_denied&error_description=User%20cancelled")!)
        }
        #expect(throws: OAuthFlowError.provider(code: "server_error", description: "boom")) {
            try SupabaseClient.oauthAuthCode(fromCallback: URL(string: "cookyourbooks://auth/callback#error=server_error&error_description=boom")!)
        }
        #expect(throws: OAuthFlowError.missingCode) {
            try SupabaseClient.oauthAuthCode(fromCallback: URL(string: "cookyourbooks://auth/callback")!)
        }
        #expect(throws: OAuthFlowError.unexpectedCallback) {
            try SupabaseClient.oauthAuthCode(fromCallback: URL(string: "cookyourbooks://auth/recovery?code=abc")!)
        }
        #expect(throws: OAuthFlowError.unexpectedCallback) {
            try SupabaseClient.oauthAuthCode(fromCallback: URL(string: "https://evil.example/auth/callback?code=abc")!)
        }
    }

    @Test func pkceExchangePostsAuthCodeAndInstallsSession() async throws {
        let token = fakeJWT(sub: "google-user", email: "cook@example.com")
        let transport = ParityMockTransport { _ in
            respond(["access_token": token, "refresh_token": "r-1", "expires_in": 3600,
                     "user": ["id": "google-user", "email": "cook@example.com"]])
        }
        let client = makeClient(transport, signedIn: false)
        let request = client.makeOAuthRequest(provider: .google, codeVerifier: "verifier-xyz")
        let session = try await client.completeOAuth(
            callbackURL: URL(string: "cookyourbooks://auth/callback?code=auth-code-1")!, request: request
        )
        #expect(session.userId == "google-user")
        #expect(session.email == "cook@example.com")
        #expect(session.refreshToken == "r-1")
        #expect(await client.session == session)

        let req = try #require(await transport.requests.first)
        #expect(req.method == "POST")
        #expect(req.url.path == "/auth/v1/token")
        #expect(query(req.url)["grant_type"] == "pkce")
        #expect(req.headers["apikey"] == "anon")
        #expect(req.headers["Authorization"] == nil)
        #expect(bodyJSON(req) as? [String: String] == ["auth_code": "auth-code-1", "code_verifier": "verifier-xyz"])
    }

    @Test func pkceExchangeRejectsTokenlessResponse() async {
        let client = makeClient(ParityMockTransport { _ in respond(["user": ["id": "u"]]) }, signedIn: false)
        await #expect(throws: SupabaseError.self) {
            try await client.exchangeCodeForSession(authCode: "c", codeVerifier: "v")
        }
        #expect(await client.session == nil)
    }
}

@Suite("Discover: reports, shared recipes, ToS status")
struct DiscoverParityTests {
    // MARK: Reports

    @Test func reportPublicCollectionInsertsReportRow() async throws {
        let transport = ParityMockTransport { _ in HTTPResponse(statusCode: 201) }
        let client = makeClient(transport)
        try await client.reportPublicCollection(collectionId: "c-1", reason: .copyright, details: "  Scanned from my book.  ")
        try await client.reportPublicCollection(collectionId: "c-2", reason: .spam, details: "   ")

        let reqs = await transport.requests
        #expect(reqs.count == 2)
        #expect(reqs[0].method == "POST")
        #expect(reqs[0].url.path == "/rest/v1/reports")
        #expect(reqs[0].headers["Prefer"] == "return=minimal")
        let first = bodyJSON(reqs[0])
        #expect(first["reporter_id"] as? String == "user-1")
        #expect(first["target_type"] as? String == "COLLECTION")
        #expect(first["target_id"] as? String == "c-1")
        #expect(first["reason"] as? String == "COPYRIGHT")
        #expect(first["message"] as? String == "Scanned from my book.")
        #expect(bodyJSON(reqs[1])["message"] is NSNull)
        #expect(bodyJSON(reqs[1])["reason"] as? String == "SPAM")
    }

    @Test func reportReasonsMatchServerCheckConstraint() {
        #expect(ContentReportReason.allCases.map(\.rawValue) == ["SPAM", "OFF_TOPIC", "OFFENSIVE", "COPYRIGHT", "OTHER"])
    }

    @Test func reportRequiresSignIn() async {
        let transport = ParityMockTransport { _ in HTTPResponse(statusCode: 201) }
        let client = makeClient(transport, signedIn: false)
        await #expect(throws: SupabaseError.self) {
            try await client.reportPublicCollection(collectionId: "c-1", reason: .spam)
        }
        #expect(await transport.requests.isEmpty)
    }

    @Test func reportRateLimitMessageSurfaces() async {
        let client = makeClient(ParityMockTransport { _ in
            respond(["message": "Too many reports in the last 24 hours. Please try again later."], status: 400)
        })
        await #expect {
            try await client.reportPublicCollection(collectionId: "c-1", reason: .other)
        } throws: { error in
            supabaseUserMessage(error) == "Too many reports in the last 24 hours. Please try again later."
        }
    }

    // MARK: Shared recipe

    static let recipeId = "0f8fad5b-d9cb-469f-a165-70867728950e"

    static func sharedRoute(_ req: HTTPRequest) -> HTTPResponse {
        switch req.url.path {
        case "/rest/v1/recipes":
            return respond([[
                "id": recipeId, "collection_id": "coll-9", "title": "Shakshuka",
                "servings_amount": 4, "servings_description": "people", "notes": "Use ripe tomatoes.",
                "page_numbers": [12, 13], "starred": true, "has_content": true,
                "ingredients": [
                    ["id": "i1", "type": "VAGUE", "name": "salt", "description": "to taste"],
                ],
                "instructions": [
                    ["id": "s1", "stepNumber": 1, "text": "Simmer the sauce.", "ingredientRefs": [["ingredientId": "i1"]]],
                ],
                "updated_at": "2026-07-01T00:00:00+00:00",
            ]])
        case "/rest/v1/recipe_collections":
            return respond([[
                "id": "coll-9", "title": "Weeknight", "source_type": "PERSONAL",
                "author": NSNull(), "site_name": NSNull(), "is_public": true,
            ]])
        default:
            return respond([], status: 404)
        }
    }

    @Test func fetchSharedRecipeReadsRecipeThenCollectionAnonymously() async throws {
        let transport = ParityMockTransport(route: Self.sharedRoute)
        let client = makeClient(transport, signedIn: false)
        let shared = try #require(try await client.fetchSharedRecipe(id: Self.recipeId.uppercased()))
        #expect(shared.recipe.id == Self.recipeId)
        #expect(shared.recipe.title == "Shakshuka")
        #expect(shared.recipe.servings?.amount == 4)
        #expect(shared.recipe.pageNumbers == [12, 13])
        #expect(shared.recipe.ingredients.map(\.name) == ["salt"])
        #expect(shared.recipe.instructions.first?.text == "Simmer the sauce.")
        #expect(shared.recipe.starred == false)
        #expect(shared.collectionId == "coll-9")
        #expect(shared.collection?.title == "Weeknight")
        #expect(shared.collection?.isPublic == true)

        let reqs = await transport.requests
        #expect(reqs.map(\.url.path) == ["/rest/v1/recipes", "/rest/v1/recipe_collections"])
        #expect(query(reqs[0].url)["id"] == "eq.\(Self.recipeId)")
        #expect(query(reqs[0].url)["select"] == "*")
        #expect(query(reqs[1].url)["select"] == "id,title,source_type,author,site_name,is_public")
        #expect(query(reqs[1].url)["id"] == "eq.coll-9")
        #expect(reqs.allSatisfy { $0.headers["Authorization"] == nil && $0.headers["apikey"] == "anon" })
    }

    @Test func fetchSharedRecipeSendsBearerWhenSignedIn() async throws {
        let transport = ParityMockTransport(route: Self.sharedRoute)
        _ = try await makeClient(transport).fetchSharedRecipe(id: Self.recipeId)
        #expect(await transport.requests.allSatisfy { $0.headers["Authorization"] == "Bearer token" })
    }

    @Test func fetchSharedRecipeReturnsNilForInvisibleOrInvalidIds() async throws {
        let transport = ParityMockTransport { _ in respond([]) }
        let client = makeClient(transport, signedIn: false)
        #expect(try await client.fetchSharedRecipe(id: Self.recipeId) == nil)
        #expect(try await client.fetchSharedRecipe(id: "not-a-uuid") == nil)
        #expect(try await client.fetchSharedRecipe(id: "../recipes?select=*") == nil)
        #expect(await transport.requests.count == 1)
    }

    @Test func saveSharedRecipeCreatesSavedRecipesCollectionOnce() async throws {
        let client = makeClient(ParityMockTransport(route: Self.sharedRoute))
        let shared = try #require(try await client.fetchSharedRecipe(id: Self.recipeId))
        let repo = LibraryRepository(database: try CookYourBooksDatabase.inMemory())

        let first = try SupabaseClient.saveSharedRecipeToLibrary(shared, ownerId: "user-1", into: repo)
        #expect(first.createdCollection)
        #expect(first.recipeId != Self.recipeId)
        let coll = try #require(try repo.fetchCollection(id: first.collectionId))
        #expect(coll.title == "Saved recipes")
        #expect(coll.sourceType == .personal)

        let saved = try #require(try repo.fetchRecipe(id: first.recipeId))
        #expect(saved.collectionId == first.collectionId)
        #expect(saved.recipe.title == "Shakshuka")
        #expect(saved.recipe.parentRecipeId == Self.recipeId)
        #expect(saved.recipe.notes == "Use ripe tomatoes.")
        #expect(saved.recipe.ingredients.first?.id != "i1")
        #expect(saved.recipe.instructions.first?.ingredientRefs.first?.ingredientId == saved.recipe.ingredients.first?.id)

        let second = try SupabaseClient.saveSharedRecipeToLibrary(shared, ownerId: "user-1", into: repo)
        #expect(!second.createdCollection)
        #expect(second.collectionId == first.collectionId)
        #expect(second.recipeId != first.recipeId)

        let kinds = try repo.listPendingOutbox().map(\.kind)
        #expect(kinds.filter { $0 == OutboxKind.collectionSave.rawValue }.count == 1)
        #expect(kinds.filter { $0 == OutboxKind.recipeSave.rawValue }.count == 2)
    }

    @Test func saveSharedRecipeNeverReusesPublicSavedRecipesCollection() async throws {
        let client = makeClient(ParityMockTransport(route: Self.sharedRoute))
        let shared = try #require(try await client.fetchSharedRecipe(id: Self.recipeId))
        let repo = LibraryRepository(database: try CookYourBooksDatabase.inMemory())
        let published = RecipeCollection.personal(
            ownerId: "user-1", title: SupabaseClient.savedRecipesCollectionTitle, isPublic: true
        )
        try repo.saveCollection(published, ownerId: "user-1")

        let first = try SupabaseClient.saveSharedRecipeToLibrary(shared, ownerId: "user-1", into: repo)
        #expect(first.createdCollection)
        #expect(first.collectionId != published.id)
        let coll = try #require(try repo.fetchCollection(id: first.collectionId))
        #expect(coll.title == SupabaseClient.savedRecipesCollectionTitle)
        #expect(!coll.isPublic)
        #expect(try repo.fetchRecipe(id: first.recipeId)?.collectionId == first.collectionId)

        // The private one is reused from now on; the public one stays untouched.
        let second = try SupabaseClient.saveSharedRecipeToLibrary(shared, ownerId: "user-1", into: repo)
        #expect(!second.createdCollection)
        #expect(second.collectionId == first.collectionId)
        #expect(try repo.listCollectionSummaries(ownerId: "user-1", includeHousehold: false)
            .first { $0.id == published.id }?.recipeCount == 0)
    }

    @Test func saveSharedRecipeIntoChosenCollectionRequiresOwnership() async throws {
        let client = makeClient(ParityMockTransport(route: Self.sharedRoute))
        let shared = try #require(try await client.fetchSharedRecipe(id: Self.recipeId))
        let repo = LibraryRepository(database: try CookYourBooksDatabase.inMemory())
        let mine = RecipeCollection.personal(ownerId: "user-1", title: "Dinners")
        try repo.saveCollection(mine, ownerId: "user-1")

        let saved = try SupabaseClient.saveSharedRecipeToLibrary(shared, ownerId: "user-1", into: repo, targetCollectionId: mine.id)
        #expect(saved.collectionId == mine.id)
        #expect(!saved.createdCollection)
        #expect(throws: SupabaseError.self) {
            try SupabaseClient.saveSharedRecipeToLibrary(shared, ownerId: "someone-else", into: repo, targetCollectionId: mine.id)
        }
    }

    // MARK: ToS status

    @Test func fetchTosStatusComparesProfileWithServerVersion() async throws {
        let transport = ParityMockTransport { req in
            switch req.url.path {
            case "/rest/v1/profiles": respond([["tos_version": 1, "tos_accepted_at": "2026-06-06T00:00:00+00:00"]])
            case "/rest/v1/rpc/current_tos_version": respond(2)
            default: respond([], status: 404)
            }
        }
        let status = try await makeClient(transport).fetchTosStatus()
        #expect(status.acceptedVersion == 1)
        #expect(status.currentVersion == 2)
        #expect(!status.isCurrent)
        #expect(status.acceptedAt == "2026-06-06T00:00:00+00:00")
        let profileReq = try #require(await transport.requests.first)
        #expect(query(profileReq.url)["id"] == "eq.user-1")
    }

    @Test func fetchTosStatusFallsBackToBundledVersion() async throws {
        let transport = ParityMockTransport { req in
            req.url.path == "/rest/v1/profiles" ? respond([["tos_version": 0, "tos_accepted_at": NSNull()]]) : respond([:], status: 500)
        }
        let status = try await makeClient(transport).fetchTosStatus()
        #expect(status.currentVersion == SupabaseClient.currentTosVersion)
        #expect(!status.isCurrent)
    }
}
