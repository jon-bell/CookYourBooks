import Foundation
import GRDB

/// High-performance native SQLite store backed by GRDB.swift (`DatabasePool` in WAL mode).
///
/// Key performance improvements over the legacy cr-sqlite-wasm / IndexedDB layer:
/// - True concurrent multi-reader pool + serialized WAL writer (no global JS mutex).
/// - Real POSIX filesystem persistence (zero WKWebView IndexedDB transaction teardown/corruption).
/// - Drops cr-sqlite CRR overhead (clock tables, `crsql_commit_alter`, trigger suppression).
/// - Native SQLite FTS5 (`recipes_fts`) + covering partial indexes for sub-millisecond search.
/// - Per-account isolated database files for strict multi-account data isolation.
public final class CookYourBooksDatabase: Sendable {
    public let writer: any DatabaseWriter
    public let path: String?

    private init(writer: any DatabaseWriter, path: String?) {
        self.writer = writer
        self.path = path
    }

    /// Open a per-account WAL-mode `DatabasePool`. UUIDs and existing safe IDs
    /// retain their filenames. Other IDs are encoded without losing characters.
    public static func open(directory: URL, accountId: String) throws -> CookYourBooksDatabase {
        guard !accountId.isEmpty, accountId.utf8.count <= 100 else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        let filename: String
        if let uuid = UUID(uuidString: accountId) {
            filename = "cyb_\(uuid.uuidString.lowercased()).sqlite"
        } else if accountId.range(of: #"\A[a-z0-9_-]+\z"#, options: .regularExpression) != nil {
            filename = "cyb_\(accountId).sqlite"
        } else {
            let encoded = accountId.utf8.map { String(format: "%02x", Int($0)) }.joined()
            filename = "cyb~\(encoded).sqlite"
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let dbURL = directory.appendingPathComponent(filename)
        return try open(path: dbURL.path)
    }

    /// Open a WAL-mode `DatabasePool` at a specific file path.
    public static func open(path: String) throws -> CookYourBooksDatabase {
        var config = Configuration()
        config.maximumReaderCount = min(8, max(4, ProcessInfo.processInfo.activeProcessorCount))
        config.busyMode = .timeout(5.0)
        config.prepareDatabase { db in
            try db.execute(sql: "PRAGMA foreign_keys = OFF")
            try db.execute(sql: "PRAGMA synchronous = NORMAL")
            try db.execute(sql: "PRAGMA temp_store = MEMORY")
            try db.execute(sql: "PRAGMA cache_size = -32000")
            try db.execute(sql: "PRAGMA mmap_size = 268435456")
        }
        let pool = try DatabasePool(path: path, configuration: config)
        try migrator.migrate(pool)
        return CookYourBooksDatabase(writer: pool, path: path)
    }

    /// Open a fast in-memory database (ideal for unit tests and previews).
    public static func inMemory() throws -> CookYourBooksDatabase {
        var config = Configuration()
        config.prepareDatabase { db in
            try db.execute(sql: "PRAGMA foreign_keys = OFF")
            try db.execute(sql: "PRAGMA temp_store = MEMORY")
        }
        let queue = try DatabaseQueue(configuration: config)
        try migrator.migrate(queue)
        return CookYourBooksDatabase(writer: queue, path: nil)
    }

    /// Checkpoint the database and truncate the WAL during idle maintenance.
    public func checkpoint() throws {
        if let pool = writer as? DatabasePool {
            try pool.writeWithoutTransaction { db in
                _ = try db.checkpoint(.truncate)
            }
        }
    }

    public static var migrator: DatabaseMigrator {
        var m = DatabaseMigrator()

        m.registerMigration("v1_initial_schema") { db in
            // 1. recipe_collections
            try db.execute(sql: """
                CREATE TABLE recipe_collections (
                    id TEXT PRIMARY KEY NOT NULL,
                    owner_id TEXT NOT NULL DEFAULT '',
                    title TEXT NOT NULL DEFAULT '',
                    source_type TEXT NOT NULL DEFAULT 'PERSONAL',
                    author TEXT,
                    isbn TEXT,
                    publisher TEXT,
                    publication_year INTEGER,
                    description TEXT,
                    notes TEXT,
                    source_url TEXT,
                    date_accessed TEXT,
                    site_name TEXT,
                    is_public INTEGER NOT NULL DEFAULT 0,
                    forked_from TEXT,
                    cover_image_path TEXT,
                    moderation_state TEXT NOT NULL DEFAULT 'ACTIVE',
                    moderation_reason TEXT,
                    shared_with_household_id TEXT,
                    updated_at INTEGER NOT NULL DEFAULT 0,
                    deleted INTEGER NOT NULL DEFAULT 0
                );
                CREATE INDEX recipe_collections_owner_active_idx
                    ON recipe_collections(owner_id, title) WHERE deleted = 0;
                CREATE INDEX recipe_collections_household_idx
                    ON recipe_collections(shared_with_household_id)
                    WHERE shared_with_household_id IS NOT NULL AND deleted = 0;
                """)

            // 2. recipes (folded JSONB children: ingredients + instructions)
            try db.execute(sql: """
                CREATE TABLE recipes (
                    id TEXT PRIMARY KEY NOT NULL,
                    collection_id TEXT NOT NULL DEFAULT '',
                    title TEXT NOT NULL DEFAULT '',
                    servings_amount REAL,
                    servings_description TEXT,
                    servings_amount_max REAL,
                    sort_order INTEGER NOT NULL DEFAULT 0,
                    notes TEXT,
                    parent_recipe_id TEXT,
                    description TEXT,
                    time_estimate TEXT,
                    equipment TEXT,
                    book_title TEXT,
                    page_numbers TEXT,
                    source_image_text TEXT,
                    source_url TEXT,
                    starred INTEGER NOT NULL DEFAULT 0,
                    cover_image_path TEXT,
                    has_content INTEGER NOT NULL DEFAULT 0,
                    ingredients TEXT,
                    instructions TEXT,
                    ingredients_text TEXT NOT NULL DEFAULT '',
                    updated_at INTEGER NOT NULL DEFAULT 0,
                    deleted INTEGER NOT NULL DEFAULT 0
                );
                CREATE INDEX recipes_collection_active_sort_idx
                    ON recipes(collection_id, sort_order, title) WHERE deleted = 0;
                CREATE INDEX recipes_collection_summary_idx
                    ON recipes(collection_id, has_content, starred) WHERE deleted = 0;
                CREATE INDEX recipes_starred_idx
                    ON recipes(updated_at DESC) WHERE deleted = 0 AND starred = 1;
                CREATE INDEX recipes_parent_idx
                    ON recipes(parent_recipe_id) WHERE parent_recipe_id IS NOT NULL;
                CREATE INDEX recipes_updated_idx
                    ON recipes(updated_at DESC, id) WHERE deleted = 0;
                """)

            // 3. Native SQLite FTS5 full-text index synced via triggers
            try db.execute(sql: """
                CREATE VIRTUAL TABLE recipes_fts USING fts5(
                    title,
                    ingredients_text,
                    description,
                    notes,
                    book_title,
                    content='recipes',
                    content_rowid='rowid',
                    tokenize='unicode61 remove_diacritics 2'
                );

                CREATE TRIGGER recipes_fts_ai AFTER INSERT ON recipes WHEN NEW.deleted = 0 BEGIN
                    INSERT INTO recipes_fts(rowid, title, ingredients_text, description, notes, book_title)
                    VALUES (NEW.rowid, NEW.title, NEW.ingredients_text, COALESCE(NEW.description, ''), COALESCE(NEW.notes, ''), COALESCE(NEW.book_title, ''));
                END;

                CREATE TRIGGER recipes_fts_ad AFTER DELETE ON recipes WHEN OLD.deleted = 0 BEGIN
                    INSERT INTO recipes_fts(recipes_fts, rowid, title, ingredients_text, description, notes, book_title)
                    VALUES ('delete', OLD.rowid, OLD.title, OLD.ingredients_text, COALESCE(OLD.description, ''), COALESCE(OLD.notes, ''), COALESCE(OLD.book_title, ''));
                END;

                CREATE TRIGGER recipes_fts_au AFTER UPDATE ON recipes BEGIN
                    INSERT INTO recipes_fts(recipes_fts, rowid, title, ingredients_text, description, notes, book_title)
                    SELECT 'delete', OLD.rowid, OLD.title, OLD.ingredients_text, COALESCE(OLD.description, ''), COALESCE(OLD.notes, ''), COALESCE(OLD.book_title, '')
                    WHERE OLD.deleted = 0;
                    INSERT INTO recipes_fts(rowid, title, ingredients_text, description, notes, book_title)
                    SELECT NEW.rowid, NEW.title, NEW.ingredients_text, COALESCE(NEW.description, ''), COALESCE(NEW.notes, ''), COALESCE(NEW.book_title, '')
                    WHERE NEW.deleted = 0;
                END;
                """)

            // 4. cooking_events
            try db.execute(sql: """
                CREATE TABLE cooking_events (
                    id TEXT PRIMARY KEY NOT NULL,
                    owner_id TEXT NOT NULL DEFAULT '',
                    recipe_id TEXT,
                    status TEXT NOT NULL DEFAULT 'PLANNED',
                    event_date TEXT NOT NULL DEFAULT '',
                    occasion_category TEXT,
                    meal_slot TEXT,
                    occasion_note TEXT,
                    notes TEXT,
                    adjustments TEXT NOT NULL DEFAULT '[]',
                    recipe_snapshot TEXT,
                    photo_paths TEXT NOT NULL DEFAULT '[]',
                    shared_with_household_id TEXT,
                    updated_at INTEGER NOT NULL DEFAULT 0,
                    deleted INTEGER NOT NULL DEFAULT 0
                );
                CREATE INDEX cooking_events_owner_date_idx ON cooking_events(owner_id, event_date DESC) WHERE deleted = 0;
                CREATE INDEX cooking_events_recipe_idx ON cooking_events(recipe_id) WHERE deleted = 0;
                CREATE INDEX cooking_events_household_idx ON cooking_events(shared_with_household_id) WHERE shared_with_household_id IS NOT NULL;
                """)

            // 5. recipe_tags
            try db.execute(sql: """
                CREATE TABLE recipe_tags (
                    id TEXT PRIMARY KEY NOT NULL,
                    owner_id TEXT NOT NULL DEFAULT '',
                    recipe_id TEXT NOT NULL DEFAULT '',
                    label TEXT NOT NULL DEFAULT '',
                    shared_with_household_id TEXT,
                    updated_at INTEGER NOT NULL DEFAULT 0,
                    deleted INTEGER NOT NULL DEFAULT 0
                );
                CREATE INDEX recipe_tags_recipe_idx ON recipe_tags(recipe_id) WHERE deleted = 0;
                CREATE INDEX recipe_tags_owner_label_idx ON recipe_tags(owner_id, label) WHERE deleted = 0;
                """)

            // 6. collection_notes
            try db.execute(sql: """
                CREATE TABLE collection_notes (
                    id TEXT PRIMARY KEY NOT NULL,
                    collection_id TEXT,
                    owner_id TEXT NOT NULL DEFAULT '',
                    import_item_id TEXT,
                    title TEXT NOT NULL DEFAULT '',
                    body TEXT NOT NULL DEFAULT '',
                    source_image_text TEXT,
                    page_numbers TEXT NOT NULL DEFAULT '[]',
                    sort_order INTEGER NOT NULL DEFAULT 0,
                    shared_with_household_id TEXT,
                    updated_at INTEGER NOT NULL DEFAULT 0,
                    deleted INTEGER NOT NULL DEFAULT 0
                );
                CREATE INDEX collection_notes_collection_idx ON collection_notes(collection_id, sort_order) WHERE deleted = 0;
                """)

            // 7. conversion_rules
            try db.execute(sql: """
                CREATE TABLE conversion_rules (
                    id TEXT PRIMARY KEY NOT NULL,
                    owner_id TEXT NOT NULL DEFAULT '',
                    recipe_id TEXT,
                    from_unit TEXT NOT NULL DEFAULT '',
                    to_unit TEXT NOT NULL DEFAULT '',
                    factor REAL NOT NULL DEFAULT 1,
                    ingredient_name TEXT,
                    notes TEXT,
                    priority TEXT NOT NULL DEFAULT 'HOUSE',
                    updated_at INTEGER NOT NULL DEFAULT 0,
                    deleted INTEGER NOT NULL DEFAULT 0
                );
                CREATE INDEX conversion_rules_owner_idx ON conversion_rules(owner_id) WHERE deleted = 0;
                """)

            // 8. Bulk OCR import tables
            try db.execute(sql: """
                CREATE TABLE import_batches (
                    id TEXT PRIMARY KEY NOT NULL,
                    owner_id TEXT NOT NULL DEFAULT '',
                    name TEXT NOT NULL DEFAULT '',
                    source_kind TEXT NOT NULL DEFAULT 'IMAGES',
                    target_collection_id TEXT,
                    default_model TEXT NOT NULL DEFAULT '',
                    default_provider TEXT NOT NULL DEFAULT 'gemini',
                    fallback_model TEXT,
                    fallback_provider TEXT,
                    recitation_policy TEXT NOT NULL DEFAULT 'ASK',
                    status TEXT NOT NULL DEFAULT 'OPEN',
                    total_items INTEGER NOT NULL DEFAULT 0,
                    batch_kind TEXT NOT NULL DEFAULT 'STANDARD',
                    is_planner INTEGER NOT NULL DEFAULT 0,
                    default_prompt TEXT,
                    key_owner_id TEXT,
                    default_endpoint TEXT,
                    fallback_endpoint TEXT,
                    updated_at INTEGER NOT NULL DEFAULT 0,
                    deleted INTEGER NOT NULL DEFAULT 0
                );
                CREATE INDEX import_batches_owner_idx ON import_batches(owner_id, updated_at DESC) WHERE deleted = 0;

                CREATE TABLE import_items (
                    id TEXT PRIMARY KEY NOT NULL,
                    batch_id TEXT NOT NULL DEFAULT '',
                    owner_id TEXT NOT NULL DEFAULT '',
                    page_index INTEGER NOT NULL DEFAULT 0,
                    storage_path TEXT NOT NULL DEFAULT '',
                    thumb_path TEXT,
                    source_pdf_path TEXT,
                    source_pdf_page INTEGER,
                    assigned_collection_id TEXT,
                    assigned_page_number INTEGER,
                    assigned_recipe_id TEXT,
                    is_toc INTEGER NOT NULL DEFAULT 0,
                    kind TEXT NOT NULL DEFAULT 'RECIPE',
                    status TEXT NOT NULL DEFAULT 'PENDING',
                    claim_expires_at INTEGER NOT NULL DEFAULT 0,
                    attempts INTEGER NOT NULL DEFAULT 0,
                    last_error TEXT,
                    parsed_drafts_json TEXT,
                    model_used TEXT,
                    prompt_tokens INTEGER NOT NULL DEFAULT 0,
                    completion_tokens INTEGER NOT NULL DEFAULT 0,
                    cost_usd_micros INTEGER NOT NULL DEFAULT 0,
                    created_recipe_ids TEXT NOT NULL DEFAULT '[]',
                    selected_variant_id TEXT,
                    needs_fallback INTEGER NOT NULL DEFAULT 0,
                    extra_storage_paths TEXT NOT NULL DEFAULT '[]',
                    updated_at INTEGER NOT NULL DEFAULT 0,
                    deleted INTEGER NOT NULL DEFAULT 0
                );
                CREATE INDEX import_items_batch_idx ON import_items(batch_id, page_index) WHERE deleted = 0;
                CREATE INDEX import_items_status_idx ON import_items(owner_id, status) WHERE deleted = 0;
                """)

            // 9. Recipe embeddings (packed little-endian Float32 BLOB: 384 * 4 = 1536 bytes)
            try db.execute(sql: """
                CREATE TABLE recipe_embeddings (
                    recipe_id TEXT PRIMARY KEY NOT NULL,
                    embedding BLOB NOT NULL,
                    text_hash TEXT NOT NULL DEFAULT '',
                    model TEXT NOT NULL DEFAULT 'gte-small',
                    updated_at INTEGER NOT NULL DEFAULT 0
                );
                CREATE INDEX recipe_embeddings_updated_idx ON recipe_embeddings(updated_at);
                """)

            // 10. Nutrition caches
            try db.execute(sql: """
                CREATE TABLE nutrition_facts (
                    source TEXT NOT NULL,
                    source_id TEXT NOT NULL,
                    description TEXT NOT NULL DEFAULT '',
                    brand TEXT,
                    calories_kcal REAL,
                    protein_g REAL,
                    fat_g REAL,
                    saturated_fat_g REAL,
                    carbs_g REAL,
                    sugar_g REAL,
                    fiber_g REAL,
                    sodium_mg REAL,
                    portions TEXT NOT NULL DEFAULT '[]',
                    fetched_at INTEGER NOT NULL DEFAULT 0,
                    PRIMARY KEY (source, source_id)
                );

                CREATE TABLE nutrition_mappings (
                    owner_id TEXT NOT NULL DEFAULT '',
                    ingredient_key TEXT NOT NULL,
                    source TEXT NOT NULL,
                    source_id TEXT NOT NULL,
                    custom_grams_per_unit TEXT NOT NULL DEFAULT '{}',
                    updated_at INTEGER NOT NULL DEFAULT 0,
                    PRIMARY KEY (owner_id, ingredient_key)
                );
                CREATE INDEX nutrition_mappings_key_idx ON nutrition_mappings(ingredient_key);

                CREATE TABLE nutrition_foods_essentials (
                    source TEXT NOT NULL,
                    source_id TEXT NOT NULL,
                    data_type TEXT NOT NULL DEFAULT '',
                    description TEXT NOT NULL DEFAULT '',
                    brand TEXT,
                    brand_owner TEXT,
                    calories_kcal REAL,
                    protein_g REAL,
                    fat_g REAL,
                    saturated_fat_g REAL,
                    carbs_g REAL,
                    sugar_g REAL,
                    fiber_g REAL,
                    sodium_mg REAL,
                    portions TEXT NOT NULL DEFAULT '[]',
                    search_blob TEXT NOT NULL DEFAULT '',
                    PRIMARY KEY (source, source_id)
                );
                CREATE INDEX nutrition_foods_essentials_type_idx ON nutrition_foods_essentials(data_type);
                """)

            // 11. Local-only tables: recipe_views, sync_state, outbox, local_delete_tombstones
            try db.execute(sql: """
                CREATE TABLE recipe_views (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    recipe_id TEXT NOT NULL,
                    viewed_at INTEGER NOT NULL,
                    source TEXT
                );
                CREATE INDEX recipe_views_recent_idx ON recipe_views(viewed_at DESC);
                CREATE INDEX recipe_views_recipe_idx ON recipe_views(recipe_id, viewed_at DESC);

                CREATE TABLE sync_state (
                    topic TEXT PRIMARY KEY NOT NULL,
                    high_water_mark INTEGER NOT NULL DEFAULT 0,
                    high_water_ts TEXT NOT NULL DEFAULT '',
                    high_water_id TEXT NOT NULL DEFAULT '',
                    last_error TEXT
                );

                CREATE TABLE outbox (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    kind TEXT NOT NULL,
                    entity_id TEXT NOT NULL,
                    collection_id TEXT,
                    enqueued_at INTEGER NOT NULL,
                    attempts INTEGER NOT NULL DEFAULT 0,
                    last_error TEXT
                );
                CREATE INDEX outbox_kind_entity_idx ON outbox(kind, entity_id);

                CREATE TABLE local_delete_tombstones (
                    entity_id TEXT PRIMARY KEY NOT NULL,
                    kind TEXT NOT NULL,
                    deleted_at INTEGER NOT NULL
                );
                CREATE INDEX tombstones_deleted_at_idx ON local_delete_tombstones(deleted_at);
                """)
        }

        m.registerMigration("v2_outbox_metadata_and_tombstone_keys") { db in
            try db.execute(sql: """
                ALTER TABLE outbox ADD COLUMN recipe_starred INTEGER;
                ALTER TABLE local_delete_tombstones RENAME TO local_delete_tombstones_v1;
                DROP INDEX tombstones_deleted_at_idx;
                CREATE TABLE local_delete_tombstones (
                    entity_id TEXT NOT NULL,
                    kind TEXT NOT NULL,
                    deleted_at INTEGER NOT NULL,
                    PRIMARY KEY (entity_id, kind)
                );
                INSERT INTO local_delete_tombstones SELECT * FROM local_delete_tombstones_v1;
                DROP TABLE local_delete_tombstones_v1;
                CREATE INDEX tombstones_deleted_at_idx ON local_delete_tombstones(deleted_at);
                """)
        }

        m.registerMigration("v3_multicook_sessions") { db in
            try db.execute(sql: """
                CREATE TABLE multicook_sessions (
                    id TEXT PRIMARY KEY NOT NULL,
                    owner_id TEXT NOT NULL DEFAULT '',
                    title TEXT NOT NULL DEFAULT '',
                    status TEXT NOT NULL DEFAULT 'ACTIVE',
                    planned_date TEXT,
                    meal_slot TEXT,
                    target_serve_time TEXT,
                    notes TEXT,
                    recipes TEXT NOT NULL DEFAULT '[]',
                    progress_state TEXT NOT NULL DEFAULT '{}',
                    ai_plan TEXT,
                    ai_plan_fingerprint TEXT,
                    shared_with_household_id TEXT,
                    updated_at INTEGER NOT NULL DEFAULT 0,
                    deleted INTEGER NOT NULL DEFAULT 0
                );
                CREATE INDEX multicook_sessions_owner_idx
                    ON multicook_sessions(owner_id, updated_at DESC) WHERE deleted = 0;
                CREATE INDEX multicook_sessions_planned_idx
                    ON multicook_sessions(owner_id, planned_date)
                    WHERE planned_date IS NOT NULL AND deleted = 0;
                CREATE INDEX multicook_sessions_household_idx
                    ON multicook_sessions(shared_with_household_id)
                    WHERE shared_with_household_id IS NOT NULL;
                """)
        }

        return m
    }
}
