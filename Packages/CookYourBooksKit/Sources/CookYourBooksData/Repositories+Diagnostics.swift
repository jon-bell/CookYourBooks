import Foundation
import GRDB

/// Read-only inspection helpers for the Sync Debug surface and the realtime path.
public extension LibraryRepository {
    /// Pending outbox entries in FIFO (push) order.
    func listOutboxEntries(limit: Int = 500) throws -> [OutboxRecord] {
        try writer.read { db in
            try OutboxRecord.fetchAll(
                db,
                sql: "SELECT * FROM outbox ORDER BY id ASC LIMIT ?",
                arguments: [max(0, limit)]
            )
        }
    }

    /// Every sync watermark (keyset cursors, reconcile timestamps), sorted by topic.
    func listSyncState() throws -> [SyncStateRecord] {
        try writer.read { db in
            try SyncStateRecord.fetchAll(db, sql: "SELECT * FROM sync_state ORDER BY topic ASC")
        }
    }

    /// Number of locally-mirrored recipe vectors (own + household).
    func countEmbeddingVectors() throws -> Int {
        try writer.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM recipe_embeddings") ?? 0
        }
    }

    /// Whether a recipe row with this id is in the local mirror (deleted or not).
    func containsRecipe(id: String) throws -> Bool {
        try writer.read { db in
            try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM recipes WHERE id = ?)", arguments: [id]) ?? false
        }
    }
}
