import CookYourBooksData
import CookYourBooksDomain
import CookYourBooksSync
import Foundation
import Testing

actor MockTransport: HTTPTransport {
    var handlers: [(String, @Sendable (HTTPRequest) -> HTTPResponse)] = []
    var recordedRequests: [HTTPRequest] = []

    func register(pathContains needle: String, handler: @escaping @Sendable (HTTPRequest) -> HTTPResponse) {
        handlers.append((needle, handler))
    }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        recordedRequests.append(request)
        let full = request.url.absoluteString
        for (needle, handler) in handlers {
            if full.contains(needle) {
                return handler(request)
            }
        }
        return HTTPResponse(statusCode: 200, body: Data("[]".utf8))
    }
}

@Suite("CookYourBooksSync MessagePack & SyncEngine Tests")
struct SyncTests {
    @Test("MessagePack encode/decode round-trip and ColumnarTable decoding")
    func messagePackColumnarRoundTrip() throws {
        let envelope: MessagePackValue = .map([
            "schemaVersion": .int(1),
            "generatedAt": .string("2026-12-06T12:00:00Z"),
            "collections": .map([
                "cols": .array([.string("id"), .string("title"), .string("is_public"), .string("publication_year")]),
                "rows": .array([
                    .array([.string("c1"), .string("The Food Lab"), .bool(false), .int(2015)]),
                    .array([.string("c2"), .string("Pastry Notes"), .bool(true), .null]),
                ]),
            ]),
        ])

        let encoded = MessagePackCodec.encode(envelope)
        let decoded = try MessagePackCodec.decode(encoded)
        #expect(decoded == envelope)

        let table = ColumnarTable(from: decoded.mapValue?["collections"])
        let rows = table?.decodedRows() ?? []
        #expect(rows.count == 2)
        #expect(rows[0]["title"]?.stringValue == "The Food Lab")
        #expect(rows[0]["publication_year"]?.intValue == 2015)
        #expect(rows[1]["is_public"]?.boolValue == true)
    }

    @Test("Full 2-stage progressive snapshot sync + incremental keyset + batched outbox push")
    func endToEndSyncCycle() async throws {
        let db = try CookYourBooksDatabase.inMemory()
        let repo = LibraryRepository(database: db)
        let transport = MockTransport()

        let metaPayload = MessagePackCodec.encode(.map([
            "schemaVersion": .int(1),
            "generatedAt": .string("2026-12-06T12:00:00Z"),
            "collections": .map([
                "cols": .array([.string("id"), .string("owner_id"), .string("title"), .string("source_type"), .string("updated_at")]),
                "rows": .array([
                    .array([.string("col-1"), .string("user-42"), .string("Six Seasons"), .string("PUBLISHED_BOOK"), .string("2026-12-06T11:00:00Z")]),
                ]),
            ]),
            "recipes": .map([
                "cols": .array([.string("id"), .string("collection_id"), .string("title"), .string("has_content"), .string("starred"), .string("updated_at")]),
                "rows": .array([
                    .array([.string("rec-1"), .string("col-1"), .string("Charred Snap Peas"), .bool(true), .bool(true), .string("2026-12-06T11:05:00Z")]),
                ]),
            ]),
        ]))

        let bodiesPayload = MessagePackCodec.encode(.map([
            "schemaVersion": .int(1),
            "recipeBodies": .map([
                "cols": .array([.string("id"), .string("ingredients"), .string("instructions")]),
                "rows": .array([
                    .array([
                        .string("rec-1"),
                        .array([
                            .map([
                                "id": .string("ing-1"),
                                "type": .string("MEASURED"),
                                "name": .string("sugar snap peas"),
                                "quantity": .map(["type": .string("EXACT"), "amount": .double(1), "unit": .string("pound")]),
                            ]),
                        ]),
                        .array([
                            .map(["id": .string("step-1"), "stepNumber": .int(1), "text": .string("Blister in cast iron skillet.")]),
                        ]),
                    ]),
                ]),
            ]),
        ]))

        await transport.register(pathContains: "functions/v1/library-snapshot") { req in
            let bodyStr = req.body.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            if bodyStr.contains("\"bodies\"") {
                return HTTPResponse(statusCode: 200, body: bodiesPayload)
            }
            return HTTPResponse(statusCode: 200, body: metaPayload)
        }

        await transport.register(pathContains: "rest/v1/rpc/save_recipes_graph") { _ in
            HTTPResponse(statusCode: 200, body: Data("null".utf8))
        }

        let client = SupabaseClient(
            config: SupabaseConfig(url: URL(string: "https://example.supabase.co")!, anonKey: "anon"),
            transport: transport,
            session: AuthSession(
                accessToken: "header.eyJzdWIiOiJ1c2VyLTQyIn0.sig",
                refreshToken: "ref",
                expiresAt: Date().addingTimeInterval(3600),
                userId: "user-42"
            )
        )

        let engine = SyncEngine(client: client, repository: repo)

        // First sync uses 2-stage progressive snapshot
        let report1 = try await engine.syncNow()
        #expect(report1.usedSnapshot == true)
        #expect(report1.collectionsPulled == 1)
        #expect(report1.recipesPulled == 1)
        #expect(report1.bodiesPulled == 1)

        // Verify hydrated recipe + FTS5 indexed from Stage 2 body
        let hydrated = try repo.fetchRecipe(id: "rec-1")
        #expect(hydrated?.recipe.title == "Charred Snap Peas")
        #expect(hydrated?.recipe.ingredients.first?.name == "sugar snap peas")
        #expect(try repo.searchRecipesFTS(ownerId: "user-42", query: "snap peas").first?.recipeId == "rec-1")

        // Local offline edit -> enqueued in outbox -> pushed via batched save_recipes_graph on next sync
        try repo.saveRecipe(Recipe(id: "rec-local", title: "Local Miso Glaze"), collectionId: "col-1")
        #expect(try repo.countPendingOutbox() == 1)

        let report2 = try await engine.syncNow()
        #expect(report2.usedSnapshot == false) // now incremental!
        #expect(report2.outboxPushed == 1)
        #expect(try repo.countPendingOutbox() == 0)

        let requests = await transport.recordedRequests
        #expect(requests.contains { $0.url.absoluteString.contains("rpc/save_recipes_graph") })
    }
}
