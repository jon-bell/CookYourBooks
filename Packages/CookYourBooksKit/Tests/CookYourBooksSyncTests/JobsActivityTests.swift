import CookYourBooksSync
import Foundation
import Testing

private actor JobsMockTransport: HTTPTransport {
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

private func json(_ obj: Any, status: Int = 200) -> HTTPResponse {
    HTTPResponse(statusCode: status, body: (try? JSONSerialization.data(withJSONObject: obj, options: [.fragmentsAllowed])) ?? Data())
}

private func client(_ transport: any HTTPTransport, userId: String = "me") -> SupabaseClient {
    SupabaseClient(
        config: SupabaseConfig(url: URL(string: "https://example.supabase.co")!, anonKey: "anon"),
        transport: transport,
        session: AuthSession(accessToken: "header.e30.sig", refreshToken: "r", expiresAt: Date().addingTimeInterval(3600), userId: userId)
    )
}

private func query(_ name: String, _ req: HTTPRequest) -> String? {
    URLComponents(url: req.url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == name }?.value
}

private func body(_ req: HTTPRequest) -> [String: Any] {
    guard let b = req.body else { return [:] }
    return (try? JSONSerialization.jsonObject(with: b)) as? [String: Any] ?? [:]
}

private func row(
    _ kind: String, _ id: String, status: String, owner: String = "me", requestedBy: String? = nil,
    updated: String = "2026-12-19T10:00:00.123456+00:00", created: String = "2026-12-19T09:59:00+00:00",
    lastError: Any = NSNull(), targetKind: Any = "recipe", targetId: Any = "r1",
    counts: (Int, Int, Int)? = nil
) -> [String: Any] {
    [
        "kind": kind, "id": id, "owner_id": owner, "household_id": NSNull(),
        "requested_by": requestedBy ?? owner, "status": status,
        "created_at": created, "updated_at": updated, "attempts": 1, "last_error": lastError,
        "target_kind": targetKind, "target_id": targetId,
        "pending_count": counts.map { $0.0 } as Any? ?? NSNull(),
        "done_count": counts.map { $0.1 } as Any? ?? NSNull(),
        "failed_count": counts.map { $0.2 } as Any? ?? NSNull(),
    ]
}

@Suite("Activity feed: batch_jobs_report client + formatting")
struct JobsActivityTests {
    @Test("listBatchJobs queries the view with the web filter/order and enriches usage")
    func listJobs() async throws {
        let transport = JobsMockTransport { req in
            if req.url.path.hasSuffix("/batch_jobs_report") {
                return json([
                    row("rewrite", "j1", status: "done"),
                    row("ocr", "b1", status: "running", targetKind: "batch", targetId: "b1", counts: (2, 3, 1)),
                    row("future_kind", "z", status: "done"),
                    row("cover", "c1", status: "failed", requestedBy: "partner", lastError: "CANCELLED"),
                ])
            }
            if req.url.path.hasSuffix("/llm_usage_report") {
                return json([[
                    "id": "j1", "provider": "gemini", "model": "gemini-2.5-flash",
                    "prompt_tokens": 1200, "completion_tokens": 300, "cost_usd_micros": 4200, "latency_ms": 2500,
                ]])
            }
            return json([])
        }
        let rows = try await client(transport).listBatchJobs()
        #expect(rows.map(\.id) == ["rewrite-j1", "ocr-b1", "cover-c1"])
        #expect(rows[0].usage?.totalTokens == 1500)
        #expect(rows[0].usage?.costUsdMicros == 4200)
        #expect(rows[1].ocrSummary == "3/6 pages, 1 failed")
        #expect(rows[1].batchTargetId == "b1")
        #expect(rows[2].isCancelled)
        #expect(rows[2].displayError == nil)
        #expect(rows[2].attributedUserId == "partner")

        let reqs = await transport.requests
        let list = try #require(reqs.first)
        #expect(query("or", list) == "(kind.neq.embedding,status.neq.done)")
        #expect(query("order", list) == "updated_at.desc")
        #expect(query("limit", list) == "500")
        let usage = try #require(reqs.first { $0.url.path.hasSuffix("/llm_usage_report") })
        #expect(query("id", usage) == "in.(j1)")
    }

    @Test("usage enrichment failure never fails the feed")
    func usageFailureTolerated() async throws {
        let transport = JobsMockTransport { req in
            req.url.path.hasSuffix("/batch_jobs_report")
                ? json([row("remix", "x", status: "done")])
                : json(["message": "boom"], status: 500)
        }
        let rows = try await client(transport).listBatchJobs(from: "2026-12-01T00:00:00Z")
        #expect(rows.count == 1)
        #expect(rows[0].usage == nil)
        let first = try #require(await transport.requests.first)
        #expect(query("updated_at", first) == "gte.2026-12-01T00:00:00Z")
    }

    @Test("cancel / retry call the exact web RPCs and no-op for unsupported kinds")
    func cancelRetry() async throws {
        let transport = JobsMockTransport { _ in json(true) }
        let c = client(transport)
        try await c.cancelJob(kind: .rewrite, id: "a")
        try await c.cancelJob(kind: .remix, id: "b")
        try await c.cancelJob(kind: .cover, id: "c")
        try await c.retryJob(kind: .rewrite, id: "d")
        try await c.retryJob(kind: .remix, id: "e")
        try await c.retryJob(kind: .cover, id: "f")
        try await c.cancelJob(kind: .ocr, id: "x")
        try await c.retryJob(kind: .embedding, id: "y")
        try await c.retryJob(kind: .bakeoff, id: "z")
        let reqs = await transport.requests
        #expect(reqs.map { $0.url.lastPathComponent } == [
            "rewrite_cancel", "remix_cancel", "cover_cancel", "rewrite_retry", "remix_retry", "cover_retry",
        ])
        #expect(reqs.map { body($0)["p_job_id"] as? String } == ["a", "b", "c", "d", "e", "f"])
    }

    @Test("cancel / retry returning false throw a typed stale-job error")
    func staleJobRPC() async throws {
        let transport = JobsMockTransport { _ in json(false) }
        let c = client(transport)
        for kind in [BatchJobKind.rewrite, .remix, .cover] {
            await #expect(throws: JobsActionError.staleJob) {
                try await c.cancelJob(kind: kind, id: "a")
            }
            await #expect(throws: JobsActionError.staleJob) {
                try await c.retryJob(kind: kind, id: "a")
            }
        }
        do {
            try await c.retryJob(kind: .cover, id: "a")
            Issue.record("expected stale-job error")
        } catch let error as JobsActionError {
            #expect(error.isStaleJob)
            #expect(error.kind == .staleJob)
        }
        // A plain HTTP failure is not classified as stale.
        let failing = JobsMockTransport { _ in json(["message": "boom"], status: 500) }
        do {
            try await client(failing).cancelJob(kind: .cover, id: "a")
            Issue.record("expected error")
        } catch let error as JobsActionError {
            #expect(error.isStaleJob == false)
        }
    }

    @Test("RPC failures surface the PostgREST message")
    func rpcErrorMessage() async {
        let transport = JobsMockTransport { _ in json(["message": "Not owner of job", "code": "42501"], status: 403) }
        await #expect(throws: JobsActionError(message: "Not owner of job")) {
            try await client(transport).cancelJob(kind: .rewrite, id: "a")
        }
    }

    @Test("fetchImportItemsForRecipe is owner-scoped and array-contains matches the recipe id")
    func importItemsForRecipe() async throws {
        let transport = JobsMockTransport { _ in
            json([[
                "id": "i1", "batch_id": "b1", "owner_id": "me", "page_index": 2, "storage_path": "me/b1/i1.jpg",
                "status": "REVIEWED", "kind": "RECIPE", "attempts": 1, "created_recipe_ids": ["r1"],
                "extra_storage_paths": ["me/b1/i1-2.jpg"],
            ]])
        }
        let items = try await client(transport).fetchImportItemsForRecipe(recipeId: "r1")
        #expect(items.count == 1)
        #expect(items[0].pageCount == 2)
        let req = try #require(await transport.requests.first)
        #expect(req.url.path.hasSuffix("/import_items"))
        #expect(query("owner_id", req) == "eq.me")
        #expect(query("created_recipe_ids", req) == "cs.{r1}")
        #expect(query("order", req) == "page_index.asc,id.asc")
    }

    @Test("generateRecipeCover enqueues for one recipe then kicks; surfaces not-configured")
    func generateCover() async throws {
        let ok = JobsMockTransport { req in
            req.url.lastPathComponent == "cover_jobs_enqueue" ? json(1) : json(NSNull())
        }
        #expect(try await client(ok).generateRecipeCover(recipeId: "r9") == 1)
        let reqs = await ok.requests
        #expect(reqs.map { $0.url.lastPathComponent } == ["cover_jobs_enqueue", "cover_kick"])
        #expect(body(reqs[0])["p_scope"] as? String == "recipe")
        #expect(body(reqs[0])["p_target_id"] as? String == "r9")

        let none = JobsMockTransport { _ in json(0) }
        #expect(try await client(none).generateRecipeCover(recipeId: "r9") == 0)
        #expect(await none.requests.count == 1)

        let unconfigured = JobsMockTransport { req in
            req.url.lastPathComponent == "cover_jobs_enqueue"
                ? json(1)
                : json(["message": "COVER_WORKER_NOT_CONFIGURED: vault secret missing"], status: 400)
        }
        await #expect(throws: CoverWorkerNotConfiguredError.self) {
            try await client(unconfigured).generateRecipeCover(recipeId: "r9")
        }
    }

    @Test("sortForFeed puts in-flight first, then newest activity; filters + poll cadence")
    func sortingAndFilters() {
        let rows = [
            BatchJobRow(kind: .rewrite, jobId: "old-done", ownerId: "me", status: .done, createdAt: "2026-12-18T00:00:00Z", updatedAt: "2026-12-18T00:00:00Z"),
            BatchJobRow(kind: .remix, jobId: "new-failed", ownerId: "me", status: .failed, createdAt: "2026-12-19T00:00:00Z", updatedAt: "2026-12-19T08:00:00.5+00:00"),
            BatchJobRow(kind: .cover, jobId: "queued", ownerId: "me", status: .pending, createdAt: "2026-12-17T00:00:00Z", updatedAt: "2026-12-17T00:00:00Z"),
            BatchJobRow(kind: .ocr, jobId: "run", ownerId: "me", status: .running, createdAt: "2026-12-19T00:00:00Z", updatedAt: "2026-12-19T09:00:00.123456+00:00"),
        ]
        #expect(JobsFormat.sortForFeed(rows).map(\.jobId) == ["run", "queued", "new-failed", "old-done"])
        let counts = JobsFormat.counts(rows)
        #expect(counts[.all] == 4 && counts[.active] == 2 && counts[.completed] == 1 && counts[.failed] == 1)
        #expect(JobsFormat.pollInterval(for: rows) == 5)
        #expect(JobsFormat.pollInterval(for: rows.filter { !$0.status.isInFlight }) == 30)
        #expect(JobsFormat.pollInterval(for: []) == 30)
    }

    @Test("cancel/retry visibility follows ownership, kind, and status")
    func actionVisibility() {
        let mineRunning = BatchJobRow(kind: .rewrite, jobId: "a", ownerId: "me", status: .running, createdAt: "", updatedAt: "")
        let partnerRunning = BatchJobRow(kind: .rewrite, jobId: "b", ownerId: "partner", status: .running, createdAt: "", updatedAt: "")
        let coverIStarted = BatchJobRow(kind: .cover, jobId: "c", ownerId: "partner", requestedBy: "me", status: .failed, createdAt: "", updatedAt: "", lastError: "quota")
        let ocrFailed = BatchJobRow(kind: .ocr, jobId: "d", ownerId: "me", status: .failed, createdAt: "", updatedAt: "")
        #expect(mineRunning.showsCancel(for: "me"))
        #expect(!mineRunning.showsRetry(for: "me"))
        #expect(!partnerRunning.showsCancel(for: "me"))
        #expect(coverIStarted.showsRetry(for: "me"))
        #expect(coverIStarted.displayError == "quota")
        #expect(!ocrFailed.showsRetry(for: "me") && !ocrFailed.showsCancel(for: "me"))
        #expect(BatchJobKind.bakeoff.label == "Model bake-off")
        #expect(BatchJobStatus.pending.label == "Queued")
    }

    @Test("formatters: relative time, duration, cost, tokens, timestamps")
    func formatters() throws {
        let now = try #require(JobsFormat.parseTimestamp("2026-12-19T12:00:00Z"))
        #expect(JobsFormat.timeAgo("2026-12-19T11:59:30Z", now: now) == "just now")
        #expect(JobsFormat.timeAgo("2026-12-19T11:55:00.654321+00:00", now: now) == "4m ago")
        #expect(JobsFormat.timeAgo("2026-12-19T09:00:00Z", now: now) == "3h ago")
        #expect(JobsFormat.timeAgo("2026-12-17T12:00:00Z", now: now) == "2d ago")
        #expect(JobsFormat.timeAgo("garbage", now: now) == "")
        #expect(JobsFormat.duration(0.85) == "850ms")
        #expect(JobsFormat.duration(12) == "12s")
        #expect(JobsFormat.duration(185) == "3m 05s")
        #expect(JobsFormat.duration(3720) == "1h 02m")
        #expect(JobsFormat.cost(micros: 0) == "$0.00")
        #expect(JobsFormat.cost(micros: 4200) == "$0.0042")
        #expect(JobsFormat.cost(micros: 1_250_000) == "$1.25")
        #expect(JobsFormat.tokens(1234) == "1,234 tok")
        #expect(JobsFormat.tokens(12_345) == "12.3k tok")
        let job = BatchJobRow(kind: .remix, jobId: "x", ownerId: "me", status: .done,
                              createdAt: "2026-12-19T10:00:00+00:00", updatedAt: "2026-12-19T10:00:42.500000+00:00")
        #expect(job.durationSeconds.map { ($0 * 10).rounded() / 10 } == 42.5)
    }
}
