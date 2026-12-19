import CookYourBooksData
import CookYourBooksDomain
import CookYourBooksSearch
import Foundation
import Testing

struct MockEmbedder: QueryEmbedder {
    let vector: [Float]
    func embed(_ text: String) async throws -> [Float] { vector }
}

struct FailingEmbedder: QueryEmbedder {
    let error: any Error
    func embed(_ text: String) async throws -> [Float] { throw error }
}

@Suite("CookYourBooksSearch Hybrid & SIMD Vector Tests")
struct SearchTests {
    @Test("Adaptive floor and literal-first hybrid merge")
    func adaptiveFloorAndMerge() {
        #expect(abs(HybridSearchEngine.adaptiveFloor(topScore: 0.92) - 0.87) < 0.001)
        #expect(abs(HybridSearchEngine.adaptiveFloor(topScore: 0.80) - 0.78) < 0.001)

        let lit = [RecipeSearchHit(recipeId: "r1", collectionId: "c1", collectionTitle: "Book", title: "Summer Salad")]
        let sem = [
            RecipeSearchHit(recipeId: "r1", collectionId: "c1", collectionTitle: "Book", title: "Summer Salad", score: 0.92),
            RecipeSearchHit(recipeId: "r2", collectionId: "c1", collectionTitle: "Book", title: "Gazpacho", score: 0.88),
        ]
        let merged = HybridSearchEngine.mergeLiteralAndSemantic(literal: lit, semantic: sem, limit: 10)
        #expect(merged.map(\.recipeId) == ["r1", "r2"])
        #expect(merged[0].score == nil) // literal preserved first
        #expect(merged[1].score == 0.88)
    }

    @Test("Hybrid search combines FTS5 literal hits with vector semantic hits")
    func hybridSearchIntegration() async throws {
        let db = try CookYourBooksDatabase.inMemory()
        let repo = LibraryRepository(database: db)
        let ownerId = "u1"

        try repo.saveCollection(.personal(id: "c1", ownerId: ownerId, title: "Favorites"), ownerId: ownerId)
        try repo.saveRecipe(Recipe(id: "r-literal", title: "Crispy Tofu Bowl"), collectionId: "c1")
        try repo.saveRecipe(Recipe(id: "r-semantic", title: "Silken Bean Curd Stir-Fry"), collectionId: "c1")
        try repo.saveRecipe(Recipe(id: "r-unrelated", title: "Chocolate Cake"), collectionId: "c1")

        var vMatch = [Float](repeating: 0, count: 384)
        vMatch[0] = 1.0
        var vUnrelated = [Float](repeating: 0, count: 384)
        vUnrelated[1] = 1.0

        try repo.upsertEmbeddingsBatch([
            RecipeEmbeddingRecord(recipeId: "r-semantic", vector: vMatch, textHash: "h1"),
            RecipeEmbeddingRecord(recipeId: "r-unrelated", vector: vUnrelated, textHash: "h2"),
        ])

        let engine = HybridSearchEngine(repository: repo, embedder: MockEmbedder(vector: vMatch))
        let response = try await engine.search(ownerId: ownerId, query: "tofu")
        #expect(response.timing.mode == "hybrid")
        #expect(response.hits.map(\.recipeId) == ["r-literal", "r-semantic"])
        #expect(!response.hits.contains { $0.recipeId == "r-unrelated" })
    }

    @Test("Embedder failure degrades to literal FTS5 hits instead of throwing")
    func embedderFailureFallsBackToLiteral() async throws {
        let db = try CookYourBooksDatabase.inMemory()
        let repo = LibraryRepository(database: db)
        let ownerId = "u1"
        try repo.saveCollection(.personal(id: "c1", ownerId: ownerId, title: "Favorites"), ownerId: ownerId)
        try repo.saveRecipe(Recipe(id: "r-literal", title: "Crispy Tofu Bowl"), collectionId: "c1")
        try repo.saveRecipe(Recipe(id: "r-semantic", title: "Silken Bean Curd Stir-Fry"), collectionId: "c1")
        var v = [Float](repeating: 0, count: 384)
        v[0] = 1.0
        try repo.upsertEmbeddingsBatch([RecipeEmbeddingRecord(recipeId: "r-semantic", vector: v, textHash: "h1")])

        for error: any Error in [
            QueryEmbedderError.unavailable("offline"),
            QueryEmbedderError.timedOut,
            URLError(.notConnectedToInternet),
        ] {
            let engine = HybridSearchEngine(repository: repo, embedder: FailingEmbedder(error: error))
            let response = try await engine.search(ownerId: ownerId, query: "tofu")
            #expect(response.timing.mode == SearchMode.fts5Fallback)
            #expect(response.timing.fallbackReason != nil)
            #expect(response.timing.vectorsScanned == 1)
            #expect(response.hits.map(\.recipeId) == ["r-literal"])
        }

        // A wrong-dimension vector is treated the same way rather than scoring garbage.
        let short = HybridSearchEngine(repository: repo, embedder: MockEmbedder(vector: [1, 0, 0]))
        let r = try await short.search(ownerId: ownerId, query: "tofu")
        #expect(r.timing.mode == SearchMode.fts5Fallback)
        #expect(r.hits.map(\.recipeId) == ["r-literal"])
    }

    @Test("Embedder cancellation still propagates")
    func embedderCancellationPropagates() async throws {
        let db = try CookYourBooksDatabase.inMemory()
        let repo = LibraryRepository(database: db)
        try repo.saveCollection(.personal(id: "c1", ownerId: "u1", title: "F"), ownerId: "u1")
        try repo.saveRecipe(Recipe(id: "r1", title: "Tofu"), collectionId: "c1")
        var v = [Float](repeating: 0, count: 384)
        v[0] = 1
        try repo.upsertEmbeddingsBatch([RecipeEmbeddingRecord(recipeId: "r1", vector: v, textHash: "h")])
        let engine = HybridSearchEngine(repository: repo, embedder: FailingEmbedder(error: CancellationError()))
        await #expect(throws: CancellationError.self) {
            _ = try await engine.search(ownerId: "u1", query: "tofu")
        }
    }

    @Test("16,000 × 384d SIMD vector cosine scoring benchmark")
    func vectorScoringBenchmark() {
        let count = 16_000
        let dim = 384
        var ids: [String] = []
        var vectors: [[Float]] = []
        ids.reserveCapacity(count)
        vectors.reserveCapacity(count)

        var base = [Float](repeating: 0, count: dim)
        for i in 0..<dim { base[i] = Float(sin(Double(i))) }
        let query = VectorIndex.l2Normalize(base)

        for n in 0..<count {
            ids.append("r-\(n)")
            var v = [Float](repeating: 0, count: dim)
            v[n % dim] = 1.0
            vectors.append(v)
        }
        // Make row 12345 an exact match
        vectors[12_345] = query

        let index = VectorIndex(dimension: dim, recipeIds: ids, vectors: vectors)

        let t0 = ContinuousClock.now
        let top = index.topK(query: query, limit: 200)
        let elapsed = t0.duration(to: .now)

        print("[BENCH 16k x 384d SIMD cosine] topK=\(elapsed)")
        #expect(top.first?.recipeId == "r-12345")
        #expect((top.first?.score ?? 0) > 0.999)
        #expect(elapsed < .milliseconds(250), "16k x 384d cosine scoring took \(elapsed)")
    }
}
