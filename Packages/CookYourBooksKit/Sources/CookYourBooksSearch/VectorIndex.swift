import CookYourBooksData
import CookYourBooksDomain
import Foundation
#if canImport(Accelerate)
import Accelerate
#endif

/// Contiguous L2-normalized Float32 vector matrix for sub-millisecond cosine search.
/// Uses Apple Accelerate (`cblas_sgemv` / `vDSP_dotpr`) on iOS/macOS and SIMD4 on Linux.
public struct VectorIndex: Sendable {
    public let dimension: Int
    public let recipeIds: [String]
    /// Flat row-major buffer of length `recipeIds.count * dimension`.
    public let matrix: [Float]

    public var count: Int { recipeIds.count }

    public init(dimension: Int = EmbeddingModel.dimension, entries: [(recipeId: String, embedding: Data)]) {
        self.dimension = dimension
        let expectedBytes = dimension * MemoryLayout<UInt32>.size
        var ids: [String] = []
        var flat: [Float] = []
        ids.reserveCapacity(entries.count)
        flat.reserveCapacity(entries.count * dimension)

        for entry in entries {
            guard entry.embedding.count == expectedBytes else { continue }
            let vec = RecipeEmbeddingRecord.unpackFloat32(entry.embedding)
            guard vec.count == dimension else { continue }
            ids.append(entry.recipeId)
            flat.append(contentsOf: vec)
        }
        self.recipeIds = ids
        self.matrix = flat
    }

    public init(dimension: Int = EmbeddingModel.dimension, recipeIds: [String], vectors: [[Float]]) {
        self.dimension = dimension
        var ids: [String] = []
        var flat: [Float] = []
        ids.reserveCapacity(recipeIds.count)
        flat.reserveCapacity(recipeIds.count * dimension)
        for (id, v) in zip(recipeIds, vectors) where v.count == dimension {
            ids.append(id)
            flat.append(contentsOf: v)
        }
        self.recipeIds = ids
        self.matrix = flat
    }

    public struct ScoredId: Sendable, Hashable {
        public let recipeId: String
        public let score: Float

        public init(recipeId: String, score: Float) {
            self.recipeId = recipeId
            self.score = score
        }
    }

    /// Computes dot products (cosine similarity for L2-normalized vectors) across all rows
    /// and returns the top `limit` descending.
    public func topK(query: [Float], limit: Int) -> [ScoredId] {
        let n = recipeIds.count
        guard n > 0, limit > 0, query.count == dimension else { return [] }

        var scores = [Float](repeating: 0, count: n)

        #if canImport(Accelerate)
        // Single BLAS matrix-vector multiply: scores = matrix * query
        matrix.withUnsafeBufferPointer { mPtr in
            query.withUnsafeBufferPointer { qPtr in
                scores.withUnsafeMutableBufferPointer { sPtr in
                    cblas_sgemv(
                        CblasRowMajor,
                        CblasNoTrans,
                        Int32(n),
                        Int32(dimension),
                        1.0,
                        mPtr.baseAddress!,
                        Int32(dimension),
                        qPtr.baseAddress!,
                        1,
                        0.0,
                        sPtr.baseAddress!,
                        1
                    )
                }
            }
        }
        #else
        let dim = dimension
        let simdCount = dim / 4
        matrix.withUnsafeBufferPointer { mBuf in
            query.withUnsafeBufferPointer { qBuf in
                let mBase = mBuf.baseAddress!
                let qBase = qBuf.baseAddress!
                for row in 0..<n {
                    let rowBase = mBase.advanced(by: row * dim)
                    var acc = SIMD4<Float>.zero
                    var j = 0
                    for _ in 0..<simdCount {
                        let mv = SIMD4<Float>(rowBase[j], rowBase[j + 1], rowBase[j + 2], rowBase[j + 3])
                        let qv = SIMD4<Float>(qBase[j], qBase[j + 1], qBase[j + 2], qBase[j + 3])
                        acc.addProduct(mv, qv)
                        j += 4
                    }
                    var sum = acc[0] + acc[1] + acc[2] + acc[3]
                    while j < dim {
                        sum += rowBase[j] * qBase[j]
                        j += 1
                    }
                    scores[row] = sum
                }
            }
        }
        #endif

        let k = min(limit, n)
        var indices = Array(0..<n)
        indices.sort { scores[$0] > scores[$1] }
        return indices.prefix(k).map { ScoredId(recipeId: recipeIds[$0], score: scores[$0]) }
    }

    public static func l2Normalize(_ vector: [Float]) -> [Float] {
        var sumSq: Float = 0
        for x in vector { sumSq += x * x }
        let norm = sqrt(sumSq)
        guard norm > 0 else { return vector }
        let inv = 1.0 / norm
        return vector.map { $0 * inv }
    }
}
