import CookYourBooksDomain
import CookYourBooksSync
import Foundation
import Testing

// Wire-contract tests for `SupabaseClient+Import.swift`: request paths, headers,
// and payloads must match the web client (`apps/web/src/import/*`) and the
// Edge Functions byte-for-byte in their keys.

private actor ImportTransport: HTTPTransport {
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

private func ok(_ obj: Any, status: Int = 200) -> HTTPResponse {
    HTTPResponse(statusCode: status, body: (try? JSONSerialization.data(withJSONObject: obj, options: [.fragmentsAllowed])) ?? Data())
}

private func client(_ transport: ImportTransport) -> SupabaseClient {
    SupabaseClient(
        config: SupabaseConfig(url: URL(string: "https://example.supabase.co")!, anonKey: "anon"),
        transport: transport,
        session: AuthSession(
            accessToken: "header.eyJzdWIiOiJ1c2VyLTQyIn0.sig",
            refreshToken: "r",
            expiresAt: Date().addingTimeInterval(3600),
            userId: "user-42"
        )
    )
}

private func body(_ req: HTTPRequest) -> Any? {
    req.body.flatMap { try? JSONSerialization.jsonObject(with: $0) }
}

private func sampleDraft() -> [String: Any] { [
    "title": "Garlic Bread",
    "servings": ["amount": 4, "description": "slices"],
    "ingredients": [
        ["id": "i1", "type": "MEASURED", "name": "butter", "quantity": ["type": "EXACT", "amount": 2, "unit": "tablespoon"]],
        ["id": "i2", "type": "VAGUE", "name": "salt", "description": "to taste"],
    ],
    "instructions": [
        ["id": "s1", "stepNumber": 1, "text": "Melt the butter.", "ingredientRefs": [["ingredientId": "i1"]]],
        "Toast the bread.",
    ],
    "leftover": ["(serve warm)"],
    "complete": true,
    "pageNumbers": [1, 12],
] }

@Suite("Import & scanning sync")
struct ImportSyncTests {
    // MARK: Upload + batch creation + kick

    @Test("uploadImportBatch reserves a batch, uploads pages and referenced thumbs, then starts OCR")
    func uploadBatchWirePaths() async throws {
        let transport = ImportTransport { _ in HTTPResponse(statusCode: 200, body: Data("null".utf8)) }
        let sb = client(transport)
        let counter = IdCounter()
        let pages = [
            ImportPageUpload(fullJpeg: Data([1]), thumbJpeg: Data([2])),
            ImportPageUpload(fullJpeg: Data([3]), thumbJpeg: Data([4]), joinsPrevious: true),
            ImportPageUpload(fullJpeg: Data([5]), thumbJpeg: Data([6]), kind: .toc),
        ]
        let input = ImportBatchUploadInput(
            ownerId: "user-42",
            name: "Salt Fat Acid Heat",
            targetCollectionId: "col-1",
            config: OcrBatchConfig(provider: "gemini", model: "gemini-2.5-flash", prompt: "  ", fallbackProvider: "openai-compatible", fallbackModel: "gpt-4o", fallbackEndpoint: "openrouter"),
            pages: pages
        )
        let result = try await sb.uploadImportBatch(input, batchId: "batch-1", makeId: { counter.next() })
        #expect(result.batchId == "batch-1")
        // Page 2 joined page 1 → only 2 leader items.
        #expect(result.itemIds == ["p0", "p2"])
        #expect(result.kickError == nil)

        let reqs = await transport.requests
        let uploads = reqs.filter { $0.url.path.contains("/storage/v1/object/imports/") }
        #expect(uploads.count == 5)
        #expect(!uploads.contains { $0.url.path.hasSuffix("/thumbs/p1.jpg") })
        let uploadPaths = Set(uploads.map(\.url.path))
        #expect(uploadPaths.contains("/storage/v1/object/imports/user-42/batch-1/pages/p1.jpg"))
        #expect(uploadPaths.contains("/storage/v1/object/imports/user-42/batch-1/thumbs/p2.jpg"))
        for u in uploads {
            #expect(u.method == "POST")
            #expect(u.headers["Content-Type"] == "image/jpeg")
            #expect(u.headers["x-upsert"] == "true")
            #expect(u.headers["Authorization"]?.hasPrefix("Bearer ") == true)
            #expect(u.headers["apikey"] == "anon")
        }

        let batchReq = try #require(reqs.first { $0.url.path == "/rest/v1/import_batches" })
        #expect(batchReq.method == "POST")
        #expect(batchReq.url.query == nil)
        #expect(batchReq.headers["Prefer"] == "return=minimal")
        let batch = try #require(body(batchReq) as? [String: Any])
        #expect(batch["id"] as? String == "batch-1")
        #expect(batch["owner_id"] as? String == "user-42")
        #expect(batch["source_kind"] as? String == "IMAGES")
        #expect(batch["batch_kind"] as? String == "STANDARD")
        #expect(batch["default_provider"] as? String == "gemini")
        #expect(batch["default_model"] as? String == "gemini-2.5-flash")
        #expect(batch["default_prompt"] is NSNull) // whitespace prompt → null (worker uses RECIPE_PROMPT)
        #expect(batch["fallback_endpoint"] as? String == "openrouter")
        #expect(batch["recitation_policy"] as? String == "ASK")
        #expect(batch["status"] as? String == "OPEN")
        #expect(batch["target_collection_id"] as? String == "col-1")

        let itemsReq = try #require(reqs.first { $0.url.path == "/rest/v1/import_items" })
        let items = try #require(body(itemsReq) as? [[String: Any]])
        #expect(items.count == 2)
        #expect(items[0]["id"] as? String == "p0")
        #expect(items[0]["page_index"] as? Int == 0)
        #expect(items[0]["status"] as? String == "PENDING")
        #expect(items[0]["storage_path"] as? String == "user-42/batch-1/pages/p0.jpg")
        #expect(items[0]["thumb_path"] as? String == "user-42/batch-1/thumbs/p0.jpg")
        #expect(items[0]["extra_storage_paths"] as? [String] == ["user-42/batch-1/pages/p1.jpg"])
        #expect(items[0]["assigned_collection_id"] as? String == "col-1")
        #expect(items[1]["kind"] as? String == "TOC")
        #expect(items[1]["is_toc"] as? Bool == true)
        #expect(items[1]["page_index"] as? Int == 1)

        // Ordering: reserve batch → storage → items → kick.
        let kickIdx = try #require(reqs.lastIndex { $0.url.path == "/rest/v1/rpc/ocr_kick" })
        let itemsIdx = try #require(reqs.firstIndex { $0.url.path == "/rest/v1/import_items" })
        let batchIdx = try #require(reqs.firstIndex { $0.url.path == "/rest/v1/import_batches" })
        let lastUpload = try #require(reqs.lastIndex { $0.url.path.contains("/storage/v1/object/") })
        #expect(batchIdx < lastUpload && lastUpload < itemsIdx && itemsIdx < kickIdx)
        #expect(body(reqs[kickIdx]) as? [String: String] == ["p_batch_id": "batch-1"])
    }

    @Test("A missing OCR worker surfaces as kickError without failing the upload")
    func kickNotConfigured() async throws {
        let transport = ImportTransport { req in
            if req.url.path == "/rest/v1/rpc/ocr_kick" {
                return ok(["code": "P0001", "message": "OCR_WORKER_NOT_CONFIGURED: set import_worker_config"], status: 400)
            }
            return HTTPResponse(statusCode: 201)
        }
        let input = ImportBatchUploadInput(
            ownerId: "u", name: "b", targetCollectionId: nil, config: OcrBatchConfig(),
            pages: [ImportPageUpload(fullJpeg: Data([1]), thumbJpeg: Data([2]))]
        )
        let result = try await client(transport).uploadImportBatch(input)
        #expect(result.kickError?.contains("OCR worker") == true)

        await #expect(throws: ImportFunctionError.self) {
            try await client(transport).kickOcr(batchId: "b")
        }
    }

    @Test("Page planner folds continuations and never lets page 0 join")
    func pagePlanner() {
        let p = { (j: Bool) in ImportPageUpload(fullJpeg: Data(), thumbJpeg: Data(), joinsPrevious: j) }
        let plan = ImportPagePlanner.plan([p(true), p(true), p(false), p(true), p(false)])
        #expect(plan.map(\.leaderIndex) == [0, 2, 4])
        #expect(plan.map(\.extraIndices) == [[1], [3], []])
        #expect(plan.map(\.pageIndex) == [0, 1, 2])
    }

    // MARK: Edge functions

    @Test("video-import request + response decoding")
    func videoImport() async throws {
        let transport = ImportTransport { _ in
            ok(["platform": "youtube", "platformTitle": "YouTube", "sourceUrl": "https://youtu.be/x", "drafts": [sampleDraft()]])
        }
        let result = try await client(transport).importFromLink(url: "  https://youtu.be/x ")
        let req = try #require(await transport.requests.first)
        #expect(req.method == "POST")
        #expect(req.url.path == "/functions/v1/video-import")
        #expect(body(req) as? [String: String] == ["url": "https://youtu.be/x"])
        #expect(result.platformKind == .youtube)
        #expect(result.platformTitle == "YouTube")
        #expect(result.sourceUrl == "https://youtu.be/x")
        let draft = try #require(result.drafts.first)
        #expect(draft.title == "Garlic Bread")
        #expect(draft.servings?.amount == 4)
        #expect(draft.ingredients.count == 2)
        #expect(draft.ingredients[0].isMeasured)
        #expect(draft.ingredients[1].description == "to taste")
        #expect(draft.instructions.map(\.text) == ["Melt the butter.", "Toast the bread."])
        #expect(draft.instructions[0].ingredientRefs.first?.ingredientId == "i1")
        #expect(draft.instructions[1].stepNumber == 2)
        #expect(draft.leftover == ["(serve warm)"])
        #expect(draft.complete == true)
        #expect(draft.pageNumbers == [1, 12])
    }

    @Test("video-import caption retry and typed NEEDS_CAPTION error")
    func videoImportErrors() async throws {
        let transport = ImportTransport { req in
            let b = body(req) as? [String: Any]
            if b?["caption"] == nil {
                return ok(["error": "Paste the caption", "code": "NEEDS_CAPTION", "platform": "instagram",
                           "sourceUrl": "https://instagram.com/p/1"], status: 422)
            }
            return ok(["platform": "instagram", "platformTitle": "Instagram", "sourceUrl": "https://instagram.com/p/1", "drafts": [sampleDraft()]])
        }
        let sb = client(transport)
        do {
            _ = try await sb.importFromLink(url: "https://instagram.com/p/1")
            Issue.record("expected NEEDS_CAPTION")
        } catch let err as ImportFunctionError {
            #expect(err.code == "NEEDS_CAPTION")
            #expect(err.platform == "instagram")
            #expect(err.sourceUrl == "https://instagram.com/p/1")
            #expect(err.statusCode == 422)
        }
        let retried = try await sb.importFromLink(url: "https://instagram.com/p/1", caption: "2 eggs\nwhisk")
        #expect(retried.drafts.count == 1)
        let last = try #require(await transport.requests.last)
        #expect((body(last) as? [String: Any])?["caption"] as? String == "2 eggs\nwhisk")
    }

    @Test("pdf-import request + response decoding")
    func pdfImport() async throws {
        let transport = ImportTransport { _ in
            var draftNoTitle = sampleDraft()
            draftNoTitle["title"] = nil
            return ok(["sourceUrl": "https://food.example/recipe", "platformTitle": "food.example", "drafts": [draftNoTitle]])
        }
        let result = try await client(transport).importFromPdf(
            pagesBase64: ["AAA", "BBB"], sourceUrl: "https://food.example/recipe", filename: "Lemon Tart.pdf"
        )
        let req = try #require(await transport.requests.first)
        #expect(req.url.path == "/functions/v1/pdf-import")
        let b = try #require(body(req) as? [String: Any])
        #expect(b["pages"] as? [String] == ["AAA", "BBB"])
        #expect(b["sourceUrl"] as? String == "https://food.example/recipe")
        #expect(b["mimeType"] as? String == "image/jpeg")
        #expect(b["filename"] == nil)
        #expect(result.platformTitle == "food.example")
        #expect(result.sourceUrl == "https://food.example/recipe")
        #expect(result.drafts.first?.title == "Lemon Tart") // filename fallback
    }

    @Test("pdf-import null sourceUrl and EXTRACTION_FAILED")
    func pdfImportErrors() async throws {
        let transport = ImportTransport { _ in ok(["error": "No recipe found in that PDF.", "code": "EXTRACTION_FAILED", "sourceUrl": NSNull()], status: 422) }
        await #expect(throws: ImportFunctionError(code: "EXTRACTION_FAILED", message: "No recipe found in that PDF.", statusCode: 422)) {
            _ = try await client(transport).importFromPdf(pagesBase64: ["AAA"])
        }
        let req = try #require(await transport.requests.first)
        #expect((body(req) as? [String: Any])?["sourceUrl"] is NSNull)
    }

    @Test("isbn-scan normalizes and maps NO_ISBN_FOUND to nil")
    func isbnScan() async throws {
        let found = ImportTransport { _ in ok(["isbn": "978-0-14-312779-6"]) }
        let r = try await client(found).scanIsbn(imageBase64: "IMG")
        #expect(r.isbn == "9780143127796")
        let req = try #require(await found.requests.first)
        #expect(req.url.path == "/functions/v1/isbn-scan")
        #expect(body(req) as? [String: String] == ["imageBase64": "IMG", "mimeType": "image/jpeg"])

        let named = ImportTransport { request in
            if request.url.path.hasSuffix("/user_ocr_keys") {
                return ok([["provider": "openai-compatible", "endpoint": "groq"]])
            }
            return ok([])
        }
        let namedConfig = try #require(try await client(named).getEffectiveOcrConfig())
        #expect(namedConfig.endpoint == "groq")
        #expect(namedConfig.fallbackModel == "gpt-5.4")
        try await client(named).resetImportItem(itemId: "i", config: namedConfig)
        let reset = try #require(await named.requests.last)
        #expect((body(reset) as? [String: Any])?["p_model"] as? String == "gpt-5.4")
        #expect((body(reset) as? [String: Any])?["p_endpoint"] as? String == "groq")

        let none = ImportTransport { _ in ok(["error": "No ISBN found in the image.", "code": "NO_ISBN_FOUND"], status: 422) }
        #expect(try await client(none).scanIsbn(imageBase64: "IMG").isbn == nil)

        let noKey = ImportTransport { _ in ok(["error": "no key", "code": "NO_GEMINI_KEY"], status: 400) }
        await #expect(throws: ImportFunctionError.self) { _ = try await client(noKey).scanIsbn(imageBase64: "IMG") }
    }

    // MARK: Retry / Re-OCR

    @Test("Re-OCR with a saved model: set fallback, reset with p_use_fallback, kick")
    func retryWithSavedModel() async throws {
        let transport = ImportTransport { _ in HTTPResponse(statusCode: 204) }
        let model = SavedOcrModel(id: "m1", provider: "openai-compatible", endpoint: "openrouter", model: "anthropic/claude", label: nil)
        try await client(transport).retryImportItem(itemId: "item-1", batchId: "batch-1", with: model)
        let reqs = await transport.requests
        #expect(reqs.map(\.url.path) == [
            "/rest/v1/rpc/import_set_batch_fallback",
            "/rest/v1/rpc/import_reset_item",
            "/rest/v1/rpc/ocr_kick",
        ])
        let fb = try #require(body(reqs[0]) as? [String: String])
        #expect(fb == ["p_batch_id": "batch-1", "p_provider": "openai-compatible", "p_model": "anthropic/claude", "p_endpoint": "openrouter"])
        let reset = try #require(body(reqs[1]) as? [String: Any])
        #expect(reset["p_item_id"] as? String == "item-1")
        #expect(reset["p_use_fallback"] as? Bool == true)
        #expect(reset["p_provider"] == nil)
    }

    @Test("Reset with config re-snapshots OCR settings; retry RPCs return counts")
    func resetAndBulkRetry() async throws {
        let transport = ImportTransport { req in
            if req.url.path.hasSuffix("/import_items") { return ok([["id": "parked"]]) }
            if req.url.path.hasSuffix("import_retry_recitation_failures") || req.url.path.hasSuffix("import_retry_failures") {
                return ok(3)
            }
            return HTTPResponse(statusCode: 204)
        }
        let sb = client(transport)
        let cfg = OcrBatchConfig(provider: "gemini", model: "gemini-2.5-pro", prompt: "P", keyOwnerId: "hh-owner")
        try await sb.resetImportItem(itemId: "i", config: cfg)
        let n = try await sb.retryRecitationFailures(
            batchId: "b", override: SavedOcrModel(id: "m", provider: "gemini", model: "gemini-2.5-flash")
        )
        #expect(n == 4)
        #expect(try await sb.retryFailures(batchId: "b") == 3)

        let reqs = await transport.requests
        let reset = try #require(body(reqs[0]) as? [String: Any])
        #expect(reset["p_provider"] as? String == "gemini")
        #expect(reset["p_model"] as? String == "gemini-2.5-pro")
        #expect(reset["p_prompt"] as? String == "P")
        #expect(reset["p_key_owner_id"] as? String == "hh-owner")
        #expect(reset["p_use_fallback"] == nil)
        let rec = try #require(reqs.first { $0.url.path.hasSuffix("import_retry_recitation_failures") })
        #expect(body(rec) as? [String: String] == [
            "p_batch_id": "b", "p_fallback_provider": "gemini", "p_fallback_model": "gemini-2.5-flash", "p_fallback_endpoint": "default",
        ])
        let policy = try #require(reqs.first { $0.url.path.hasSuffix("import_set_recitation_policy") })
        #expect(body(policy) as? [String: String] == ["p_batch_id": "b", "p_policy": "FALLBACK"])

    }

    // MARK: Row decoding

    @Test("ImportItem decodes statuses including RECITATION refusals")
    func itemDecoding() throws {
        let rows: [[String: Any]] = [
            ["id": "a", "batch_id": "b", "status": "OCR_DONE", "parsed_drafts_json": [sampleDraft()], "created_recipe_ids": [], "extra_storage_paths": ["x"], "cost_usd_micros": 1200],
            ["id": "c", "batch_id": "b", "status": "NEEDS_FALLBACK", "needs_fallback": true, "parsed_drafts_json": NSNull()],
            ["id": "d", "batch_id": "b", "status": "OCR_FAILED", "last_error": "RECITATION: model refused (finishReason=RECITATION)"],
            ["id": "e", "batch_id": "b", "status": "OCR_FAILED", "last_error": "RATE_LIMIT: 429"],
            ["id": "f", "batch_id": "b", "status": "SOMETHING_NEW"],
        ]
        let data = try JSONSerialization.data(withJSONObject: rows)
        let items = try JSONDecoder().decode([ImportItem].self, from: data)
        #expect(items.map(\.status) == [.ocrDone, .needsFallback, .ocrFailed, .ocrFailed, .pending])
        #expect(items[0].isReadyForReview)
        #expect(items[0].parsedDrafts.first?.title == "Garlic Bread")
        #expect(items[0].pageCount == 2)
        #expect(items[0].costUsdMicros == 1200)
        #expect(items[1].isRecitationRefusal)
        #expect(items[1].parsedDrafts.isEmpty)
        #expect(items[2].isRecitationRefusal)
        #expect(!items[3].isRecitationRefusal)
        #expect(items.map(\.status.isInFlight) == [false, false, false, false, true])

        let attempts = try JSONDecoder().decode([ImportItemAttempt].self, from: JSONSerialization.data(withJSONObject: [
            ["id": "t1", "item_id": "d", "attempt_no": 1, "provider": "gemini", "model": "gemini-2.5-flash", "error_kind": "RECITATION", "error_message": "blocked", "latency_ms": 900],
            ["id": "t2", "item_id": "a", "attempt_no": 1, "provider": "gemini", "model": "m", "error_kind": "OK"],
        ]))
        #expect(attempts[0].isRecitation)
        #expect(!attempts[0].succeeded)
        #expect(attempts[1].succeeded)
    }

    @Test("List reads use the right tables, filters, and ordering")
    func listQueries() async throws {
        let transport = ImportTransport { req in
            switch req.url.path {
            case "/rest/v1/import_batches":
                return ok([["id": "b1", "owner_id": "u", "name": "Book", "status": "OPEN", "total_items": 3, "created_at": "2026-12-01T00:00:00+00:00"]])
            case "/rest/v1/user_ocr_models":
                return ok([["id": "m1", "provider": "gemini", "endpoint": "default", "model": "gemini-2.5-pro", "label": NSNull(), "sort_index": 0]])
            default:
                return ok([])
            }
        }
        let sb = client(transport)
        let batches = try await sb.listImportBatches()
        #expect(batches.first?.totalItems == 3)
        #expect(batches.first?.name == "Book")
        let models = try await sb.listSavedOcrModels()
        #expect(models.first?.displayName == "gemini-2.5-pro · Google Gemini")
        _ = try await sb.listImportItems(batchId: "b1")
        _ = try await sb.listImportItemAttempts(itemIds: ["a", "b"])

        let reqs = await transport.requests
        #expect(reqs[0].url.query?.contains("order=created_at.desc") == true)
        #expect(reqs[1].url.query?.contains("order=sort_index.asc,created_at.asc") == true)
        #expect(reqs[2].url.path == "/rest/v1/import_items")
        #expect(reqs[2].url.query?.contains("batch_id=eq.b1") == true)
        #expect(reqs[2].url.query?.contains("order=page_index.asc") == true)
        #expect(reqs[3].url.path == "/rest/v1/import_item_attempts")
        #expect(reqs[3].url.query?.contains("item_id=in.(a,b)") == true)
    }

    @Test("Accepting a draft records created ids, drops it, and marks REVIEWED when empty")
    func acceptAndDiscard() async throws {
        let transport = ImportTransport { _ in ok([["id": "i1"]]) }
        let sb = client(transport)
        let draft = try #require(ImportDraftDecoder.decodeDraft(sampleDraft()))
        var second = draft
        second.title = "Second"
        let item = ImportItem(id: "i1", batchId: "b", status: .ocrDone, parsedDrafts: [draft, second], createdRecipeIds: ["old"])

        try await sb.markImportItemAccepted(item, acceptedDraftIndices: [0], recipeIds: ["r1"])
        try await sb.markImportItemAccepted(item, acceptedDraftIndices: [0, 1], recipeIds: ["r1", "r2"])
        try await sb.discardImportItem(itemId: "i2")

        let reqs = await transport.requests
        #expect(reqs.allSatisfy { $0.method == "PATCH" && $0.url.path == "/rest/v1/import_items" })
        let partial = try #require(body(reqs[0]) as? [String: Any])
        #expect(partial["status"] == nil) // one draft remains → stays OCR_DONE
        #expect(partial["created_recipe_ids"] as? [String] == ["old", "r1"])
        #expect((partial["parsed_drafts_json"] as? [[String: Any]])?.first?["title"] as? String == "Second")
        let full = try #require(body(reqs[1]) as? [String: Any])
        #expect(full["status"] as? String == "REVIEWED")
        #expect((full["parsed_drafts_json"] as? [Any])?.isEmpty == true)
        #expect(reqs[1].url.query?.contains("id=eq.i1&status=eq.OCR_DONE") == true)
        #expect(reqs[1].headers["Prefer"] == "return=representation")
        #expect(body(reqs[2]) as? [String: String] == ["status": "DISCARDED"])
    }

    @Test("Worker-owned statuses are scrubbed from client review pushes")
    func reviewScrub() async throws {
        let transport = ImportTransport { _ in HTTPResponse(statusCode: 204) }
        try await client(transport).updateImportItemReview(itemId: "i", status: .pending)
        #expect(await transport.requests.isEmpty)
    }

    @Test("Deletion recovers unreferenced objects and stops when Storage removal fails")
    func deleteBatch() async throws {
        for status in [200, 503] {
            let transport = ImportTransport { req in
                switch (req.method, req.url.path) {
                case ("GET", "/rest/v1/import_batches"): return ok([["id": "b", "owner_id": "u"]])
                case ("POST", "/rest/v1/rpc/clear_my_import_storage"): return ok(["u/b/pages/1.jpg"])
                case ("POST", "/storage/v1/object/list/imports"):
                    let prefix = (body(req) as? [String: Any])?["prefix"] as? String
                    if prefix == "u/b" { return ok([["name": "raw", "id": NSNull()]]) }
                    return ok([["name": "attempt.txt", "id": "storage-id"]])
                case ("DELETE", "/storage/v1/object/imports"): return ok([], status: status)
                default: return HTTPResponse(statusCode: 204)
                }
            }
            if status == 200 {
                try await client(transport).deleteImportBatch(batchId: "b")
            } else {
                await #expect(throws: SupabaseError.self) { try await client(transport).deleteImportBatch(batchId: "b") }
            }
            let requests = await transport.requests
            let rpc = try #require(requests.first { $0.url.path.hasSuffix("clear_my_import_storage") })
            #expect(body(rpc) as? [String: String] == ["p_scope": "batch", "p_id": "b"])
            let removal = try #require(requests.first { $0.url.path == "/storage/v1/object/imports" })
            #expect((body(removal) as? [String: [String]])?["prefixes"] == ["u/b/pages/1.jpg", "u/b/raw/attempt.txt"])
            #expect(requests.contains { $0.method == "DELETE" && $0.url.path == "/rest/v1/import_batches" } == (status == 200))
        }
    }

    @Test("Upload resolves a blank model and rolls back a partially staged batch")
    func uploadRollback() async throws {
        let transport = ImportTransport { req in
            if req.method == "POST", req.url.path.hasSuffix("/import_items") {
                return ok(["message": "write failed"], status: 500)
            }
            return HTTPResponse(statusCode: 204)
        }
        let input = ImportBatchUploadInput(
            ownerId: "user-42", name: "Batch", targetCollectionId: nil,
            config: OcrBatchConfig(provider: "openai-compatible"),
            pages: [.init(fullJpeg: Data([1]), thumbJpeg: Data([2]))]
        )
        await #expect(throws: SupabaseError.self) {
            _ = try await client(transport).uploadImportBatch(input, batchId: "b", makeId: { "p" })
        }
        let requests = await transport.requests
        #expect((body(requests[0]) as? [String: Any])?["default_model"] as? String == "gpt-5.4")
        #expect(requests.suffix(2).map(\.method) == ["DELETE", "DELETE"])
        #expect((body(requests.last!) as? [String: [String]])?["prefixes"] == [
            "user-42/b/pages/p.jpg", "user-42/b/thumbs/p.jpg",
        ])
        #expect(!requests.contains { $0.url.path.hasSuffix("/ocr_kick") })
    }

    @Test("A batch ID collision cannot clean up the existing batch")
    func uploadConflict() async throws {
        let transport = ImportTransport { _ in ok(["message": "duplicate"], status: 409) }
        let input = ImportBatchUploadInput(
            ownerId: "user-42", name: "Batch", targetCollectionId: nil, config: OcrBatchConfig(),
            pages: [.init(fullJpeg: Data([1]), thumbJpeg: Data([2]))]
        )
        await #expect(throws: SupabaseError.self) { _ = try await client(transport).uploadImportBatch(input, batchId: "existing") }
        #expect(await transport.requests.map(\.method) == ["POST"])
    }

    @Test("Review keeps untouched draft JSON, promotes metadata, and detects a stale revision")
    func staleReview() async throws {
        var first = sampleDraft()
        first["notes"] = "Good cold"
        first["sourceUrl"] = "https://food.example/garlic"
        first["description"] = "Crunchy"
        first["equipment"] = ["Toaster"]
        first["timeEstimate"] = "10 minutes"
        first["bookTitle"] = "Bread"
        first["servings"] = ["amount": 2, "amountMax": 4, "description": "slices"]
        first["futureField"] = ["enabled": true]
        let json = ok([[
            "id": "i", "status": "OCR_DONE", "updated_at": "2026-07-12T01:02:03+00:00",
            "assigned_page_number": 18, "assigned_recipe_id": "stub",
            "parsed_drafts_json": [["title": "Other"], first],
        ]]).body
        let item = try #require(JSONDecoder().decode([ImportItem].self, from: json).first)
        #expect(item.assignedPageNumber == 18)
        #expect(item.assignedRecipeId == "stub")
        let promoted = item.recipeDrafts[1].recipe(pageNumbers: [18])
        #expect(promoted.sourceUrl == "https://food.example/garlic")
        #expect(promoted.notes == "Good cold")
        #expect(promoted.servings?.amountMax == 4)
        #expect(promoted.description == "Crunchy")
        #expect(promoted.equipment == ["Toaster"])
        #expect(promoted.timeEstimate == "10 minutes")
        #expect(promoted.bookTitle == "Bread")
        #expect(promoted.pageNumbers == [18])
        #expect(promoted.ingredients[0].id != "i1")
        #expect(promoted.instructions[0].ingredientRefs.first?.ingredientId == promoted.ingredients[0].id)

        let transport = ImportTransport { _ in ok([]) }
        await #expect(throws: ImportFunctionError.self) {
            try await client(transport).markImportItemAccepted(item, acceptedDraftIndices: [0], recipeIds: ["r"])
        }
        let request = try #require(await transport.requests.first)
        #expect(request.url.absoluteString.contains("updated_at=eq.2026-07-12T01:02:03%2B00:00"))
        let payload = try #require(body(request) as? [String: Any])
        let remaining = try #require((payload["parsed_drafts_json"] as? [[String: Any]])?.first)
        #expect(remaining["futureField"] as? [String: Bool] == ["enabled": true])
        #expect(remaining["notes"] as? String == "Good cold")
        #expect(remaining["sourceUrl"] as? String == "https://food.example/garlic")
    }

    @Test("Batch lists can read past PostgREST's response limit")
    func batchPagination() async throws {
        let transport = ImportTransport { req in
            if req.url.query?.contains("offset=0") == true {
                return ok((0..<500).map { ["id": "batch-\($0)"] })
            }
            return ok([["id": "older"]])
        }
        let batches = try await client(transport).listImportBatches(limit: 501)
        #expect(batches.count == 501)
        #expect(batches.last?.id == "older")
        #expect(await transport.requests.last?.url.query?.contains("limit=1&offset=500") == true)
    }

    @Test("Import lists paginate stable result sets")
    func itemPagination() async throws {
        let transport = ImportTransport { req in
            if req.url.query?.contains("offset=0") == true {
                return ok((0..<500).map { ["id": "item-\($0)"] })
            }
            return ok([["id": "last"]])
        }
        let items = try await client(transport).listImportItems(batchId: "b")
        #expect(items.count == 501)
        #expect(items.last?.id == "last")
        #expect(await transport.requests.last?.url.query?.contains("offset=500") == true)
    }

    @Test("Effective OCR config: own prefs with key, else household share")
    func effectiveConfig() async throws {
        let own = ImportTransport { req in
            switch req.url.path {
            case "/rest/v1/user_ocr_prefs": ok([["provider": "gemini", "model": "gemini-2.5-pro", "prompt": "custom"]])
            case "/rest/v1/user_ocr_keys": ok([["provider": "gemini", "endpoint": "default"]])
            default: ok([])
            }
        }
        let fb = SavedOcrModel(id: "f", provider: "openai-compatible", endpoint: "groq", model: "llama")
        let cfg = try #require(try await client(own).getEffectiveOcrConfig(fallback: fb))
        #expect(cfg.source == .own)
        #expect(cfg.model == "gemini-2.5-pro")
        #expect(cfg.fallbackEndpoint == "groq")

        let household = ImportTransport { req in
            switch req.url.path {
            case "/rest/v1/household_ocr_config":
                ok([["ocr_share_enabled": true, "provider": "gemini", "model": "gemini-2.5-flash", "key_owner_id": "owner-9"]])
            default: ok([])
            }
        }
        let hh = try #require(try await client(household).getEffectiveOcrConfig())
        #expect(hh.source == .household)
        #expect(hh.keyOwnerId == "owner-9")

        let named = ImportTransport { request in
            if request.url.path.hasSuffix("/user_ocr_keys") {
                return ok([["provider": "openai-compatible", "endpoint": "groq"]])
            }
            return ok([])
        }
        let namedConfig = try #require(try await client(named).getEffectiveOcrConfig())
        #expect(namedConfig.endpoint == "groq")
        #expect(namedConfig.fallbackModel == "gpt-5.4")
        try await client(named).resetImportItem(itemId: "i", config: namedConfig)
        let reset = try #require(await named.requests.last)
        #expect((body(reset) as? [String: Any])?["p_model"] as? String == "gpt-5.4")
        #expect((body(reset) as? [String: Any])?["p_endpoint"] as? String == "groq")

        let none = ImportTransport { _ in ok([]) }
        #expect(try await client(none).getEffectiveOcrConfig() == nil)
    }

    @Test("Malformed page numbers and servings cannot crash or discard valid fields")
    func malformedNumericDraft() throws {
        let draft = try #require(ImportDraftDecoder.decodeDraft([
            "title": "Soup", "pageNumbers": ["NaN", "Infinity", "1e32", 1.5, true, 7],
            "servings": ["amount": "Infinity", "amountMax": 4],
        ]))
        #expect(draft.pageNumbers == [7])
        #expect(draft.servings == nil)
        #expect(PdfSourceURLExtractor.findSourceURL(pageLines: ["https://food.example"], band: -1) == nil)
    }

    @Test("PDF function limits reject oversized requests locally")
    func pdfRequestLimits() async throws {
        let transport = ImportTransport { _ in ok([]) }
        let sb = client(transport)
        await #expect(throws: ImportFunctionError.self) {
            _ = try await sb.importFromPdf(pagesBase64: Array(repeating: "JPEG", count: 21))
        }
        await #expect(throws: ImportFunctionError.self) {
            _ = try await sb.importFromPdf(pagesBase64: [String(repeating: "A", count: 24 * 1024 * 1024 + 1)])
        }
        #expect(await transport.requests.isEmpty)
    }

    @Test("Preferences without credentials cannot enqueue an OCR batch")
    func prefsWithoutKey() async throws {
        let transport = ImportTransport { req in
            if req.url.path.hasSuffix("/user_ocr_prefs") {
                return ok([["provider": "gemini", "model": "gemini-3.1-flash-lite"]])
            }
            return ok([])
        }
        let sb = client(transport)
        let config = try #require(try await sb.getEffectiveOcrConfig())
        #expect(!config.isConfigured)
        let input = ImportBatchUploadInput(
            ownerId: "user-42", name: "Batch", targetCollectionId: nil, config: config,
            pages: [.init(fullJpeg: Data([1]), thumbJpeg: Data([2]))]
        )
        await #expect(throws: ImportFunctionError.self) { _ = try await sb.uploadImportBatch(input) }
        #expect(await transport.requests.allSatisfy { $0.method == "GET" })
    }

    @Test("Malformed ISBN success responses report a scan failure")
    func invalidIsbnResponse() async throws {
        let transport = ImportTransport { _ in ok(["isbn": "not-an-isbn"]) }
        await #expect(throws: ImportFunctionError.self) { _ = try await client(transport).scanIsbn(imageBase64: "IMG") }
    }

    // MARK: Pure helpers

    @Test("ISBN normalization, PDF source URL, and Open Library parsing")
    func helpers() {
        #expect(ISBN.normalize("0-306-40615-x") == "030640615X")
        #expect(ISBN.normalize("978 0 306 40615 7") == "9780306406157")
        #expect(ISBN.normalize("12345") == nil)

        #expect(PdfSourceURLExtractor.firstURL(in: "Printed from https://cook.example/r/1). Page 1") == "https://cook.example/r/1")
        #expect(PdfSourceURLExtractor.firstURL(in: "see www.food.example/pie,") == "https://www.food.example/pie")
        let lines = ["12/1/26, 9:00 AM Best Pie", "Ingredients", "1 cup flour", "Bake.", "https://pie.example/best 1/2"]
        #expect(PdfSourceURLExtractor.findSourceURL(pageLines: lines) == "https://pie.example/best")
        #expect(PdfSourceURLExtractor.findSourceURL(pageLines: ["no urls here"]) == nil)

        let ol = Data(#"{"ISBN:9780306406157":{"title":"Pie","authors":[{"name":"A"},{"name":"B"}],"publishers":[{"name":"P"}],"publish_date":"May 2011","cover":{"medium":"m.jpg","large":"l.jpg"}}}"#.utf8)
        let meta = OpenLibrary.parseMetadata(ol, isbn: "9780306406157")
        #expect(meta == BookMetadata(title: "Pie", author: "A, B", publisher: "P", publicationYear: 2011, coverUrl: "l.jpg"))
        #expect(OpenLibrary.parseMetadata(Data("{}".utf8), isbn: "1") == nil)
    }

    @Test("Draft decoder tolerates junk and string-only arrays")
    func draftDecoderTolerance() {
        let drafts = ImportDraftDecoder.decodeDrafts([
            ["title": "Soup", "ingredients": ["2 cups stock", 42], "instructions": ["Simmer."], "servings": 2],
            "junk",
            [:] as [String: Any],
        ] as [Any])
        #expect(drafts.count == 1)
        #expect(drafts[0].servings?.amount == 2)
        #expect(drafts[0].ingredients.first?.name.isEmpty == false)
        #expect(drafts[0].instructions.first?.text == "Simmer.")
        #expect(ImportDraftDecoder.decodeDrafts(nil).isEmpty)
    }

    // MARK: Grouping, reorganize & volume shutter

    @Test("VolumeShutterDirection maps up to continue-previous and down to new recipe")
    func volumeShutterDirection() {
        #expect(VolumeShutterDirection.down.joinsPrevious(existingPageCount: 0) == false)
        #expect(VolumeShutterDirection.down.joinsPrevious(existingPageCount: 3) == false)
        #expect(VolumeShutterDirection.up.joinsPrevious(existingPageCount: 0) == false)
        #expect(VolumeShutterDirection.up.joinsPrevious(existingPageCount: 1) == true)
        #expect(VolumeShutterDirection.up.joinsPrevious(existingPageCount: 5) == true)
    }

    @Test("ImportGroupingModel derives groups, toggles splits, and builds finalize payloads")
    func groupingModel() {
        #expect(ImportGroupingModel.initialRemovedSplits(joinsPrevious: []).isEmpty)
        #expect(ImportGroupingModel.initialRemovedSplits(joinsPrevious: [true]).isEmpty)
        let initial = ImportGroupingModel.initialRemovedSplits(joinsPrevious: [true, true, false, true])
        #expect(initial == [0, 2])
        let items = [
            ImportItem(id: "i0", batchId: "b", pageIndex: 0),
            ImportItem(id: "i1", batchId: "b", pageIndex: 1),
            ImportItem(id: "i2", batchId: "b", pageIndex: 2),
            ImportItem(id: "i3", batchId: "b", pageIndex: 3),
        ]
        let groups = ImportGroupingModel.deriveGroups(items, removedSplits: initial)
        #expect(ImportGroupingModel.buildFinalizePayload(groups) == [["i0", "i1"], ["i2", "i3"]])

        let toggled = ImportGroupingModel.toggleSplit(initial, at: 0)
        #expect(toggled == [2])
        let mergedAll = ImportGroupingModel.mergeAllSplits(pageCount: 4)
        #expect(mergedAll == [0, 1, 2])
        #expect(ImportGroupingModel.deriveGroups(items, removedSplits: mergedAll).count == 1)
        #expect(ImportGroupingModel.mergeAllSplits(pageCount: 1).isEmpty)
    }

    @Test("uploadImportBatch with awaitGrouping uploads every page as AWAITING_GROUPING without kicking OCR")
    func uploadAwaitGrouping() async throws {
        let transport = ImportTransport { _ in HTTPResponse(statusCode: 200, body: Data("null".utf8)) }
        let sb = client(transport)
        let counter = IdCounter()
        let pages = [
            ImportPageUpload(fullJpeg: Data([1]), thumbJpeg: Data([2]), kind: .recipe, joinsPrevious: false),
            ImportPageUpload(fullJpeg: Data([3]), thumbJpeg: Data([4]), kind: .notes, joinsPrevious: true),
        ]
        let input = ImportBatchUploadInput(
            ownerId: "user-42",
            name: "Book Scan",
            targetCollectionId: "col-1",
            config: OcrBatchConfig(provider: "gemini", model: "gemini-2.5-flash"),
            pages: pages,
            awaitGrouping: true
        )
        let result = try await sb.uploadImportBatch(input, batchId: "batch-g", makeId: { counter.next() })
        #expect(result.itemIds == ["p0", "p1"])
        #expect(result.kickError == nil)

        let reqs = await transport.requests
        // Both pages get full + thumb uploads (4 total)
        let uploads = reqs.filter { $0.url.path.contains("/storage/v1/object/imports/") }
        #expect(uploads.count == 4)
        // ocr_kick must NOT be called
        #expect(!reqs.contains { $0.url.path == "/rest/v1/rpc/ocr_kick" })

        let itemsReq = try #require(reqs.first { $0.url.path == "/rest/v1/import_items" })
        let items = try #require(body(itemsReq) as? [[String: Any]])
        #expect(items.count == 2)
        #expect(items[0]["status"] as? String == "AWAITING_GROUPING")
        #expect(items[1]["status"] as? String == "AWAITING_GROUPING")
        #expect(items[1]["kind"] as? String == "NOTES")
        #expect((items[0]["extra_storage_paths"] as? [String])?.isEmpty == true)
    }

    @Test("Grouping and reorganize RPCs + image replacement hit the expected endpoints")
    func groupingAndReorganizeRPCs() async throws {
        let transport = ImportTransport { req in
            if req.url.path.contains("/storage/v1/object/authenticated/") {
                return HTTPResponse(statusCode: 200, body: Data([0xFF, 0xD8, 0xFF]))
            }
            return HTTPResponse(statusCode: 200, body: Data("null".utf8))
        }
        let sb = client(transport)

        try await sb.updateImportItemKindPreOcr(itemId: "i1", kind: .notes)
        try await sb.finalizeImportGrouping(batchId: "b1", groups: [["i1", "i2"], ["i3"]])
        try await sb.setImportItemKind(itemId: "i3", kind: .toc)
        try await sb.mergeImportItems(primaryId: "i1", absorbIds: ["i2"])
        try await sb.splitImportItem(primaryId: "i1")
        let downloaded = try await sb.downloadImportImage(path: "u/b1/pages/i1.jpg")
        #expect(downloaded == Data([0xFF, 0xD8, 0xFF]))
        try await sb.replaceImportItemImage(
            storagePath: "u/b1/pages/i1.jpg",
            thumbPath: "u/b1/thumbs/i1.jpg",
            fullJpeg: Data([1, 2]),
            thumbJpeg: Data([3, 4])
        )

        let reqs = await transport.requests
        let patchReq = try #require(reqs.first { $0.method == "PATCH" && $0.url.path == "/rest/v1/import_items" })
        #expect(patchReq.url.query?.contains("status=eq.AWAITING_GROUPING") == true)
        #expect((body(patchReq) as? [String: Any])?["kind"] as? String == "NOTES")
        #expect((body(patchReq) as? [String: Any])?["is_toc"] as? Bool == false)

        let finalizeReq = try #require(reqs.first { $0.url.path == "/rest/v1/rpc/import_finalize_grouping" })
        #expect((body(finalizeReq) as? [String: Any])?["p_batch_id"] as? String == "b1")
        #expect((body(finalizeReq) as? [String: Any])?["p_groups"] as? [[String]] == [["i1", "i2"], ["i3"]])

        let kindReq = try #require(reqs.first { $0.url.path == "/rest/v1/rpc/import_set_item_kind" })
        #expect((body(kindReq) as? [String: Any])?["p_kind"] as? String == "TOC")

        let mergeReq = try #require(reqs.first { $0.url.path == "/rest/v1/rpc/import_merge_items" })
        #expect((body(mergeReq) as? [String: Any])?["p_absorb_ids"] as? [String] == ["i2"])

        let splitReq = try #require(reqs.first { $0.url.path == "/rest/v1/rpc/import_split_item" })
        #expect((body(splitReq) as? [String: Any])?["p_primary_id"] as? String == "i1")

        let uploads = reqs.filter { $0.method == "POST" && $0.url.path.contains("/storage/v1/object/imports/") }
        #expect(uploads.count == 2)
    }

    // MARK: ToC, notes & batch management

    @Test("ToC entries read import_toc_entries with batch/item filters and page ordering")
    func tocEntries() async throws {
        let transport = ImportTransport { _ in ok([
            ["id": "t1", "batch_id": "b", "item_id": "i", "owner_id": "u", "title": "Naan", "page_number": 12, "confidence": 0.9],
            ["id": "t2", "batch_id": "b", "item_id": "i", "owner_id": "u", "title": "Dal", "page_number": NSNull(), "confidence": 1],
        ]) }
        let entries = try await client(transport).listImportTocEntries(batchId: "b", itemId: "i")
        #expect(entries.map(\.title) == ["Naan", "Dal"])
        #expect(entries[0].pageNumber == 12)
        #expect(entries[1].pageNumber == nil)
        #expect(entries[0].tocEntry == TocEntry(id: "t1", title: "Naan", pageNumber: 12))
        let req = try #require(await transport.requests.first)
        #expect(req.method == "GET")
        #expect(req.url.path == "/rest/v1/import_toc_entries")
        let q = Dictionary(uniqueKeysWithValues: (URLComponents(url: req.url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        #expect(q["batch_id"] == "eq.b")
        #expect(q["item_id"] == "eq.i")
        #expect(q["order"] == "page_number.asc.nullslast,title.asc,id.asc")
    }

    @Test("Auto-filed note for a NOTES item decodes from collection_notes by import_item_id")
    func importNote() async throws {
        let transport = ImportTransport { _ in ok([[
            "id": "n1", "collection_id": NSNull(), "owner_id": "u", "import_item_id": "i",
            "title": "Foreword", "body": "Cook with joy.", "source_image_text": NSNull(),
            "page_numbers": [3, 4], "sort_order": 2,
        ]]) }
        let note = try #require(try await client(transport).fetchImportNote(itemId: "i"))
        #expect(note.id == "n1")
        #expect(note.collectionId == nil)
        #expect(note.importItemId == "i")
        #expect(note.title == "Foreword")
        #expect(note.pageNumbers == [3, 4])
        #expect(note.sortOrder == 2)
        let req = try #require(await transport.requests.first)
        #expect(req.url.path == "/rest/v1/collection_notes")
        #expect(req.url.query?.contains("import_item_id=eq.i") == true)

        let empty = ImportTransport { _ in ok([]) }
        #expect(try await client(empty).fetchImportNote(itemId: "i") == nil)
    }

    @Test("Rename, mark reviewed, and undo-restore PATCH the expected rows at the expected revision")
    func batchManagementPatches() async throws {
        let transport = ImportTransport { req in
            req.url.path == "/rest/v1/import_items"
                ? ok([["id": "i", "status": "REVIEWED", "updated_at": "2026-07-12T02:00:00+00:00"]])
                : HTTPResponse(statusCode: 204)
        }
        let sb = client(transport)
        try await sb.renameImportBatch(batchId: "b", name: "  Jerusalem  ")
        let reviewed = try await sb.markImportItemReviewed(
            itemId: "i", assignedCollectionId: "col", expectedStatus: .ocrDone, expectedUpdatedAt: "2026-07-12T01:00:00+00:00"
        )
        #expect(reviewed.updatedAt == "2026-07-12T02:00:00+00:00")
        try await sb.restoreImportItemAfterUndo(
            itemId: "i2", drafts: [ImportRecipeDraft(draft: ParsedRecipeDraft(title: "Soup"))], createdRecipeIds: ["r0"],
            acceptedStatus: .reviewed, acceptedUpdatedAt: "2026-07-12T03:00:00+00:00"
        )
        let reqs = await transport.requests
        #expect(reqs.map(\.method) == ["PATCH", "PATCH", "PATCH"])
        #expect(reqs[0].url.path == "/rest/v1/import_batches")
        #expect(reqs[0].url.query?.contains("id=eq.b") == true)
        #expect(body(reqs[0]) as? [String: String] == ["name": "Jerusalem"])
        #expect(reqs[1].url.path == "/rest/v1/import_items")
        #expect(body(reqs[1]) as? [String: String] == ["status": "REVIEWED", "assigned_collection_id": "col"])
        #expect(reqs[1].headers["Prefer"] == "return=representation")
        let reviewFilter = URLComponents(url: reqs[1].url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        #expect(reviewFilter.contains(URLQueryItem(name: "status", value: "eq.OCR_DONE")))
        #expect(reviewFilter.contains(URLQueryItem(name: "updated_at", value: "eq.2026-07-12T01:00:00+00:00")))
        let restore = try #require(body(reqs[2]) as? [String: Any])
        #expect(restore["status"] as? String == "OCR_DONE")
        #expect(restore["created_recipe_ids"] as? [String] == ["r0"])
        #expect(((restore["parsed_drafts_json"] as? [[String: Any]])?.first?["title"]) as? String == "Soup")
        #expect(reqs[2].headers["Prefer"] == "return=representation")
        let filter = URLComponents(url: reqs[2].url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        #expect(filter.contains(URLQueryItem(name: "id", value: "eq.i2")))
        #expect(filter.contains(URLQueryItem(name: "status", value: "eq.REVIEWED")))
        #expect(filter.contains(URLQueryItem(name: "updated_at", value: "eq.2026-07-12T03:00:00+00:00")))
    }

    @Test("Undo restore and review throw REVIEW_CHANGED when the row moved on (0 rows)")
    func revisionCheckedUndoAndReview() async throws {
        let transport = ImportTransport { _ in ok([]) }
        let sb = client(transport)
        do {
            try await sb.restoreImportItemAfterUndo(
                itemId: "i", drafts: [], createdRecipeIds: [], acceptedStatus: .reviewed, acceptedUpdatedAt: "rev-1"
            )
            Issue.record("expected REVIEW_CHANGED")
        } catch let error as ImportFunctionError {
            #expect(error.code == "REVIEW_CHANGED")
        }
        do {
            try await sb.markImportItemReviewed(
                itemId: "i", assignedCollectionId: nil, expectedStatus: .ocrDone, expectedUpdatedAt: "rev-1"
            )
            Issue.record("expected REVIEW_CHANGED")
        } catch let error as ImportFunctionError {
            #expect(error.code == "REVIEW_CHANGED")
        }
        // A page the worker owns can't be marked reviewed at all (no request).
        let before = await transport.requests.count
        await #expect(throws: ImportFunctionError.self) {
            try await sb.markImportItemReviewed(
                itemId: "i", assignedCollectionId: nil, expectedStatus: .pending, expectedUpdatedAt: nil
            )
        }
        #expect(await transport.requests.count == before)
        // An accept returns the post-accept row so Undo can pin its revision.
        let accepting = ImportTransport { _ in
            ok([["id": "i1", "status": "REVIEWED", "updated_at": "rev-after-accept"]])
        }
        let draft = try #require(ImportDraftDecoder.decodeDraft(sampleDraft()))
        let item = ImportItem(id: "i1", batchId: "b", status: .ocrDone, parsedDrafts: [draft], updatedAt: "rev-0")
        let accepted = try await client(accepting).markImportItemAccepted(item, acceptedDraftIndices: [0], recipeIds: ["r1"])
        #expect(accepted.updatedAt == "rev-after-accept")
        #expect(accepted.status == .reviewed)
        #expect(await accepting.requests.first?.url.query?.contains("select=*") == true)
    }

    @Test("Batch ToC entries paginate past PostgREST's response limit")
    func tocEntriesPaginate() async throws {
        let transport = ImportTransport { req in
            if req.url.query?.contains("offset=0") == true {
                return ok((0..<500).map { ["id": "t\($0)", "batch_id": "b", "title": "Recipe \($0)", "page_number": $0 + 1] })
            }
            return ok([["id": "last", "batch_id": "b", "title": "Zucchini", "page_number": NSNull()]])
        }
        let entries = try await client(transport).listImportTocEntries(batchId: "b")
        #expect(entries.count == 501)
        #expect(entries.last?.id == "last")
        let reqs = await transport.requests
        #expect(reqs.count == 2)
        #expect(reqs.last?.url.query?.contains("offset=500") == true)
        #expect(reqs.allSatisfy { $0.url.query?.contains("order=page_number.asc.nullslast,title.asc,id.asc") == true })
    }

    @Test("Disabled fallback snapshots no fallback instead of defaulting to GPT-5.4")
    func fallbackDisabled() async throws {
        let transport = ImportTransport { req in
            switch req.url.path {
            case "/rest/v1/user_ocr_prefs": ok([["provider": "gemini", "model": "gemini-2.5-pro"]])
            case "/rest/v1/user_ocr_keys": ok([["provider": "gemini", "endpoint": "default"]])
            default: ok([])
            }
        }
        let disabled = try #require(try await client(transport).getEffectiveOcrConfig(fallback: nil, fallbackDisabled: true))
        #expect(disabled.fallbackProvider == nil)
        #expect(disabled.fallbackModel == nil)
        #expect(disabled.fallbackEndpoint == nil)
        // Unset (not disabled) still resolves the default.
        let unset = try #require(try await client(transport).getEffectiveOcrConfig(fallback: nil))
        #expect(unset.fallbackModel == "gpt-5.4")
        #expect(unset.fallbackProvider == "openai-compatible")
    }

    @Test("Grouped items can't be absorbed; Ungroup needs a discarded row per continuation")
    func groupedMergeAndUngroupGuards() async throws {
        let grouped = ImportItem(id: "b", batchId: "x", storagePath: "u/x/pages/b.jpg", extraStoragePaths: ["u/x/pages/c.jpg"])
        let single = ImportItem(id: "d", batchId: "x", storagePath: "u/x/pages/d.jpg")
        #expect(ImportGroupingModel.canAbsorb([single]))
        #expect(!ImportGroupingModel.canAbsorb([single, grouped]))

        let transport = ImportTransport { _ in ok(NSNull()) }
        let sb = client(transport)
        let primary = ImportItem(id: "a", batchId: "x")
        do {
            try await sb.mergeImportItems(primary: primary, absorbing: [grouped])
            Issue.record("expected GROUPED_ITEM")
        } catch let error as ImportFunctionError {
            #expect(error.code == "GROUPED_ITEM")
        }
        #expect(await transport.requests.isEmpty)
        try await sb.mergeImportItems(primary: primary, absorbing: [single])
        #expect(await transport.requests.count == 1)

        // Native upload without per-page rows: no discarded continuation → no Ungroup.
        #expect(!ImportGroupingModel.canUngroup(grouped, batchItems: [grouped]))
        let liveC = ImportItem(id: "c", batchId: "x", storagePath: "u/x/pages/c.jpg", status: .pending)
        #expect(!ImportGroupingModel.canUngroup(grouped, batchItems: [grouped, liveC]))
        let discardedC = ImportItem(id: "c", batchId: "x", storagePath: "u/x/pages/c.jpg", status: .discarded)
        #expect(ImportGroupingModel.canUngroup(grouped, batchItems: [grouped, discardedC]))
        #expect(!ImportGroupingModel.canUngroup(single, batchItems: [single]))
    }

    @Test("Clearing batch storage calls clear_my_import_storage then removes the returned paths only")
    func clearStorage() async throws {
        let paths = (0..<501).map { "u/b/pages/\($0).jpg" }
        let transport = ImportTransport { req in
            switch (req.method, req.url.path) {
            case ("POST", "/rest/v1/rpc/clear_my_import_storage"): return ok(paths)
            default: return ok([])
            }
        }
        let removed = try await client(transport).clearImportStorage(.batch("b"))
        #expect(removed == 501)
        let reqs = await transport.requests
        #expect(body(reqs[0]) as? [String: String] == ["p_scope": "batch", "p_id": "b"])
        let removals = reqs.filter { $0.method == "DELETE" && $0.url.path == "/storage/v1/object/imports" }
        #expect(removals.count == 2)
        #expect((body(removals[0]) as? [String: [String]])?["prefixes"]?.count == 500)
        #expect((body(removals[1]) as? [String: [String]])?["prefixes"] == ["u/b/pages/500.jpg"])
        #expect(!reqs.contains { $0.url.path.contains("import_batches") })

        let none = ImportTransport { _ in ok([]) }
        #expect(try await client(none).clearImportStorage(.all) == 0)
        let allReq = try #require(await none.requests.first)
        #expect(body(allReq) as? [String: String] == ["p_scope": "all"])
    }

    @Test("Batch filter chips and auto-accept bar match the web rules")
    func filtersAndAutoAccept() {
        func ing(_ n: String) -> Ingredient { Ingredient.vague(name: n) }
        let clean = ParsedRecipeDraft(
            title: "Soup", ingredients: [ing("a"), ing("b"), ing("c")],
            instructions: [Instruction(stepNumber: 1, text: "Stir.")]
        )
        var partial = clean
        partial.complete = false
        var leftover = clean
        leftover.leftover = ["??"]
        var thin = clean
        thin.ingredients = [ing("a")]
        #expect(ImportAutoAccept.isDraftAutoAcceptable(clean))
        #expect(!ImportAutoAccept.isDraftAutoAcceptable(partial))
        #expect(!ImportAutoAccept.isDraftAutoAcceptable(leftover))
        #expect(!ImportAutoAccept.isDraftAutoAcceptable(thin))

        let ready = ImportItem(id: "r", batchId: "b", status: .ocrDone, parsedDrafts: [clean, thin, clean])
        #expect(ImportAutoAccept.draftIndices(ready, batchTargetCollectionId: "col") == [0, 2])
        #expect(ImportAutoAccept.draftIndices(ready, batchTargetCollectionId: nil) == [])
        let toc = ImportItem(id: "t", batchId: "b", kind: "TOC", status: .ocrDone, parsedDrafts: [clean])
        #expect(ImportAutoAccept.draftIndices(toc, batchTargetCollectionId: "col") == [])

        let notes = ImportItem(id: "n", batchId: "b", kind: "NOTES", status: .ocrDone)
        let refused = ImportItem(id: "x", batchId: "b", status: .needsFallback)
        let failed = ImportItem(id: "f", batchId: "b", status: .ocrFailed, lastError: "boom")
        let grouping = ImportItem(id: "g", batchId: "b", status: .awaitingGrouping)
        let claimed = ImportItem(id: "c", batchId: "b", status: .claimed)
        let done = ImportItem(id: "d", batchId: "b", status: .reviewed)
        let discarded = ImportItem(id: "z", batchId: "b", storagePath: "p/z", status: .discarded)
        let all = [ready, toc, notes, refused, failed, grouping, claimed, done, discarded]
        func ids(_ f: ImportBatchFilter) -> [String] { all.filter { f.matches($0) }.map(\.id) }
        #expect(ids(.ready) == ["r", "t"])
        #expect(ids(.notes) == ["n"])
        #expect(ids(.toc) == ["t"])
        #expect(ids(.refused) == ["x"])
        #expect(ids(.failed) == ["f"])
        #expect(ids(.grouping) == ["g"])
        #expect(ids(.processing) == ["c"])
        #expect(ids(.done) == ["d"])
        #expect(!ids(.all).contains("z"))
        #expect(ImportBatchFilter.isMergeAbsorbed(discarded, absorbedPaths: ["p/z"]))
        #expect(!ImportBatchFilter.isMergeAbsorbed(done, absorbedPaths: [""]))
    }
}

private final class IdCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func next() -> String {
        lock.lock()
        defer { lock.unlock() }
        let id = "p\(n)"
        n += 1
        return id
    }
}
