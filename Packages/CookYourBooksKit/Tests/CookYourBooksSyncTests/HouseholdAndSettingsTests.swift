import CookYourBooksSync
import Foundation
import Testing

/// Records every request; a routing closure picks the response.
private actor SettingsMockTransport: HTTPTransport {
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

private func makeClient(_ transport: SettingsMockTransport, userId: String = "user-1") -> SupabaseClient {
    SupabaseClient(
        config: SupabaseConfig(url: URL(string: "https://example.supabase.co")!, anonKey: "anon"),
        transport: transport,
        session: AuthSession(
            accessToken: "token",
            refreshToken: "refresh",
            expiresAt: Date().addingTimeInterval(3600),
            userId: userId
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

@Suite("Household & Settings Supabase APIs")
struct HouseholdAndSettingsTests {
    // MARK: Household

    @Test func fetchMyHouseholdHydratesMembersAndRole() async throws {
        let transport = SettingsMockTransport { req in
            let path = req.url.path
            if path.hasSuffix("/household_members") {
                return respond([
                    ["id": "m1", "household_id": "hh1", "user_id": "owner-9", "role": "OWNER",
                     "joined_at": "2026-07-01T00:00:00+00:00", "left_at": NSNull(), "attested_tos_version": 1,
                     "library_shared": true, "library_share_attested_at": NSNull(), "library_share_attestation": NSNull()],
                    ["id": "m2", "household_id": "hh1", "user_id": "user-1", "role": "MEMBER",
                     "joined_at": "2026-07-02T00:00:00+00:00", "left_at": NSNull(), "attested_tos_version": 1,
                     "library_shared": false, "library_share_attested_at": NSNull(), "library_share_attestation": NSNull()],
                ])
            }
            if path.hasSuffix("/households") {
                return respond([["id": "hh1", "name": "The Bells", "owner_id": "owner-9", "max_members": 6,
                                 "created_at": "2026-07-01T00:00:00+00:00", "updated_at": "2026-07-01T00:00:00+00:00"]])
            }
            if path.hasSuffix("/profiles") {
                return respond([["id": "owner-9", "display_name": "Pat"], ["id": "user-1", "display_name": NSNull()]])
            }
            return respond([], status: 404)
        }
        let client = makeClient(transport)
        let hh = try #require(try await client.fetchMyHousehold())
        #expect(hh.household.name == "The Bells")
        #expect(hh.role == .member)
        #expect(hh.libraryShared == false)
        #expect(hh.isOwner == false)
        #expect(hh.members.map(\.userId) == ["owner-9", "user-1"])
        #expect(hh.members[0].label == "Pat")
        #expect(hh.members[1].label.hasPrefix("Member "))

        let reqs = await transport.requests
        #expect(query(reqs[0])["left_at"] == "is.null")
        #expect(query(reqs[1])["id"] == "eq.hh1")
        #expect(query(reqs[2])["id"] == "in.(owner-9,user-1)")
        #expect(reqs.allSatisfy { $0.headers["Authorization"] == "Bearer token" })
    }

    @Test func fetchMyHouseholdReturnsNilWhenNotAMember() async throws {
        let transport = SettingsMockTransport { _ in respond([]) }
        let client = makeClient(transport)
        #expect(try await client.fetchMyHousehold() == nil)
        #expect(await transport.requests.count == 1)
    }

    @Test func householdMutationsUseWebRpcContract() async throws {
        let transport = SettingsMockTransport { req in
            switch req.url.lastPathComponent {
            case "create_household": respond("hh-new")
            case "invite_to_household": respond("tok-abc")
            case "accept_household_invite": respond("hh-joined")
            default: HTTPResponse(statusCode: 204)
            }
        }
        let client = makeClient(transport)
        #expect(try await client.createHousehold(name: "Kitchen") == "hh-new")
        #expect(try await client.createHouseholdInvite(householdId: "hh-new") == "tok-abc")
        #expect(try await client.acceptHouseholdInvite(token: "tok-abc") == "hh-joined")
        try await client.leaveHousehold()
        try await client.removeHouseholdMember(userId: "u-2")
        try await client.deleteHousehold(householdId: "hh-new")
        try await client.revokeHouseholdInvite(inviteId: "inv-1")

        let reqs = await transport.requests
        #expect(reqs.map { $0.url.path } == [
            "/rest/v1/rpc/create_household",
            "/rest/v1/rpc/invite_to_household",
            "/rest/v1/rpc/accept_household_invite",
            "/rest/v1/rpc/leave_household",
            "/rest/v1/rpc/remove_household_member",
            "/rest/v1/rpc/delete_household",
            "/rest/v1/rpc/revoke_household_invite",
        ])
        #expect(reqs.allSatisfy { $0.method == "POST" })
        #expect(bodyJSON(reqs[0])["p_name"] as? String == "Kitchen")
        #expect(bodyJSON(reqs[1])["p_household_id"] as? String == "hh-new")
        #expect(bodyJSON(reqs[2])["p_token"] as? String == "tok-abc")
        #expect(bodyJSON(reqs[3]).isEmpty)
        #expect(bodyJSON(reqs[4])["p_user_id"] as? String == "u-2")
        #expect(bodyJSON(reqs[5])["p_household_id"] as? String == "hh-new")
        #expect(bodyJSON(reqs[6])["p_invite_id"] as? String == "inv-1")
    }

    @Test func setLibrarySharingAcceptsTosAndRetries() async throws {
        let attempts = Counter()
        let transport = SettingsMockTransport { req in
            if req.url.lastPathComponent == "set_library_sharing", attempts.next() == 0 {
                return respond(["code": "P0001", "message": "TOS_NOT_ACCEPTED: accept the current terms"], status: 400)
            }
            return HTTPResponse(statusCode: 204)
        }
        let client = makeClient(transport)
        try await client.setLibrarySharing(householdId: "hh1", enabled: true, attestation: "mine", acceptTosIfNeeded: true)

        let reqs = await transport.requests
        #expect(reqs.map { $0.url.lastPathComponent } == ["set_library_sharing", "accept_tos", "set_library_sharing"])
        let first = bodyJSON(reqs[0])
        #expect(first["p_household_id"] as? String == "hh1")
        #expect(first["p_enabled"] as? Bool == true)
        #expect(first["p_attestation"] as? String == "mine")
        #expect(bodyJSON(reqs[1])["p_version"] as? Int == currentTosVersion)
    }

    @Test func setLibrarySharingSurfacesTosErrorWithoutConsent() async throws {
        let transport = SettingsMockTransport { _ in
            respond(["code": "P0001", "message": "TOS_NOT_ACCEPTED: accept the current terms"], status: 400)
        }
        let client = makeClient(transport)
        do {
            try await client.setLibrarySharing(householdId: "hh1", enabled: false)
            Issue.record("expected TOS error")
        } catch {
            #expect(isTosNotAcceptedError(error))
            #expect(supabaseUserMessage(error).hasPrefix("TOS_NOT_ACCEPTED"))
        }
        let reqs = await transport.requests
        #expect(reqs.count == 1)
        // Disabling sends no attestation key at all (web passes `undefined`).
        #expect(bodyJSON(reqs[0])["p_attestation"] == nil)
    }

    @Test func auditLogAndInvitePreviewDecode() async throws {
        let transport = SettingsMockTransport { req in
            if req.url.lastPathComponent == "preview_household_invite" {
                return respond([["household_id": "hh1", "household_name": "Bells", "invited_by_name": "Pat",
                                 "expires_at": "2099-01-01T00:00:00+00:00", "revoked": false, "used": false]])
            }
            return respond([["id": "a1", "actor_id": "user-1", "action": "household.join", "target_type": "household",
                             "target_id": "hh1", "household_id": "hh1", "metadata": ["via": "invite", "n": 2],
                             "created_at": "2026-07-08T12:00:00.123456+00:00"]])
        }
        let client = makeClient(transport)
        let preview = try #require(try await client.previewHouseholdInvite(token: "tok"))
        #expect(preview.householdName == "Bells")
        #expect(!preview.isExpired)
        let log = try await client.listAuditLog(limit: 25)
        #expect(log.first?.action == "household.join")
        #expect(log.first?.metadata["via"] == .string("invite"))
        #expect(log.first?.metadata["n"] == .number(2))
        let reqs = await transport.requests
        #expect(query(reqs[1])["limit"] == "25")
        #expect(query(reqs[1])["order"] == "created_at.desc")
    }

    // MARK: OCR

    @Test func ocrKeyRequestsMatchWebContract() async throws {
        let transport = SettingsMockTransport { req in
            switch req.url.lastPathComponent {
            case "user_ocr_keys":
                respond([
                    ["provider": "gemini", "endpoint": "default", "key_fingerprint": "…a1b2", "base_url": NSNull(),
                     "rotated_at": "2026-07-12T00:00:00+00:00"],
                    ["provider": "openai-compatible", "endpoint": "openrouter", "key_fingerprint": "…9z",
                     "base_url": "https://openrouter.ai/api/v1", "rotated_at": "2026-07-12T00:00:00+00:00"],
                ])
            case "ocr-key-test": respond(["ok": false, "reason": "auth", "message": "401"])
            default: HTTPResponse(statusCode: 204)
            }
        }
        let client = makeClient(transport)
        let keys = try await client.listOcrKeys()
        #expect(keys.map(\.id) == ["gemini:default", "openai-compatible:openrouter"])
        #expect(keys[1].ocrProvider == .openaiCompatible)
        #expect(keys[1].baseUrl == "https://openrouter.ai/api/v1")

        try await client.setOcrKey(provider: .openaiCompatible, rawKey: "sk-1", baseUrl: "https://api.groq.com/openai/v1", endpoint: "groq")
        try await client.deleteOcrKey(provider: .gemini)
        let result = await client.testOcrKey(provider: .gemini, rawKey: "bad")
        #expect(result.ok == false)
        #expect(result.reason == .auth)

        let reqs = await transport.requests
        #expect(query(reqs[0])["select"] == "provider,endpoint,key_fingerprint,base_url,rotated_at")
        #expect(reqs[1].url.path == "/rest/v1/rpc/ocr_key_set")
        let set = bodyJSON(reqs[1])
        #expect(set["p_provider"] as? String == "openai-compatible")
        #expect(set["p_raw_key"] as? String == "sk-1")
        #expect(set["p_base_url"] as? String == "https://api.groq.com/openai/v1")
        #expect(set["p_endpoint"] as? String == "groq")
        #expect(reqs[2].url.path == "/rest/v1/rpc/ocr_key_delete")
        #expect(bodyJSON(reqs[2])["p_endpoint"] as? String == "default")
        #expect(reqs[3].url.path == "/functions/v1/ocr-key-test")
        let test = bodyJSON(reqs[3])
        #expect(test["provider"] as? String == "gemini")
        #expect(test["apiKey"] as? String == "bad")
        #expect(test["baseUrl"] == nil)
    }

    @Test func ocrKeyTestTransportFailureIsNetwork() async throws {
        let transport = SettingsMockTransport { _ in HTTPResponse(statusCode: 500, body: Data("boom".utf8)) }
        let result = await makeClient(transport).testOcrKey(provider: .gemini, rawKey: "k")
        #expect(result.ok == false)
        #expect(result.reason == .network)
    }

    @Test func savedModelsAndPrefs() async throws {
        let transport = SettingsMockTransport { req in
            switch (req.method, req.url.lastPathComponent) {
            case ("GET", "user_ocr_models"):
                respond([["id": "s1", "provider": "openai-compatible", "endpoint": "openrouter", "model": "gpt-5.4",
                          "label": NSNull(), "sort_index": 0]])
            case ("GET", "user_ocr_prefs"):
                respond([["provider": "gemini", "model": "gemini-3.1-flash-lite", "prompt": "P",
                          "updated_at": "2026-07-12T00:00:00+00:00"]])
            default: HTTPResponse(statusCode: 201)
            }
        }
        let client = makeClient(transport)
        let models = try await client.listSavedOcrModels()
        #expect(models.first?.displayName == "gpt-5.4 · openrouter")
        try await client.addSavedOcrModel(provider: .gemini, model: "  gemini-3-pro ", label: " ")
        try await client.deleteSavedOcrModel(id: "s1")
        let prefs = try await client.fetchUserOcrPrefs()
        #expect(prefs?.provider == .gemini)
        try await client.setUserOcrPrefs(provider: .openaiCompatible, model: "gpt-5.4", prompt: "Extract")

        let reqs = await transport.requests
        #expect(query(reqs[0])["order"] == "sort_index.asc,created_at.asc")
        #expect(reqs[1].method == "POST")
        let insert = bodyJSON(reqs[1])
        #expect(insert["owner_id"] as? String == "user-1")
        #expect(insert["model"] as? String == "gemini-3-pro")
        #expect(insert["endpoint"] as? String == "default")
        #expect(insert["label"] is NSNull)
        #expect(reqs[2].method == "DELETE")
        #expect(query(reqs[2])["id"] == "eq.s1")
        #expect(query(reqs[3])["select"] == "provider,model,prompt,updated_at")
        #expect(reqs[4].url.path == "/rest/v1/rpc/user_ocr_prefs_set")
        let setPrefs = bodyJSON(reqs[4])
        #expect(setPrefs["p_provider"] as? String == "openai-compatible")
        #expect(setPrefs["p_model"] as? String == "gpt-5.4")
        #expect(setPrefs["p_prompt"] as? String == "Extract")
    }

    @Test func endpointSlugValidationMatchesServerRegex() {
        #expect(OcrProvider.isValidEndpointSlug("default"))
        #expect(OcrProvider.isValidEndpointSlug("open-router_2"))
        #expect(!OcrProvider.isValidEndpointSlug("-bad"))
        #expect(!OcrProvider.isValidEndpointSlug("Upper"))
        #expect(!OcrProvider.isValidEndpointSlug(""))
        #expect(!OcrProvider.isValidEndpointSlug(String(repeating: "a", count: 33)))
    }

    // MARK: Feedback

    @Test func feedbackSubmitSendsAllWebParams() async throws {
        let transport = SettingsMockTransport { req in
            req.url.lastPathComponent == "feedback_submit" ? respond("fb-1") : respond([
                ["id": "fb-1", "owner_id": "user-1", "household_id": NSNull(), "kind": "bug", "body": "Crash",
                 "release": "1.0 (5)", "platform": "native-ios", "route": "settings", "sentry_event_id": NSNull(),
                 "status": "triaged", "created_at": "2026-07-13T00:00:00+00:00"],
            ])
        }
        let client = makeClient(transport)
        let id = try await client.submitFeedback(
            category: .bug, title: "Crash", description: "on launch",
            diagnostics: ["device": ["platform": "native-ios"]],
            release: "1.0 (5)", platform: "native-ios", route: "settings"
        )
        #expect(id == "fb-1")
        let reports = try await client.listMyFeedbackReports()
        #expect(reports.first?.status == .triaged)

        let reqs = await transport.requests
        let p = bodyJSON(reqs[0])
        #expect(p["p_kind"] as? String == "bug")
        #expect(p["p_body"] as? String == "Crash\n\non launch")
        #expect(((p["p_payload"] as? [String: Any])?["device"] as? [String: Any])?["platform"] as? String == "native-ios")
        #expect(p["p_release"] as? String == "1.0 (5)")
        #expect(p["p_platform"] as? String == "native-ios")
        #expect(p["p_route"] as? String == "settings")
        #expect(p["p_sentry_event_id"] is NSNull)
        #expect(query(reqs[1])["owner_id"] == "eq.user-1")
    }

    // MARK: Cost & data usage

    @Test func llmUsageSummaryDecodesBigintsAndNumeric() async throws {
        let transport = SettingsMockTransport { req in
            if req.url.lastPathComponent == "llm_usage_summary" {
                return respond([
                    ["bucket": "gemini-3.1-flash-lite", "member_id": NSNull(), "queries": 12, "prompt_tokens": 1000,
                     "completion_tokens": 500, "cost_usd_micros": 1_250_000, "failures": 1, "avg_latency_ms": 812.5],
                    ["bucket": "gpt-5.4", "member_id": NSNull(), "queries": "3", "prompt_tokens": 10,
                     "completion_tokens": 5, "cost_usd_micros": 250_000, "failures": 0, "avg_latency_ms": NSNull()],
                ])
            }
            return respond([["id": "q1", "feature": "ocr", "owner_id": "user-1", "household_id": NSNull(),
                             "provider": "gemini", "model": "gemini-3.1-flash-lite", "prompt_tokens": 10,
                             "completion_tokens": 4, "cost_usd_micros": 42, "latency_ms": 900, "error_kind": NSNull(),
                             "succeeded": true, "key_owner_id": "user-1", "key_fingerprint": "…a1",
                             "produced_ref": NSNull(), "produced_kind": NSNull(),
                             "created_at": "2026-07-08T12:00:00+00:00"]])
        }
        let client = makeClient(transport)
        let summary = try await client.fetchLlmUsageSummary(days: 30, groupBy: .model)
        #expect(summary.count == 2)
        #expect(summary[0].avgLatencyMs == 812.5)
        #expect(summary[1].queries == 3)
        #expect(summary[1].avgLatencyMs == nil)
        let totals = LlmUsageTotals(summary)
        #expect(totals.queries == 15)
        #expect(totals.costUsd == 1.5)
        let report = try await client.fetchLlmUsageReport(limit: 50)
        #expect(report.first?.costUsdMicros == 42)

        let reqs = await transport.requests
        let p = bodyJSON(reqs[0])
        #expect(p["p_group_by"] as? String == "model")
        #expect((p["p_from"] as? String)?.hasSuffix("Z") == true)
        #expect(p["p_to"] == nil)
        #expect(reqs[1].url.path == "/rest/v1/llm_usage_report")
        #expect(query(reqs[1])["limit"] == "50")
    }

    @Test func dataTransferSummaryDecodes() async throws {
        let transport = SettingsMockTransport { req in
            if req.url.lastPathComponent == "data_transfer_summary" {
                return respond([["bucket": "pull", "rows": 16000, "bytes": 4_500_000_000, "requests": 40,
                                 "duration_ms": 9000, "event_count": 8]])
            }
            return respond([["id": "e1", "owner_id": "user-1", "household_id": NSNull(), "cycle_id": "c1",
                             "direction": "pull", "phase": "recipes", "rows": 10, "bytes": 2048, "duration_ms": 30,
                             "requests": 1, "created_at": "2026-07-08T12:00:00+00:00"]])
        }
        let client = makeClient(transport)
        let summary = try await client.fetchDataTransferSummary(days: nil, groupBy: .direction)
        #expect(summary.first?.bytes == 4_500_000_000)
        #expect(summary.first?.eventCount == 8)
        let events = try await client.fetchDataTransferReport(limit: 10, days: 7)
        #expect(events.first?.phase == "recipes")

        let reqs = await transport.requests
        let p = bodyJSON(reqs[0])
        #expect(p["p_group_by"] as? String == "direction")
        #expect(p["p_from"] == nil)
        #expect(reqs[1].url.path == "/rest/v1/data_transfer_report")
        // `+` must not leak unescaped into the filter; we emit `Z` timestamps anyway.
        #expect(query(reqs[1])["created_at"]?.hasPrefix("gte.") == true)
    }

    // MARK: Privacy & danger zone

    @Test func interactionSignalsAndAccountDeletion() async throws {
        let transport = SettingsMockTransport { req in
            req.method == "GET" ? respond([["share_interaction_signals": false]]) : HTTPResponse(statusCode: 204)
        }
        let client = makeClient(transport)
        #expect(try await client.fetchShareInteractionSignals() == false)
        try await client.setShareInteractionSignals(true)
        try await client.deleteMyAccount()

        let reqs = await transport.requests
        #expect(query(reqs[0])["id"] == "eq.user-1")
        #expect(reqs[1].method == "PATCH")
        #expect(reqs[1].url.path == "/rest/v1/profiles")
        #expect(bodyJSON(reqs[1])["share_interaction_signals"] as? Bool == true)
        #expect(reqs[2].url.path == "/rest/v1/rpc/delete_my_account")
    }

    @Test func timestampParsingHandlesMicroseconds() throws {
        let d = try #require(parseSupabaseTimestamp("2026-07-08T12:00:00.250000+00:00"))
        let base = try #require(parseSupabaseTimestamp("2026-07-08T12:00:00+00:00"))
        #expect(abs(d.timeIntervalSince(base) - 0.25) < 0.001)
        #expect(parseSupabaseTimestamp("") == nil)
    }
}

/// Thread-safe call counter for routing closures.
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        let v = value
        value += 1
        return v
    }
}
