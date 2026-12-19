import CookYourBooksSync
import Foundation
import Testing

/// Records every request; a routing closure picks the response.
private actor CoversMockTransport: HTTPTransport {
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

private func makeClient(_ transport: CoversMockTransport) -> SupabaseClient {
    SupabaseClient(
        config: SupabaseConfig(url: URL(string: "https://example.supabase.co")!, anonKey: "anon"),
        transport: transport,
        session: AuthSession(
            accessToken: "token",
            refreshToken: "refresh",
            expiresAt: Date().addingTimeInterval(3600),
            userId: "user-1"
        )
    )
}

private func bodyJSON(_ req: HTTPRequest) -> [String: Any] {
    guard let body = req.body, let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return [:] }
    return obj
}

private func query(_ req: HTTPRequest) -> [String: String] {
    let items = URLComponents(url: req.url, resolvingAgainstBaseURL: false)?.queryItems ?? []
    var out: [String: String] = [:]
    for item in items { out[item.name] = item.value ?? "" }
    return out
}

@Suite("AI covers + settings parity Supabase APIs")
struct CoversAndSettingsTests {
    // MARK: Covers

    @Test func generateCoversEnqueuesForCollectionThenKicks() async throws {
        let transport = CoversMockTransport { req in
            if req.url.path.hasSuffix("/rpc/cover_jobs_enqueue") { return respond(3) }
            if req.url.path.hasSuffix("/rpc/cover_kick") { return respond(NSNull()) }
            return respond([], status: 404)
        }
        let queued = try await makeClient(transport).generateCovers(scope: .collection, targetId: "col-1")
        #expect(queued == 3)
        let reqs = await transport.requests
        #expect(reqs.map(\.url.lastPathComponent) == ["cover_jobs_enqueue", "cover_kick"])
        let body = bodyJSON(reqs[0])
        #expect(body["p_scope"] as? String == "collection")
        #expect(body["p_target_id"] as? String == "col-1")
        #expect(reqs.allSatisfy { $0.method == "POST" })
    }

    @Test func libraryScopeOmitsTargetAndSkipsKickWhenNothingQueued() async throws {
        let transport = CoversMockTransport { req in
            if req.url.path.hasSuffix("/rpc/cover_jobs_enqueue") { return respond(0) }
            return respond(NSNull())
        }
        let queued = try await makeClient(transport).generateCovers(scope: .library)
        #expect(queued == 0)
        let reqs = await transport.requests
        #expect(reqs.count == 1)
        let body = bodyJSON(reqs[0])
        #expect(body["p_scope"] as? String == "library")
        #expect(body["p_target_id"] == nil)
    }

    @Test func targetedScopesRequireAnId() async {
        let transport = CoversMockTransport { _ in respond(1) }
        await #expect(throws: SupabaseError.self) {
            _ = try await makeClient(transport).enqueueCoverJobs(scope: .recipe, targetId: nil)
        }
        #expect(await transport.requests.isEmpty)
    }

    @Test func kickMapsWorkerNotConfigured() async throws {
        let transport = CoversMockTransport { req in
            if req.url.path.hasSuffix("/rpc/collection_cover_enqueue") { return respond(1) }
            return respond([
                "code": "P0001",
                "message": "COVER_WORKER_NOT_CONFIGURED: add import_worker_config to Vault",
            ], status: 400)
        }
        do {
            try await makeClient(transport).enqueueCollectionCover(collectionId: "col-9")
            Issue.record("expected workerNotConfigured")
        } catch let error as CoverJobError {
            guard case .workerNotConfigured(let message) = error else { return }
            #expect(message.contains("COVER_WORKER_NOT_CONFIGURED"))
        }
        let reqs = await transport.requests
        #expect(reqs.map(\.url.lastPathComponent) == ["collection_cover_enqueue", "cover_kick"])
        #expect(bodyJSON(reqs[0])["p_collection_id"] as? String == "col-9")
    }

    @Test func coverJobProgressCountsStatusesWithExactHeadCounts() async throws {
        // Counts past PostgREST's 1,000-row max_rows must survive.
        let totals = ["PENDING": 1_500, "CLAIMED": 3, "DONE": 2_048, "FAILED": 7]
        let transport = CoversMockTransport { req in
            #expect(req.url.path.hasSuffix("/recipe_cover_jobs"))
            #expect(req.method == "HEAD")
            #expect(req.headers["Prefer"] == "count=exact")
            let status = query(req)["status"] ?? ""
            #expect(status.hasPrefix("eq."))
            let total = totals[String(status.dropFirst(3))] ?? -1
            return HTTPResponse(statusCode: 200, headers: ["Content-Range": "0-0/\(total)"])
        }
        let progress = try await makeClient(transport).fetchCoverJobProgress()
        #expect(progress == CoverJobProgress(pending: 1_500, claimed: 3, done: 2_048, failed: 7))
        #expect(progress.inFlight == 1_503)
        let statuses = await transport.requests.compactMap { query($0)["status"] }
        #expect(Set(statuses) == ["eq.PENDING", "eq.CLAIMED", "eq.DONE", "eq.FAILED"])
        #expect(statuses.count == 4)
    }

    // MARK: Prefs

    @Test func rewriteAndRemixPrefsRoundTrip() async throws {
        let transport = CoversMockTransport { req in
            let path = req.url.path
            if path.hasSuffix("/user_rewrite_prefs") {
                return respond([["provider": "openai-compatible", "model": "gpt-4o-mini", "prompt": "P"]])
            }
            if path.hasSuffix("/user_remix_prefs") { return respond([]) }
            return respond(NSNull())
        }
        let client = makeClient(transport)
        let rewrite = try #require(try await client.fetchUserRewritePrefs())
        #expect(rewrite.provider == .openAICompatible)
        #expect(rewrite.model == "gpt-4o-mini")
        #expect(try await client.fetchUserRemixPrefs() == nil)

        try await client.setUserRewritePrefs(AIJobPrefs(provider: .gemini, model: "  gemini-2.5-flash ", prompt: " keep spaces "))
        try await client.setUserRemixPrefs(AIJobPrefs(provider: .openAICompatible, model: "gpt-4o-mini", prompt: ""))
        let reqs = await transport.requests
        let rewriteSet = try #require(reqs.first { $0.url.lastPathComponent == "user_rewrite_prefs_set" })
        #expect(bodyJSON(rewriteSet)["p_provider"] as? String == "gemini")
        #expect(bodyJSON(rewriteSet)["p_model"] as? String == "gemini-2.5-flash")
        #expect(bodyJSON(rewriteSet)["p_prompt"] as? String == " keep spaces ")
        let remixSet = try #require(reqs.first { $0.url.lastPathComponent == "user_remix_prefs_set" })
        #expect(bodyJSON(remixSet)["p_provider"] as? String == "openai-compatible")
        #expect(bodyJSON(remixSet)["p_prompt"] as? String == "")
    }

    @Test func coverPrefsRoundTrip() async throws {
        let transport = CoversMockTransport { req in
            if req.url.path.hasSuffix("/user_cover_prefs") {
                return respond([["model": "", "prompt": "", "updated_at": "2026-07-01T00:00:00Z"]])
            }
            return respond(NSNull())
        }
        let client = makeClient(transport)
        let prefs = try #require(try await client.fetchUserCoverPrefs())
        #expect(prefs.effectiveModel == AISettingsDefaults.coverModel)
        #expect(prefs.effectivePrompt == AISettingsDefaults.coverPrompt)
        #expect(prefs.updatedAt == "2026-07-01T00:00:00Z")

        try await client.setUserCoverPrefs(model: " my-image-model ", prompt: "RECIPE NAME")
        let set = try #require(await transport.requests.last)
        #expect(set.url.lastPathComponent == "user_cover_prefs_set")
        #expect(bodyJSON(set)["p_model"] as? String == "my-image-model")
        #expect(bodyJSON(set)["p_prompt"] as? String == "RECIPE NAME")
        #expect(bodyJSON(set)["p_provider"] == nil)
    }

    @Test func defaultPromptsCarryTheirTemplateTokens() {
        #expect(AISettingsDefaults.coverPrompt.contains("RECIPE NAME"))
        #expect(AISettingsDefaults.coverPrompt.contains("<INGREDIENTS>"))
        #expect(AISettingsDefaults.coverPrompt.contains("<INSTRUCTIONS>"))
        #expect(AISettingsDefaults.rewritePrompt.hasPrefix("You are a cooking assistant."))
        #expect(AISettingsDefaults.rewritePrompt.contains("\"simplifiedSteps\""))
        #expect(AISettingsDefaults.remixPrompt.contains("Return exactly ONE recipe"))
    }

    // MARK: Fallback model (per-device)

    @Test func fallbackPrefsMirrorWebLocalStorageShape() throws {
        let suite = "cyb.tests.fallback.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        // Unset → defaults, which resolve to an OpenAI-compatible fallback.
        let initial = FallbackModelPrefs.load(from: defaults)
        #expect(initial == .default)
        #expect(initial.resolved?.provider == .openaiCompatible)
        #expect(initial.resolved?.model == "gpt-5.4")
        #expect(initial.resolved?.endpoint == "default")

        FallbackModelPrefs(provider: .openaiCompatible, model: " ", endpoint: " openrouter ").save(to: defaults)
        let raw = try #require(defaults.string(forKey: FallbackModelPrefs.storageKey))
        let json = try #require(try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: String])
        #expect(json == ["provider": "openai-compatible", "model": " ", "endpoint": " openrouter "])
        let reloaded = FallbackModelPrefs.load(from: defaults)
        #expect(reloaded.resolved?.model == "gpt-5.4")
        #expect(reloaded.resolved?.endpoint == "openrouter")

        // Gemini never carries an endpoint; "none" resolves to nil.
        FallbackModelPrefs(provider: .gemini, model: "gemini-2.5-pro", endpoint: "x").save(to: defaults)
        #expect(FallbackModelPrefs.load(from: defaults).resolved?.endpoint == "default")
        FallbackModelPrefs(provider: nil, model: "").save(to: defaults)
        #expect(FallbackModelPrefs.load(from: defaults).resolved == nil)

        // Pre-endpoint blobs and junk providers decode tolerantly, like the web.
        defaults.set(#"{"provider":"gemini","model":"m"}"#, forKey: FallbackModelPrefs.storageKey)
        #expect(FallbackModelPrefs.load(from: defaults) == FallbackModelPrefs(provider: "gemini", model: "m", endpoint: ""))
        defaults.set(#"{"provider":"anthropic","model":7}"#, forKey: FallbackModelPrefs.storageKey)
        #expect(FallbackModelPrefs.load(from: defaults) == FallbackModelPrefs(provider: "", model: "", endpoint: ""))
        defaults.set("not json", forKey: FallbackModelPrefs.storageKey)
        #expect(FallbackModelPrefs.load(from: defaults).resolved == nil)
    }

    @Test func fallbackLoadStoredDistinguishesUnsetFromExplicitNone() throws {
        let suite = "cyb.tests.fallback.stored.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        // Nothing stored → nil, so callers may apply the default fallback.
        #expect(FallbackModelPrefs.loadStored(from: defaults) == nil)
        #expect(FallbackModelPrefs.default.isExplicitlyDisabled == false)

        // Explicit "None" → non-nil and disabled; must not resolve to a default.
        FallbackModelPrefs(provider: nil, model: "").save(to: defaults)
        let none = try #require(FallbackModelPrefs.loadStored(from: defaults))
        #expect(none.isExplicitlyDisabled)
        #expect(none.resolved == nil)

        // A real choice round-trips.
        FallbackModelPrefs(provider: .gemini, model: "gemini-2.5-pro").save(to: defaults)
        let gemini = try #require(FallbackModelPrefs.loadStored(from: defaults))
        #expect(gemini.isExplicitlyDisabled == false)
        #expect(gemini.resolved?.provider == .gemini)

        // Unreadable blobs are treated as explicit "none", never as unset.
        defaults.set("not json", forKey: FallbackModelPrefs.storageKey)
        #expect(FallbackModelPrefs.loadStored(from: defaults)?.isExplicitlyDisabled == true)
    }

    // MARK: OCR storage

    @Test func clearAllImportStorageChunksBucketRemoval() async throws {
        let paths = (0..<1203).map { "user-1/batch/pages/\($0).jpg" } + [""]
        let transport = CoversMockTransport { req in
            if req.url.path.hasSuffix("/rpc/clear_my_import_storage") { return respond(paths) }
            if req.url.path.hasSuffix("/storage/v1/object/imports") { return respond([]) }
            return respond([], status: 404)
        }
        let removed = try await makeClient(transport).clearAllMyImportStorage()
        #expect(removed == 1203)
        let reqs = await transport.requests
        let rpc = try #require(reqs.first)
        #expect(bodyJSON(rpc)["p_scope"] as? String == "all")
        #expect(bodyJSON(rpc)["p_id"] is NSNull)
        let deletes = reqs.dropFirst()
        #expect(deletes.allSatisfy { $0.method == "DELETE" })
        #expect(deletes.map { (bodyJSON($0)["prefixes"] as? [String])?.count ?? 0 } == [500, 500, 203])
    }

    @Test func clearAllImportStorageReportsPartialFailure() async throws {
        let paths = (0..<600).map { "p\($0).jpg" }
        let transport = CoversMockTransport { req in
            if req.url.path.hasSuffix("/rpc/clear_my_import_storage") { return respond(paths) }
            let count = (bodyJSON(req)["prefixes"] as? [String])?.count ?? 0
            return count == 100 ? respond(["message": "boom"], status: 500) : respond([])
        }
        do {
            _ = try await makeClient(transport).clearAllMyImportStorage()
            Issue.record("expected a partial-failure error")
        } catch {
            #expect(error.localizedDescription.contains("Cleared 500 of 600"))
        }
    }

    @Test func clearAllImportStorageWithNothingStoredSkipsBucket() async throws {
        let transport = CoversMockTransport { _ in respond([]) }
        #expect(try await makeClient(transport).clearAllMyImportStorage() == 0)
        #expect(await transport.requests.count == 1)
    }
}
