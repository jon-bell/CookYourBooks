import CookYourBooksData
import CookYourBooksDomain
import Foundation

public protocol QueryEmbedder: Sendable {
    func embed(_ text: String) async throws -> [Float]
}

/// Search modes reported in `SearchTiming.mode`.
public enum SearchMode {
    public static let empty = "empty"
    /// Literal FTS5 only (no embedder configured, or no local vectors yet).
    public static let fts5 = "fts5"
    /// Literal FTS5 because the embedder failed (offline, timeout, not deployed).
    public static let fts5Fallback = "fts5_fallback"
    public static let hybrid = "hybrid"
}

/// Errors a `QueryEmbedder` may throw. Any embedder error makes `HybridSearchEngine`
/// degrade to literal results (`mode == "fts5_fallback"`).
public enum QueryEmbedderError: Error, Sendable, LocalizedError, Equatable {
    case unavailable(String)
    case timedOut
    case dimensionMismatch(expected: Int, got: Int)

    public var errorDescription: String? {
        switch self {
        case .unavailable(let why): "Query embedder unavailable: \(why)"
        case .timedOut: "Query embedding timed out"
        case .dimensionMismatch(let e, let g): "Query embedding has \(g) dimensions, expected \(e)"
        }
    }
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
    /// Why the semantic stage was skipped when `mode == "fts5_fallback"`.
    public let fallbackReason: String?

    public init(
        query: String, mode: String, literalMs: Double, embedMs: Double, cosineMs: Double,
        metadataMs: Double, totalMs: Double, vectorsScanned: Int, hitCount: Int,
        fallbackReason: String? = nil
    ) {
        self.query = query
        self.mode = mode
        self.literalMs = literalMs
        self.embedMs = embedMs
        self.cosineMs = cosineMs
        self.metadataMs = metadataMs
        self.totalMs = totalMs
        self.vectorsScanned = vectorsScanned
        self.hitCount = hitCount
        self.fallbackReason = fallbackReason
    }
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
                    query: "", mode: SearchMode.empty, literalMs: 0, embedMs: 0,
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
                    query: trimmed, mode: SearchMode.fts5, literalMs: literalMs, embedMs: 0,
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
                    query: trimmed, mode: SearchMode.fts5, literalMs: literalMs, embedMs: 0,
                    cosineMs: 0, metadataMs: 0, totalMs: Self.ms(from: totalStart),
                    vectorsScanned: 0, hitCount: literalHits.count
                )
            )
        }

        let embedStart = ContinuousClock.now
        let rawQueryVec: [Float]
        do {
            rawQueryVec = try await embedder.embed(trimmed)
            guard rawQueryVec.count == index.dimension else {
                throw QueryEmbedderError.dimensionMismatch(expected: index.dimension, got: rawQueryVec.count)
            }
        } catch {
            // The literal results are already in hand: an unreachable / slow / undeployed
            // embedder must never hide them. A cancelled search still propagates.
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            return SearchResponse(
                hits: literalHits,
                timing: SearchTiming(
                    query: trimmed, mode: SearchMode.fts5Fallback, literalMs: literalMs,
                    embedMs: Self.ms(from: embedStart), cosineMs: 0, metadataMs: 0,
                    totalMs: Self.ms(from: totalStart), vectorsScanned: index.count,
                    hitCount: literalHits.count,
                    fallbackReason: (error as? LocalizedError)?.errorDescription ?? String(describing: error)
                )
            )
        }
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
                mode: SearchMode.hybrid,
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
