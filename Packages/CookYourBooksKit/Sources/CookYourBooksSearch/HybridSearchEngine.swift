import CookYourBooksData
import CookYourBooksDomain
import Foundation

public protocol QueryEmbedder: Sendable {
    func embed(_ text: String) async throws -> [Float]
}

public struct SearchTiming: Sendable, Hashable {
    public let query: String
    public let mode: String
    public let literalMs: Double
    public let embedMs: Double
    public let cosineMs: Double
    public let metadataMs: Double
    public let totalMs: Double
    public let vectorsScanned: Int
    public let hitCount: Int
}

public struct SearchResponse: Sendable {
    public let hits: [RecipeSearchHit]
    public let timing: SearchTiming
}

/// Hybrid FTS5 + SIMD vector semantic search engine.
/// Calibrated identically to `apps/web/src/search/semanticSearch.ts`.
public actor HybridSearchEngine {
    public static let defaultLimit = 200
    public static let absFloor: Float = 0.78
    public static let relativeWindow: Float = 0.05

    private let repository: LibraryRepository
    private let embedder: (any QueryEmbedder)?
    private var cachedOwnerId: String?
    private var cachedIndex: VectorIndex?

    public init(repository: LibraryRepository, embedder: (any QueryEmbedder)? = nil) {
        self.repository = repository
        self.embedder = embedder
    }

    /// Adaptive cosine cutoff calibrated for `gte-small`'s compressed high similarity band.
    public static func adaptiveFloor(topScore: Float) -> Float {
        max(absFloor, topScore - relativeWindow)
    }

    /// Merge exact/FTS5 hits ahead of semantic extras, deduplicating by `recipeId`.
    public static func mergeLiteralAndSemantic(
        literal: [RecipeSearchHit],
        semantic: [RecipeSearchHit],
        limit: Int
    ) -> [RecipeSearchHit] {
        var seen = Set(literal.prefix(limit).map(\.recipeId))
        var out = Array(literal.prefix(limit))
        for hit in semantic {
            if out.count >= limit { break }
            if seen.insert(hit.recipeId).inserted {
                out.append(hit)
            }
        }
        return out
    }

    /// Call whenever local `recipe_embeddings` change so the next semantic query re-hydrates.
    public func invalidateVectors() {
        cachedIndex = nil
        cachedOwnerId = nil
    }

    public func search(ownerId: String, query: String, limit: Int = HybridSearchEngine.defaultLimit) async throws -> SearchResponse {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let totalStart = ContinuousClock.now
        guard !trimmed.isEmpty else {
            return SearchResponse(
                hits: [],
                timing: SearchTiming(
                    query: "", mode: "empty", literalMs: 0, embedMs: 0,
                    cosineMs: 0, metadataMs: 0, totalMs: 0, vectorsScanned: 0, hitCount: 0
                )
            )
        }

        let litStart = ContinuousClock.now
        let literalHits = try repository.searchRecipesFTS(ownerId: ownerId, query: trimmed, limit: limit)
        let literalMs = Self.ms(from: litStart)

        guard let embedder else {
            return SearchResponse(
                hits: literalHits,
                timing: SearchTiming(
                    query: trimmed, mode: "fts5", literalMs: literalMs, embedMs: 0,
                    cosineMs: 0, metadataMs: 0, totalMs: Self.ms(from: totalStart),
                    vectorsScanned: 0, hitCount: literalHits.count
                )
            )
        }

        let index = try loadIndexIfNeeded(ownerId: ownerId)
        guard index.count > 0 else {
            return SearchResponse(
                hits: literalHits,
                timing: SearchTiming(
                    query: trimmed, mode: "fts5", literalMs: literalMs, embedMs: 0,
                    cosineMs: 0, metadataMs: 0, totalMs: Self.ms(from: totalStart),
                    vectorsScanned: 0, hitCount: literalHits.count
                )
            )
        }

        let embedStart = ContinuousClock.now
        let rawQueryVec = try await embedder.embed(trimmed)
        let queryVec = VectorIndex.l2Normalize(rawQueryVec)
        let embedMs = Self.ms(from: embedStart)

        let cosStart = ContinuousClock.now
        let scored = index.topK(query: queryVec, limit: limit)
        let cosineMs = Self.ms(from: cosStart)

        var semanticHits: [RecipeSearchHit] = []
        var metadataMs: Double = 0
        if let top = scored.first {
            let floor = Self.adaptiveFloor(topScore: top.score)
            let kept = scored.prefix { $0.score >= floor }
            if !kept.isEmpty {
                let metaStart = ContinuousClock.now
                let metaRows = try repository.listSearchHitsByIds(ownerId: ownerId, ids: kept.map(\.recipeId))
                metadataMs = Self.ms(from: metaStart)
                let byId = Dictionary(uniqueKeysWithValues: metaRows.map { ($0.recipeId, $0) })
                semanticHits = kept.compactMap { item -> RecipeSearchHit? in
                    guard let m = byId[item.recipeId] else { return nil }
                    return RecipeSearchHit(
                        recipeId: m.recipeId,
                        collectionId: m.collectionId,
                        collectionTitle: m.collectionTitle,
                        title: m.title,
                        bookTitle: m.bookTitle,
                        coverImagePath: m.coverImagePath,
                        starred: m.starred,
                        hasContent: m.hasContent,
                        isHouseholdShared: m.isHouseholdShared,
                        score: Double(item.score)
                    )
                }
            }
        }

        let merged = Self.mergeLiteralAndSemantic(literal: literalHits, semantic: semanticHits, limit: limit)
        return SearchResponse(
            hits: merged,
            timing: SearchTiming(
                query: trimmed,
                mode: "hybrid",
                literalMs: literalMs,
                embedMs: embedMs,
                cosineMs: cosineMs,
                metadataMs: metadataMs,
                totalMs: Self.ms(from: totalStart),
                vectorsScanned: index.count,
                hitCount: merged.count
            )
        )
    }

    private func loadIndexIfNeeded(ownerId: String) throws -> VectorIndex {
        if let cachedIndex, cachedOwnerId == ownerId {
            return cachedIndex
        }
        let rows = try repository.listEmbeddingVectors(ownerId: ownerId)
        let idx = VectorIndex(entries: rows)
        cachedOwnerId = ownerId
        cachedIndex = idx
        return idx
    }

    private static func ms(from start: ContinuousClock.Instant) -> Double {
        let d = start.duration(to: .now)
        return Double(d.components.seconds) * 1000.0 + Double(d.components.attoseconds) / 1e15
    }
}
