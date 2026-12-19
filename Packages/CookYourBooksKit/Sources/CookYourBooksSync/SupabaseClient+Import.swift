import CookYourBooksDomain
import Foundation
import CoreFoundation

// Import & scanning API surface for the native apps — the Swift twin of
// `apps/web/src/import/{api,uploadBatch,videoImport,pdfImport}.ts` and
// `apps/web/src/books/{scanIsbn,openLibrary}.ts`.
//
// Every table / RPC / bucket / column name here matches the Supabase backend
// exactly (see `supabase/migrations/20260522000000_imports.sql` and later):
//   - Storage bucket `imports`, paths `<owner>/<batch>/{pages,thumbs}/<item>.jpg`
//   - Tables `import_batches`, `import_items`, `import_item_attempts`, `user_ocr_models`,
//     `user_ocr_prefs`, `user_ocr_keys`, `household_ocr_config`
//   - RPCs `ocr_kick`, `import_reset_item`, `import_set_batch_fallback`,
//     `import_retry_recitation_failures`, `import_retry_failures`, `clear_my_import_storage`
//   - Edge Functions `video-import`, `pdf-import`, `isbn-scan`
//
// Image decoding / resizing is deliberately NOT done here (the package must
// build on Linux without UIKit/AppKit): callers hand in ready-made JPEG bytes.

// MARK: - Enums
// (`OcrProvider` and `SavedOcrModel` live in `SupabaseClient+HouseholdAndSettings.swift`.)

public enum ImportItemStatus: String, Sendable, Codable, Hashable, CaseIterable {
    case awaitingGrouping = "AWAITING_GROUPING"
    case bakeoffPending = "BAKEOFF_PENDING"
    case bakeoffReady = "BAKEOFF_READY"
    case pending = "PENDING"
    case claimed = "CLAIMED"
    case ocrDone = "OCR_DONE"
    case needsFallback = "NEEDS_FALLBACK"
    case ocrFailed = "OCR_FAILED"
    case reviewed = "REVIEWED"
    case discarded = "DISCARDED"

    /// Tolerant parse: an unknown future status degrades to `.pending` (still "in flight").
    public init(wire: String?) {
        self = wire.flatMap { ImportItemStatus(rawValue: $0.uppercased()) } ?? .pending
    }

    /// The worker still owns this item (queued or processing).
    public var isInFlight: Bool {
        switch self {
        case .pending, .claimed, .bakeoffPending: true
        default: false
        }
    }

    public var isTerminal: Bool { self == .reviewed || self == .discarded }

    public var label: String {
        switch self {
        case .awaitingGrouping: "Awaiting grouping"
        case .bakeoffPending: "Bake-off running"
        case .bakeoffReady: "Pick a winner"
        case .pending: "Queued"
        case .claimed: "Processing"
        case .ocrDone: "Ready to review"
        case .needsFallback: "Needs another model"
        case .ocrFailed: "Failed"
        case .reviewed: "Accepted"
        case .discarded: "Discarded"
        }
    }
}

public enum ImportPageKind: String, Sendable, Codable, Hashable, CaseIterable {
    case recipe = "RECIPE"
    case toc = "TOC"
    case notes = "NOTES"

    public var label: String {
        switch self {
        case .recipe: "Recipe"
        case .toc: "Contents"
        case .notes: "Notes"
        }
    }

    public init(wire: String?) {
        self = wire.flatMap { ImportPageKind(rawValue: $0.uppercased()) } ?? .recipe
    }
}

public enum ImportSourceKind: String, Sendable, Codable, Hashable {
    case images = "IMAGES"
    case pdf = "PDF"
}

// MARK: - Row models

public struct ImportBatch: Sendable, Codable, Hashable, Identifiable {
    public let id: String
    public let ownerId: String
    public let name: String
    public let batchKind: String
    public let sourceKind: String
    public let targetCollectionId: String?
    public let defaultModel: String
    public let defaultProvider: String
    public let defaultEndpoint: String?
    public let fallbackModel: String?
    public let fallbackProvider: String?
    public let fallbackEndpoint: String?
    public let recitationPolicy: String
    public let status: String
    public let totalItems: Int
    public let createdAt: String?
    public let updatedAt: String?

    public var isArchived: Bool { status == "ARCHIVED" }
    public var hasFallback: Bool { !(fallbackModel ?? "").isEmpty && fallbackProvider != nil }

    public init(
        id: String, ownerId: String, name: String, batchKind: String = "STANDARD", sourceKind: String = "IMAGES",
        targetCollectionId: String? = nil, defaultModel: String = "", defaultProvider: String = "gemini",
        defaultEndpoint: String? = nil, fallbackModel: String? = nil, fallbackProvider: String? = nil,
        fallbackEndpoint: String? = nil, recitationPolicy: String = "ASK", status: String = "OPEN",
        totalItems: Int = 0, createdAt: String? = nil, updatedAt: String? = nil
    ) {
        self.id = id
        self.ownerId = ownerId
        self.name = name
        self.batchKind = batchKind
        self.sourceKind = sourceKind
        self.targetCollectionId = targetCollectionId
        self.defaultModel = defaultModel
        self.defaultProvider = defaultProvider
        self.defaultEndpoint = defaultEndpoint
        self.fallbackModel = fallbackModel
        self.fallbackProvider = fallbackProvider
        self.fallbackEndpoint = fallbackEndpoint
        self.recitationPolicy = recitationPolicy
        self.status = status
        self.totalItems = totalItems
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    enum CodingKeys: String, CodingKey {
        case id, name, status
        case ownerId = "owner_id"
        case batchKind = "batch_kind"
        case sourceKind = "source_kind"
        case targetCollectionId = "target_collection_id"
        case defaultModel = "default_model"
        case defaultProvider = "default_provider"
        case defaultEndpoint = "default_endpoint"
        case fallbackModel = "fallback_model"
        case fallbackProvider = "fallback_provider"
        case fallbackEndpoint = "fallback_endpoint"
        case recitationPolicy = "recitation_policy"
        case totalItems = "total_items"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        ownerId = (try? c.decode(String.self, forKey: .ownerId)) ?? ""
        name = (try? c.decode(String.self, forKey: .name)) ?? ""
        batchKind = (try? c.decode(String.self, forKey: .batchKind)) ?? "STANDARD"
        sourceKind = (try? c.decode(String.self, forKey: .sourceKind)) ?? "IMAGES"
        targetCollectionId = try? c.decodeIfPresent(String.self, forKey: .targetCollectionId)
        defaultModel = (try? c.decode(String.self, forKey: .defaultModel)) ?? ""
        defaultProvider = (try? c.decode(String.self, forKey: .defaultProvider)) ?? "gemini"
        defaultEndpoint = try? c.decodeIfPresent(String.self, forKey: .defaultEndpoint)
        fallbackModel = try? c.decodeIfPresent(String.self, forKey: .fallbackModel)
        fallbackProvider = try? c.decodeIfPresent(String.self, forKey: .fallbackProvider)
        fallbackEndpoint = try? c.decodeIfPresent(String.self, forKey: .fallbackEndpoint)
        recitationPolicy = (try? c.decode(String.self, forKey: .recitationPolicy)) ?? "ASK"
        status = (try? c.decode(String.self, forKey: .status)) ?? "OPEN"
        totalItems = (try? c.decode(Int.self, forKey: .totalItems)) ?? 0
        createdAt = try? c.decodeIfPresent(String.self, forKey: .createdAt)
        updatedAt = try? c.decodeIfPresent(String.self, forKey: .updatedAt)
    }
}

public struct ImportItem: Sendable, Codable, Hashable, Identifiable {
    public let id: String
    public let batchId: String
    public let ownerId: String
    public let pageIndex: Int
    public let storagePath: String
    public let thumbPath: String?
    public let sourcePdfPage: Int?
    public let assignedCollectionId: String?
    public let isToc: Bool
    public let kind: String
    public let status: ImportItemStatus
    public let attempts: Int
    public let lastError: String?
    public var parsedDrafts: [ParsedRecipeDraft] { recipeDrafts.map(\.draft) }
    public let recipeDrafts: [ImportRecipeDraft]
    public let assignedPageNumber: Int?
    public let assignedRecipeId: String?
    public let modelUsed: String?
    public let promptTokens: Int
    public let completionTokens: Int
    public let costUsdMicros: Int64
    public let createdRecipeIds: [String]
    public let needsFallback: Bool
    public let extraStoragePaths: [String]
    public let updatedAt: String?

    public init(
        id: String, batchId: String, ownerId: String = "", pageIndex: Int = 0, storagePath: String = "",
        thumbPath: String? = nil, sourcePdfPage: Int? = nil, assignedCollectionId: String? = nil,
        isToc: Bool = false, kind: String = "RECIPE", status: ImportItemStatus = .pending, attempts: Int = 0,
        lastError: String? = nil, parsedDrafts: [ParsedRecipeDraft] = [], modelUsed: String? = nil,
        promptTokens: Int = 0, completionTokens: Int = 0, costUsdMicros: Int64 = 0,
        createdRecipeIds: [String] = [], needsFallback: Bool = false, extraStoragePaths: [String] = [],
        updatedAt: String? = nil, assignedPageNumber: Int? = nil, assignedRecipeId: String? = nil
    ) {
        self.id = id
        self.batchId = batchId
        self.ownerId = ownerId
        self.pageIndex = pageIndex
        self.storagePath = storagePath
        self.thumbPath = thumbPath
        self.sourcePdfPage = sourcePdfPage
        self.assignedCollectionId = assignedCollectionId
        self.isToc = isToc
        self.kind = kind
        self.status = status
        self.attempts = attempts
        self.lastError = lastError
        self.recipeDrafts = parsedDrafts.map { ImportRecipeDraft(draft: $0) }
        self.assignedPageNumber = assignedPageNumber
        self.assignedRecipeId = assignedRecipeId
        self.modelUsed = modelUsed
        self.promptTokens = promptTokens
        self.completionTokens = completionTokens
        self.costUsdMicros = costUsdMicros
        self.createdRecipeIds = createdRecipeIds
        self.needsFallback = needsFallback
        self.extraStoragePaths = extraStoragePaths
        self.updatedAt = updatedAt
    }

    /// A recitation / content-filter refusal (Gemini `RECITATION`, OpenAI-compat
    /// `finish_reason=content_filter` — both classified as errorKind `RECITATION`).
    public var isRecitationRefusal: Bool {
        if status == .needsFallback { return true }
        guard status == .ocrFailed, let lastError else { return false }
        let upper = lastError.uppercased()
        return upper.contains("RECITATION") || upper.contains("CONTENT_FILTER") || upper.contains("CONTENT FILTER") || upper.contains("CONTENT-FILTER")
    }

    public var isReadyForReview: Bool { status == .ocrDone && !parsedDrafts.isEmpty }
    public var canRetry: Bool { status == .ocrFailed || status == .needsFallback || status == .ocrDone }
    public var pageCount: Int { 1 + extraStoragePaths.count }

    enum CodingKeys: String, CodingKey {
        case id, kind, status, attempts
        case batchId = "batch_id"
        case ownerId = "owner_id"
        case pageIndex = "page_index"
        case storagePath = "storage_path"
        case thumbPath = "thumb_path"
        case sourcePdfPage = "source_pdf_page"
        case assignedCollectionId = "assigned_collection_id"
        case assignedPageNumber = "assigned_page_number"
        case assignedRecipeId = "assigned_recipe_id"
        case isToc = "is_toc"
        case lastError = "last_error"
        case parsedDrafts = "parsed_drafts_json"
        case modelUsed = "model_used"
        case promptTokens = "prompt_tokens"
        case completionTokens = "completion_tokens"
        case costUsdMicros = "cost_usd_micros"
        case createdRecipeIds = "created_recipe_ids"
        case needsFallback = "needs_fallback"
        case extraStoragePaths = "extra_storage_paths"
        case updatedAt = "updated_at"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        batchId = (try? c.decode(String.self, forKey: .batchId)) ?? ""
        ownerId = (try? c.decode(String.self, forKey: .ownerId)) ?? ""
        pageIndex = (try? c.decode(Int.self, forKey: .pageIndex)) ?? 0
        storagePath = (try? c.decode(String.self, forKey: .storagePath)) ?? ""
        thumbPath = try? c.decodeIfPresent(String.self, forKey: .thumbPath)
        sourcePdfPage = try? c.decodeIfPresent(Int.self, forKey: .sourcePdfPage)
        assignedCollectionId = try? c.decodeIfPresent(String.self, forKey: .assignedCollectionId)
        assignedPageNumber = try c.decodeIfPresent(Int.self, forKey: .assignedPageNumber)
        assignedRecipeId = try c.decodeIfPresent(String.self, forKey: .assignedRecipeId)
        isToc = (try? c.decode(Bool.self, forKey: .isToc)) ?? false
        kind = (try? c.decode(String.self, forKey: .kind)) ?? (isToc ? "TOC" : "RECIPE")
        status = ImportItemStatus(wire: try? c.decode(String.self, forKey: .status))
        attempts = (try? c.decode(Int.self, forKey: .attempts)) ?? 0
        lastError = try? c.decodeIfPresent(String.self, forKey: .lastError)
        recipeDrafts = try c.decodeIfPresent(ImportJSONValue.self, forKey: .parsedDrafts)
            .map(ImportRecipeDraft.decodeList) ?? []
        modelUsed = try? c.decodeIfPresent(String.self, forKey: .modelUsed)
        promptTokens = (try? c.decode(Int.self, forKey: .promptTokens)) ?? 0
        completionTokens = (try? c.decode(Int.self, forKey: .completionTokens)) ?? 0
        costUsdMicros = (try? c.decode(Int64.self, forKey: .costUsdMicros)) ?? 0
        createdRecipeIds = (try? c.decode([String].self, forKey: .createdRecipeIds)) ?? []
        needsFallback = (try? c.decode(Bool.self, forKey: .needsFallback)) ?? false
        extraStoragePaths = (try? c.decode([String].self, forKey: .extraStoragePaths)) ?? []
        updatedAt = try? c.decodeIfPresent(String.self, forKey: .updatedAt)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(batchId, forKey: .batchId)
        try c.encode(ownerId, forKey: .ownerId)
        try c.encode(pageIndex, forKey: .pageIndex)
        try c.encode(storagePath, forKey: .storagePath)
        try c.encodeIfPresent(thumbPath, forKey: .thumbPath)
        try c.encodeIfPresent(sourcePdfPage, forKey: .sourcePdfPage)
        try c.encodeIfPresent(assignedCollectionId, forKey: .assignedCollectionId)
        try c.encode(isToc, forKey: .isToc)
        try c.encode(kind, forKey: .kind)
        try c.encode(status.rawValue, forKey: .status)
        try c.encode(attempts, forKey: .attempts)
        try c.encodeIfPresent(lastError, forKey: .lastError)
        try c.encode(recipeDrafts, forKey: .parsedDrafts)
        try c.encodeIfPresent(assignedPageNumber, forKey: .assignedPageNumber)
        try c.encodeIfPresent(assignedRecipeId, forKey: .assignedRecipeId)
        try c.encodeIfPresent(modelUsed, forKey: .modelUsed)
        try c.encode(promptTokens, forKey: .promptTokens)
        try c.encode(completionTokens, forKey: .completionTokens)
        try c.encode(costUsdMicros, forKey: .costUsdMicros)
        try c.encode(createdRecipeIds, forKey: .createdRecipeIds)
        try c.encode(needsFallback, forKey: .needsFallback)
        try c.encode(extraStoragePaths, forKey: .extraStoragePaths)
        try c.encodeIfPresent(updatedAt, forKey: .updatedAt)
    }
}

public struct ImportItemAttempt: Sendable, Codable, Hashable, Identifiable {
    public let id: String
    public let itemId: String
    public let attemptNo: Int
    public let provider: String
    public let model: String
    public let errorKind: String?
    public let errorMessage: String?
    public let promptTokens: Int
    public let completionTokens: Int
    public let costUsdMicros: Int64
    public let latencyMs: Int
    public let startedAt: String?
    public let finishedAt: String?

    public var isRecitation: Bool { errorKind == "RECITATION" }
    public var succeeded: Bool { errorKind == nil || errorKind == "OK" }

    enum CodingKeys: String, CodingKey {
        case id, provider, model
        case itemId = "item_id"
        case attemptNo = "attempt_no"
        case errorKind = "error_kind"
        case errorMessage = "error_message"
        case promptTokens = "prompt_tokens"
        case completionTokens = "completion_tokens"
        case costUsdMicros = "cost_usd_micros"
        case latencyMs = "latency_ms"
        case startedAt = "started_at"
        case finishedAt = "finished_at"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        itemId = (try? c.decode(String.self, forKey: .itemId)) ?? ""
        attemptNo = (try? c.decode(Int.self, forKey: .attemptNo)) ?? 1
        provider = (try? c.decode(String.self, forKey: .provider)) ?? ""
        model = (try? c.decode(String.self, forKey: .model)) ?? ""
        errorKind = try? c.decodeIfPresent(String.self, forKey: .errorKind)
        errorMessage = try? c.decodeIfPresent(String.self, forKey: .errorMessage)
        promptTokens = (try? c.decode(Int.self, forKey: .promptTokens)) ?? 0
        completionTokens = (try? c.decode(Int.self, forKey: .completionTokens)) ?? 0
        costUsdMicros = (try? c.decode(Int64.self, forKey: .costUsdMicros)) ?? 0
        latencyMs = (try? c.decode(Int.self, forKey: .latencyMs)) ?? 0
        startedAt = try? c.decodeIfPresent(String.self, forKey: .startedAt)
        finishedAt = try? c.decodeIfPresent(String.self, forKey: .finishedAt)
    }
}

/// The OCR config snapshotted onto a batch (mirrors web `EffectiveOcrConfig`).
public struct OcrBatchConfig: Sendable, Hashable {
    public enum Source: String, Sendable, Hashable { case own, household }

    public var provider: String
    public var model: String
    public var endpoint: String?
    public var prompt: String?
    public var fallbackProvider: String?
    public var fallbackModel: String?
    public var fallbackEndpoint: String?
    public var keyOwnerId: String?
    public var source: Source
    public var isConfigured: Bool

    public init(
        provider: String = OcrProvider.gemini.rawValue, model: String = "", endpoint: String? = nil,
        prompt: String? = nil, fallbackProvider: String? = nil, fallbackModel: String? = nil,
        fallbackEndpoint: String? = nil, keyOwnerId: String? = nil, source: Source = .own, isConfigured: Bool = true
    ) {
        self.provider = provider
        self.model = model
        self.endpoint = endpoint
        self.prompt = prompt
        self.fallbackProvider = fallbackProvider
        self.fallbackModel = fallbackModel
        self.fallbackEndpoint = fallbackEndpoint
        self.keyOwnerId = keyOwnerId
        self.source = source
        self.isConfigured = isConfigured
    }

    var resolvedModel: String {
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        return (OcrProvider(rawValue: provider) ?? .gemini).defaultModel
    }

    /// The `p_*` override params shared by `import_reset_item` / `import_retry_failures`.
    func resetParams() -> [String: Any] {
        var p: [String: Any] = ["p_provider": provider, "p_model": resolvedModel]
        if let endpoint { p["p_endpoint"] = endpoint }
        if let prompt { p["p_prompt"] = prompt }
        if let fallbackProvider { p["p_fallback_provider"] = fallbackProvider }
        if let fallbackModel { p["p_fallback_model"] = fallbackModel }
        if let fallbackEndpoint { p["p_fallback_endpoint"] = fallbackEndpoint }
        if let keyOwnerId { p["p_key_owner_id"] = keyOwnerId }
        return p
    }
}

// MARK: - Upload input / output

/// One prepared page: full-size + thumbnail JPEG bytes (the app does the resizing).
public struct ImportPageUpload: Sendable, Hashable {
    public let fullJpeg: Data
    public let thumbJpeg: Data
    public let kind: ImportPageKind
    /// Fold this page into the previous leader's `extra_storage_paths` so a
    /// multi-page recipe OCRs in one call (web `PageMarker.joinsPrevious`).
    public let joinsPrevious: Bool
    public let sourcePdfPage: Int?

    public init(fullJpeg: Data, thumbJpeg: Data, kind: ImportPageKind = .recipe, joinsPrevious: Bool = false, sourcePdfPage: Int? = nil) {
        self.fullJpeg = fullJpeg
        self.thumbJpeg = thumbJpeg
        self.kind = kind
        self.joinsPrevious = joinsPrevious
        self.sourcePdfPage = sourcePdfPage
    }
}

public struct ImportBatchUploadInput: Sendable {
    public var ownerId: String
    public var name: String
    public var targetCollectionId: String?
    public var config: OcrBatchConfig
    public var sourceKind: ImportSourceKind
    public var pages: [ImportPageUpload]
    /// Call `ocr_kick` after the rows land (best-effort; pg_cron picks it up otherwise).
    /// Ignored when `awaitGrouping` is true.
    public var kick: Bool
    /// When true, every page uploads as its own `AWAITING_GROUPING` item (both full
    /// + thumb) without folding `joinsPrevious`, and the worker is NOT kicked until
    /// `finalizeImportGrouping` releases the groups to `PENDING`.
    public var awaitGrouping: Bool

    public init(
        ownerId: String, name: String, targetCollectionId: String?, config: OcrBatchConfig,
        sourceKind: ImportSourceKind = .images, pages: [ImportPageUpload], kick: Bool = true,
        awaitGrouping: Bool = false
    ) {
        self.ownerId = ownerId
        self.name = name
        self.targetCollectionId = targetCollectionId
        self.config = config
        self.sourceKind = sourceKind
        self.pages = pages
        self.kick = kick
        self.awaitGrouping = awaitGrouping
    }
}

public struct ImportUploadProgress: Sendable, Hashable {
    public enum Phase: String, Sendable { case uploading, finalizing, kicking, done }
    public let phase: Phase
    public let done: Int
    public let total: Int
}

public struct ImportBatchUploadResult: Sendable, Hashable {
    public let batchId: String
    public let itemIds: [String]
    /// Non-nil when `ocr_kick` failed (e.g. `OCR_WORKER_NOT_CONFIGURED: …`). The
    /// batch is still saved; the worker cron tick will pick it up once configured.
    public let kickError: String?
}

/// A planned `import_items` row: the leader page plus any folded-in continuations.
public struct ImportPagePlanEntry: Sendable, Hashable {
    public let leaderIndex: Int
    public let pageIndex: Int
    public let extraIndices: [Int]
}

public enum ImportPagePlanner {
    /// Pure port of `planPageGroups`: a `joinsPrevious` page folds into the
    /// previous leader; the first page can never join. `pageIndex` counts leaders.
    public static func plan(_ pages: [ImportPageUpload]) -> [ImportPagePlanEntry] {
        var out: [(leader: Int, extras: [Int])] = []
        for (i, page) in pages.enumerated() {
            if page.joinsPrevious, !out.isEmpty {
                out[out.count - 1].extras.append(i)
            } else {
                out.append((i, []))
            }
        }
        return out.enumerated().map { ImportPagePlanEntry(leaderIndex: $1.leader, pageIndex: $0, extraIndices: $1.extras) }
    }
}

/// Hardware volume button direction when scanning cookbook pages on iOS.
/// Mirrors `apps/mobile/ios/App/App/CybVolumeButtonPlugin.swift` + `CameraScanner.tsx`:
/// - `down`: capture a new recipe page (`joinsPrevious = false`)
/// - `up`: capture and continue the previous recipe (`joinsPrevious = true` when a previous page exists)
public enum VolumeShutterDirection: String, Sendable, Hashable {
    case up
    case down

    public func joinsPrevious(existingPageCount: Int) -> Bool {
        self == .up && existingPageCount > 0
    }
}

/// Pure grouping model mirroring `apps/web/src/import/groupingModel.ts`.
/// `removedSplits` holds boundary indices `i` (between page `i` and page `i + 1`)
/// whose split has been REMOVED — merging those adjacent pages into one recipe group.
public enum ImportGroupingModel {
    /// Convert capture-time `joinsPrevious` flags into initial `removedSplits`.
    /// Page `i` joining its predecessor removes split `i - 1`. Leading `true` is ignored.
    public static func initialRemovedSplits(joinsPrevious: [Bool]) -> Set<Int> {
        var splits: Set<Int> = []
        for i in joinsPrevious.indices.dropFirst() where joinsPrevious[i] {
            splits.insert(i - 1)
        }
        return splits
    }

    public static func toggleSplit(_ set: Set<Int>, at index: Int) -> Set<Int> {
        var next = set
        if next.contains(index) {
            next.remove(index)
        } else {
            next.insert(index)
        }
        return next
    }

    public static func mergeAllSplits(pageCount: Int) -> Set<Int> {
        guard pageCount > 1 else { return [] }
        return Set(0..<(pageCount - 1))
    }

    public static func deriveGroups<T>(_ items: [T], removedSplits: Set<Int>) -> [[T]] {
        guard let first = items.first else { return [] }
        var groups: [[T]] = [[first]]
        for i in 1..<items.count {
            if removedSplits.contains(i - 1) {
                groups[groups.count - 1].append(items[i])
            } else {
                groups.append([items[i]])
            }
        }
        return groups
    }

    public static func buildFinalizePayload(_ groups: [[ImportItem]]) -> [[String]] {
        groups.map { $0.map(\.id) }
    }

    /// Whether `absorbing` may be folded into another item by
    /// `import_merge_items`. That RPC moves only each absorbed item's primary
    /// `storage_path`, so an item that already carries continuation pages
    /// (`extraStoragePaths`) would lose them — it has to be ungrouped first.
    public static func canAbsorb(_ absorbing: [ImportItem]) -> Bool {
        absorbing.allSatisfy { $0.extraStoragePaths.isEmpty }
    }

    /// Whether `import_split_item` can safely ungroup `leader`. The RPC only
    /// revives existing `DISCARDED` rows for the continuation pages and then
    /// clears `extra_storage_paths` unconditionally, so every extra path must
    /// have a matching discarded row in the batch — otherwise (older native
    /// uploads that never had per-page rows) Ungroup would drop those pages.
    public static func canUngroup(_ leader: ImportItem, batchItems: [ImportItem]) -> Bool {
        guard !leader.extraStoragePaths.isEmpty else { return false }
        let discardedPaths = Set(
            batchItems
                .filter { $0.id != leader.id && $0.batchId == leader.batchId && $0.status == .discarded }
                .map(\.storagePath)
        )
        return leader.extraStoragePaths.allSatisfy(discardedPaths.contains)
    }
}

// MARK: - Edge function results

public enum VideoPlatform: String, Sendable, Codable, Hashable {
    case youtube, tiktok, instagram, website
}

public struct VideoImportResult: Sendable, Codable, Hashable, Identifiable {
    public let platform: String
    /// Display title for the per-platform collection ("YouTube", or the site's name).
    public let platformTitle: String
    public let sourceUrl: String
    public var drafts: [ParsedRecipeDraft] { recipeDrafts.map(\.draft) }
    public let recipeDrafts: [ImportRecipeDraft]

    public var id: String { sourceUrl }
    public var platformKind: VideoPlatform { VideoPlatform(rawValue: platform) ?? .website }

    public init(platform: String, platformTitle: String, sourceUrl: String, drafts: [ParsedRecipeDraft]) {
        self.platform = platform
        self.platformTitle = platformTitle
        self.sourceUrl = sourceUrl
        self.recipeDrafts = drafts.map { ImportRecipeDraft(draft: $0) }
    }

    init(platform: String, platformTitle: String, sourceUrl: String, recipeDrafts: [ImportRecipeDraft]) {
        self.platform = platform
        self.platformTitle = platformTitle
        self.sourceUrl = sourceUrl
        self.recipeDrafts = recipeDrafts
    }

    enum CodingKeys: String, CodingKey {
        case sourceUrl, platformTitle, platform
        case recipeDrafts = "drafts"
    }
}

public struct PdfImportResult: Sendable, Codable, Hashable, Identifiable {
    public let sourceUrl: String?
    public let platformTitle: String
    public var drafts: [ParsedRecipeDraft] { recipeDrafts.map(\.draft) }
    public let recipeDrafts: [ImportRecipeDraft]

    public var id: String { sourceUrl ?? platformTitle }

    public init(sourceUrl: String?, platformTitle: String, drafts: [ParsedRecipeDraft]) {
        self.sourceUrl = sourceUrl
        self.platformTitle = platformTitle
        self.recipeDrafts = drafts.map { ImportRecipeDraft(draft: $0) }
    }

    init(sourceUrl: String?, platformTitle: String, recipeDrafts: [ImportRecipeDraft]) {
        self.sourceUrl = sourceUrl
        self.platformTitle = platformTitle
        self.recipeDrafts = recipeDrafts
    }

    enum CodingKeys: String, CodingKey {
        case sourceUrl, platformTitle
        case recipeDrafts = "drafts"
    }
}

public struct BookMetadata: Sendable, Codable, Hashable {
    public var title: String?
    public var author: String?
    public var publisher: String?
    public var publicationYear: Int?
    public var coverUrl: String?

    public init(title: String? = nil, author: String? = nil, publisher: String? = nil, publicationYear: Int? = nil, coverUrl: String? = nil) {
        self.title = title
        self.author = author
        self.publisher = publisher
        self.publicationYear = publicationYear
        self.coverUrl = coverUrl
    }
}

public struct IsbnLookupResult: Sendable, Codable, Hashable, Identifiable {
    /// Normalized ISBN-10/13, or nil when none was readable.
    public let isbn: String?
    public var metadata: BookMetadata?

    public var id: String { isbn ?? "none" }

    public init(isbn: String?, metadata: BookMetadata? = nil) {
        self.isbn = isbn
        self.metadata = metadata
    }
}

/// Machine-readable failure from an import Edge Function or RPC
/// (`{ error, code, platform? }` — `NO_GEMINI_KEY`, `UNSUPPORTED_URL`,
/// `NEEDS_CAPTION`, `EXTRACTION_FAILED`, `NO_ISBN_FOUND`, `SCAN_FAILED`,
/// `OCR_WORKER_NOT_CONFIGURED`, `UNKNOWN`).
public struct ImportFunctionError: Error, Sendable, LocalizedError, Hashable {
    public let code: String
    public let message: String
    public let platform: String?
    public let statusCode: Int
    public let sourceUrl: String?

    public init(code: String, message: String, platform: String? = nil, statusCode: Int = 0, sourceUrl: String? = nil) {
        self.code = code
        self.message = message
        self.platform = platform
        self.statusCode = statusCode
        self.sourceUrl = sourceUrl
    }

    public var errorDescription: String? {
        switch code {
        case "NO_GEMINI_KEY": "Add a Gemini API key in Settings → OCR to import with AI. (\(message))"
        case "NEEDS_CAPTION": "This post needs its caption pasted in to extract the recipe."
        case "OCR_WORKER_NOT_CONFIGURED": "The OCR worker isn't configured on the server yet. Your pages are saved and will process once it is."
        default: message
        }
    }

    /// Lift a raw `SupabaseError.httpError` body into a typed error.
    static func from(_ error: Error) -> Error {
        guard case let SupabaseError.httpError(status, body) = error else { return error }
        let obj = (body.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) }) as? [String: Any]
        let message = (obj?["error"] as? String) ?? (obj?["message"] as? String) ?? body
        var code = (obj?["code"] as? String) ?? "UNKNOWN"
        if message.hasPrefix("OCR_WORKER_NOT_CONFIGURED") { code = "OCR_WORKER_NOT_CONFIGURED" }
        if status == 401 && code == "UNKNOWN" { code = "UNAUTHORIZED" }
        return ImportFunctionError(code: code, message: message, platform: obj?["platform"] as? String, statusCode: status, sourceUrl: obj?["sourceUrl"] as? String)
    }
}

// MARK: - Draft decoding

/// The editable draft plus import wire metadata. Retain the original JSON when
/// acknowledging a subset of an item's drafts so other clients keep all fields.
public struct ImportRecipeDraft: Sendable, Codable, Hashable {
    public var draft: ParsedRecipeDraft { didSet { raw = nil } }
    public let sourceUrl: String?
    public let notes: String?
    private var raw: ImportJSONValue?

    public init(draft: ParsedRecipeDraft, sourceUrl: String? = nil, notes: String? = nil) {
        self.draft = draft
        self.sourceUrl = sourceUrl
        self.notes = notes
        self.raw = nil
    }

    public init(from decoder: Decoder) throws {
        let raw = try ImportJSONValue(from: decoder)
        guard let obj = raw.foundationValue as? [String: Any] else {
            throw DecodingError.typeMismatch(Self.self, .init(codingPath: decoder.codingPath, debugDescription: "Expected a recipe draft object"))
        }
        self.init(obj: obj, raw: raw)
    }

    private init(obj: [String: Any], raw: ImportJSONValue) {
        self.raw = raw
        draft = ImportDraftDecoder.decodeDraft(obj) ?? ParsedRecipeDraft()
        sourceUrl = obj["sourceUrl"] as? String
        notes = obj["notes"] as? String
    }

    fileprivate static func decodeList(_ raw: ImportJSONValue) -> [Self] {
        let entries: [ImportJSONValue]
        if case .array(let array) = raw { entries = array } else { entries = [raw] }
        return entries.compactMap { entry in
            guard let obj = entry.foundationValue as? [String: Any] else { return nil }
            return Self(obj: obj, raw: entry)
        }
    }

    public func encode(to encoder: Encoder) throws {
        if let raw {
            try raw.encode(to: encoder)
        } else {
            try draft.encode(to: encoder)
            var container = encoder.container(keyedBy: MetadataKeys.self)
            try container.encodeIfPresent(sourceUrl, forKey: .sourceUrl)
            try container.encodeIfPresent(notes, forKey: .notes)
        }
    }

    private enum MetadataKeys: String, CodingKey { case sourceUrl, notes }

    /// Promote with fresh child IDs and remapped ingredient references.
    public func recipe(
        id: String = UUID().uuidString.lowercased(), sourceUrl: String? = nil,
        bookTitle: String? = nil, pageNumbers: [Int]? = nil
    ) -> Recipe {
        var ids: [String: String] = [:]
        let ingredients = draft.ingredients.map { ingredient in
            let id = UUID().uuidString.lowercased()
            ids[ingredient.id] = id
            if let quantity = ingredient.quantity, ingredient.isMeasured {
                return Ingredient.measured(
                    id: id, name: ingredient.name, quantity: quantity, preparation: ingredient.preparation,
                    notes: ingredient.notes, linkedRecipeId: ingredient.linkedRecipeId, linkSource: ingredient.linkSource
                )
            }
            return Ingredient.vague(
                id: id, name: ingredient.name, preparation: ingredient.preparation, notes: ingredient.notes,
                description: ingredient.description, linkedRecipeId: ingredient.linkedRecipeId, linkSource: ingredient.linkSource
            )
        }
        let instructions = draft.instructions.enumerated().map { index, instruction in
            Instruction(
                stepNumber: index + 1, text: instruction.text,
                ingredientRefs: instruction.ingredientRefs.compactMap { ref in
                    ids[ref.ingredientId].map { IngredientRef(ingredientId: $0, quantity: ref.quantity) }
                },
                temperature: instruction.temperature, subInstructions: instruction.subInstructions,
                simplifiedSteps: instruction.simplifiedSteps, notes: instruction.notes
            )
        }
        let title = draft.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        return Recipe(
            id: id, title: title.flatMap { $0.isEmpty ? nil : $0 } ?? "Untitled Recipe", servings: draft.servings,
            ingredients: ingredients, instructions: instructions, notes: notes,
            description: draft.description, timeEstimate: draft.timeEstimate, equipment: draft.equipment,
            bookTitle: bookTitle ?? draft.bookTitle, pageNumbers: pageNumbers ?? draft.pageNumbers,
            sourceImageText: draft.sourceImageText, sourceUrl: sourceUrl ?? self.sourceUrl
        )
    }
}

/// Tolerant decoder for `ParsedRecipeDraft` JSON as produced by `parseLlmJson`
/// (camelCase domain field names). Malformed entries degrade rather than throw.
public enum ImportDraftDecoder {
    public static func decodeDrafts(_ raw: Any?) -> [ParsedRecipeDraft] {
        guard let arr = raw as? [Any] else {
            if let single = raw as? [String: Any] { return decodeDraft(single).map { [$0] } ?? [] }
            return []
        }
        return arr.compactMap { ($0 as? [String: Any]).flatMap(decodeDraft) }
    }

    public static func decodeDrafts(json data: Data) -> [ParsedRecipeDraft] {
        decodeDrafts(try? JSONSerialization.jsonObject(with: data))
    }

    public static func decodeDraft(_ obj: [String: Any]) -> ParsedRecipeDraft? {
        let decoder = JSONDecoder()
        func decode<T: Decodable>(_ type: T.Type, _ value: Any) -> T? {
            guard JSONSerialization.isValidJSONObject(value),
                  let data = try? JSONSerialization.data(withJSONObject: value)
            else { return nil }
            return try? decoder.decode(T.self, from: data)
        }
        func string(_ key: String) -> String? {
            guard let s = obj[key] as? String else { return nil }
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? nil : t
        }

        var servings: Servings?
        if let s = obj["servings"] as? [String: Any], let amount = number(s["amount"]), amount > 0 {
            servings = Servings(uncheckedAmount: amount, description: s["description"] as? String, amountMax: number(s["amountMax"]).flatMap { $0 >= amount ? $0 : nil })
        } else if let amount = number(obj["servings"]), amount > 0 {
            servings = Servings(uncheckedAmount: amount)
        }

        var leftover = (obj["leftover"] as? [Any])?.compactMap { $0 as? String } ?? []
        var ingredients: [Ingredient] = []
        for raw in (obj["ingredients"] as? [Any]) ?? [] {
            if let line = raw as? String {
                if let parsed = IngredientParser.parseLine(line) { ingredients.append(parsed) } else { leftover.append(line) }
            } else if let ing = decode(Ingredient.self, raw), !ing.name.isEmpty {
                ingredients.append(ing)
            }
        }
        var instructions: [Instruction] = []
        for (i, raw) in ((obj["instructions"] as? [Any]) ?? []).enumerated() {
            if let text = raw as? String {
                instructions.append(Instruction(stepNumber: i + 1, text: text))
            } else if let step = decode(Instruction.self, raw), !step.text.isEmpty {
                instructions.append(step)
            }
        }
        let equipment = (obj["equipment"] as? [Any])?.compactMap { $0 as? String }
        let pageNumbers = (obj["pageNumbers"] as? [Any])?.compactMap { number($0).flatMap(Int.init(exactly:)) }

        let draft = ParsedRecipeDraft(
            title: string("title"),
            servings: servings,
            ingredients: ingredients,
            instructions: instructions,
            leftover: leftover,
            complete: obj["complete"] as? Bool,
            description: string("description"),
            timeEstimate: string("timeEstimate"),
            equipment: equipment?.isEmpty == false ? equipment : nil,
            bookTitle: string("bookTitle"),
            pageNumbers: pageNumbers?.isEmpty == false ? pageNumbers : nil,
            sourceImageText: obj["sourceImageText"] as? String
        )
        if draft.title == nil && draft.ingredients.isEmpty && draft.instructions.isEmpty && draft.leftover.isEmpty {
            return nil
        }
        return draft
    }

    private static func number(_ v: Any?) -> Double? {
        let value: Double?
        if let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() {
            value = n.doubleValue
        } else if let s = v as? String {
            value = Double(s.trimmingCharacters(in: .whitespacesAndNewlines))
        } else {
            value = nil
        }
        return value.flatMap { $0.isFinite ? $0 : nil }
    }
}

/// Minimal JSON tree so `Decodable` rows can carry an arbitrary JSONB column.
private enum ImportJSONValue: Sendable, Codable, Hashable {
    case null, bool(Bool), integer(Int64), number(Double), string(String), array([ImportJSONValue]), object([String: ImportJSONValue])

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let i = try? c.decode(Int64.self) { self = .integer(i) }
        else if let n = try? c.decode(Double.self) { self = .number(n) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([ImportJSONValue].self) { self = .array(a) }
        else { self = .object(try c.decode([String: ImportJSONValue].self)) }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let b): try c.encode(b)
        case .integer(let i): try c.encode(i)
        case .number(let n): try c.encode(n)
        case .string(let s): try c.encode(s)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        }
    }

    var foundationValue: Any {
        switch self {
        case .null: NSNull()
        case .bool(let b): b
        case .integer(let i): i
        case .number(let n): n
        case .string(let s): s
        case .array(let a): a.map(\.foundationValue)
        case .object(let o): o.mapValues(\.foundationValue)
        }
    }
}

// MARK: - Pure helpers (ISBN, PDF source URL, Open Library)

public enum ISBN {
    /// Port of `normalizeIsbn`: strip dashes/spaces, uppercase X, validate length.
    public static func normalize(_ input: String) -> String? {
        let cleaned = input.filter { !$0.isWhitespace && $0 != "-" }.uppercased()
        let chars = Array(cleaned)
        if chars.count == 13, chars.allSatisfy(\.isASCIIDigit) { return cleaned }
        if chars.count == 10, chars.prefix(9).allSatisfy(\.isASCIIDigit), chars[9].isASCIIDigit || chars[9] == "X" {
            return cleaned
        }
        return nil
    }
}

private extension Character {
    var isASCIIDigit: Bool { isASCII && isNumber }
}

public enum PdfSourceURLExtractor {
    /// Port of `firstUrlIn` (`apps/web/src/import/pdfSourceUrl.ts`).
    public static func firstURL(in text: String) -> String? {
        if let m = match(#"\bhttps?://\S+"#, in: text) { return trim(m) }
        if let w = match(#"\bwww\.\S+\.\S+"#, in: text) { return trim("https://\(w)") }
        return nil
    }

    /// Print-to-PDF stamps the source URL in the footer (preferred) or header.
    /// Pass a page's text lines in reading order; the last/first `band` lines are scanned.
    public static func findSourceURL(pageLines: [String], band: Int = 3) -> String? {
        let lines = pageLines.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard !lines.isEmpty, band > 0 else { return nil }
        return firstURL(in: lines.suffix(band).joined(separator: " "))
            ?? firstURL(in: lines.prefix(band).joined(separator: " "))
    }

    private static func match(_ pattern: String, in text: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let r = Range(m.range, in: text)
        else { return nil }
        return String(text[r])
    }

    private static func trim(_ u: String) -> String {
        let junk: Set<Character> = [".", ",", ";", ":", "!", "?", ")", "]", "}", "'", "\"", "»"]
        var s = Substring(u)
        while let last = s.last, junk.contains(last) { s = s.dropLast() }
        return String(s)
    }
}

public enum OpenLibrary {
    public static func metadataURL(isbn: String) -> URL {
        var url = URLComponents()
        url.scheme = "https"
        url.host = "openlibrary.org"
        url.path = "/api/books"
        url.queryItems = [
            URLQueryItem(name: "bibkeys", value: "ISBN:\(isbn)"),
            URLQueryItem(name: "format", value: "json"),
            URLQueryItem(name: "jscmd", value: "data"),
        ]
        return url.url ?? URL(fileURLWithPath: "/")
    }

    public static func coverURL(isbn: String) -> URL {
        let base = URL(string: "https://covers.openlibrary.org/b/isbn")!
        return base.appending(component: "\(ISBN.normalize(isbn) ?? "")-L.jpg")
            .appending(queryItems: [URLQueryItem(name: "default", value: "false")])
    }

    /// Parse the `jscmd=data` response (port of `fetchMetadata`).
    public static func parseMetadata(_ data: Data, isbn: String) -> BookMetadata? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let entry = root["ISBN:\(isbn)"] as? [String: Any]
        else { return nil }
        func names(_ key: String) -> String? {
            let joined = ((entry[key] as? [[String: Any]]) ?? []).compactMap { $0["name"] as? String }.filter { !$0.isEmpty }.joined(separator: ", ")
            return joined.isEmpty ? nil : joined
        }
        var year: Int?
        if let raw = entry["publish_date"] as? String,
           let re = try? NSRegularExpression(pattern: #"\b(1[5-9]\d{2}|2\d{3})\b"#),
           let m = re.firstMatch(in: raw, range: NSRange(raw.startIndex..., in: raw)),
           let r = Range(m.range(at: 1), in: raw) {
            year = Int(raw[r])
        }
        let cover = entry["cover"] as? [String: Any]
        return BookMetadata(
            title: entry["title"] as? String,
            author: names("authors"),
            publisher: names("publishers"),
            publicationYear: year,
            coverUrl: (cover?["large"] as? String) ?? (cover?["medium"] as? String) ?? (cover?["small"] as? String)
        )
    }

    /// Fetch metadata for an ISBN. Failures are non-fatal (returns nil).
    public static func lookup(isbn rawIsbn: String, transport: any HTTPTransport = URLSessionHTTPTransport()) async -> BookMetadata? {
        guard let isbn = ISBN.normalize(rawIsbn) else { return nil }
        guard let resp = try? await transport.send(HTTPRequest(url: metadataURL(isbn: isbn))),
              (200..<300).contains(resp.statusCode)
        else { return nil }
        return parseMetadata(resp.body, isbn: isbn)
    }

    /// Fetch the large cover JPEG (nil when Open Library has none).
    public static func cover(isbn rawIsbn: String, transport: any HTTPTransport = URLSessionHTTPTransport()) async -> Data? {
        guard let isbn = ISBN.normalize(rawIsbn),
              let resp = try? await transport.send(HTTPRequest(url: coverURL(isbn: isbn))),
              (200..<300).contains(resp.statusCode), resp.body.count >= 256
        else { return nil }
        return resp.body
    }
}

/// JSON-null for absent optionals inside `[String: Any]` payloads.
private func importNullable(_ value: Any?) -> Any { value ?? NSNull() }

// MARK: - SupabaseClient import API

extension SupabaseClient {
    public static let importsBucket = "imports"
    static let importReadPageSize = 500
    static let importFilterChunkSize = 50
    static let importUploadConcurrency = 4

    /// Storage paths for a page (matches `uploadBatch.ts`).
    public static func importPagePath(ownerId: String, batchId: String, itemId: String) -> String {
        "\(ownerId)/\(batchId)/pages/\(itemId).jpg"
    }

    public static func importThumbPath(ownerId: String, batchId: String, itemId: String) -> String {
        "\(ownerId)/\(batchId)/thumbs/\(itemId).jpg"
    }

    // MARK: Bulk OCR upload

    /// Full create-batch pipeline: upload page + thumb JPEGs to `imports`, upsert
    /// the `import_batches` row and its `import_items`, then `ocr_kick`.
    public func uploadImportBatch(
        _ input: ImportBatchUploadInput,
        batchId: String = UUID().uuidString.lowercased(),
        makeId: @Sendable () -> String = { UUID().uuidString.lowercased() },
        onProgress: (@Sendable (ImportUploadProgress) -> Void)? = nil
    ) async throws -> ImportBatchUploadResult {
        guard !input.pages.isEmpty else {
            throw ImportFunctionError(code: "NO_PAGES", message: "Add at least one page to import.")
        }
        guard input.config.isConfigured else {
            throw ImportFunctionError(code: "OCR_NOT_CONFIGURED", message: "Set up an OCR key before importing pages.")
        }
        let owner = input.ownerId
        let pageIds = input.pages.map { _ in makeId() }
        // In group-first mode (`awaitGrouping`), every page uploads as its own
        // AWAITING_GROUPING item so chaining remains undoable on the organizer screen.
        let plan: [ImportPagePlanEntry] = input.awaitGrouping
            ? input.pages.indices.map { ImportPagePlanEntry(leaderIndex: $0, pageIndex: $0, extraIndices: []) }
            : ImportPagePlanner.plan(input.pages)

        let cfg = input.config
        let prompt = cfg.prompt?.trimmingCharacters(in: .whitespacesAndNewlines)
        let batchRow: [String: Any] = [
            "id": batchId,
            "owner_id": owner,
            "name": input.name,
            "batch_kind": "STANDARD",
            "source_kind": input.sourceKind.rawValue,
            "target_collection_id": importNullable(input.targetCollectionId),
            "default_model": cfg.resolvedModel,
            "default_provider": cfg.provider,
            "default_prompt": importNullable(prompt?.isEmpty == false ? prompt : nil),
            "fallback_model": importNullable(cfg.fallbackModel),
            "fallback_provider": importNullable(cfg.fallbackProvider),
            "default_endpoint": importNullable(cfg.endpoint),
            "fallback_endpoint": importNullable(cfg.fallbackEndpoint),
            "key_owner_id": importNullable(cfg.keyOwnerId),
            "recitation_policy": "ASK",
            "status": "OPEN",
            "total_items": plan.count,
            "is_planner": false,
        ]
        try await restInsert(
            table: "import_batches",
            jsonBody: JSONSerialization.data(withJSONObject: batchRow, options: [.sortedKeys]),
            returnRepresentation: false
        )

        do {
            return try await stageImportBatch(input, batchId: batchId, pageIds: pageIds, plan: plan, onProgress: onProgress)
        } catch {
            // Some uploads may already have reached storage, even if the
            // request was cancelled. Use a separate task for the rollback.
            let paths = plan.flatMap { entry in
                let id = pageIds[entry.leaderIndex]
                return [Self.importPagePath(ownerId: owner, batchId: batchId, itemId: id),
                        Self.importThumbPath(ownerId: owner, batchId: batchId, itemId: id)]
                    + entry.extraIndices.map { Self.importPagePath(ownerId: owner, batchId: batchId, itemId: pageIds[$0]) }
            }
            do {
                try await Task.detached {
                    try await self.restDelete(table: "import_batches", filterQuery: [
                        URLQueryItem(name: "id", value: "eq.\(batchId)"),
                        URLQueryItem(name: "owner_id", value: "eq.\(owner)"),
                    ])
                    try await self.removeImportPaths(paths)
                }.value
            } catch let cleanupError {
                throw ImportFunctionError(code: "UPLOAD_CLEANUP_FAILED", message: "The import failed (\(error.localizedDescription)). Cleanup also failed for batch \(batchId): \(cleanupError.localizedDescription)")
            }
            throw error
        }
    }

    private func stageImportBatch(
        _ input: ImportBatchUploadInput, batchId: String, pageIds: [String], plan: [ImportPagePlanEntry],
        onProgress: (@Sendable (ImportUploadProgress) -> Void)?
    ) async throws -> ImportBatchUploadResult {
        let owner = input.ownerId
        let leaders = Set(plan.map(\.leaderIndex))
        // Continuations only have a page reference, so upload thumbnails for leaders.

        let total = input.pages.count
        onProgress?(ImportUploadProgress(phase: .uploading, done: 0, total: total))
        try await withThrowingTaskGroup(of: Void.self) { group in
            var next = 0
            var completed = 0
            func addNext() {
                guard next < total else { return }
                let i = next
                next += 1
                let page = input.pages[i]
                let id = pageIds[i]
                group.addTask {
                    try await self.storageUpload(
                        bucket: Self.importsBucket,
                        path: Self.importPagePath(ownerId: owner, batchId: batchId, itemId: id),
                        data: page.fullJpeg,
                        contentType: "image/jpeg"
                    )
                    if leaders.contains(i) {
                        try await self.storageUpload(
                            bucket: Self.importsBucket,
                            path: Self.importThumbPath(ownerId: owner, batchId: batchId, itemId: id),
                            data: page.thumbJpeg,
                            contentType: "image/jpeg"
                        )
                    }
                }
            }
            for _ in 0..<min(Self.importUploadConcurrency, total) { addNext() }
            while try await group.next() != nil {
                completed += 1
                onProgress?(ImportUploadProgress(phase: .uploading, done: completed, total: total))
                addNext()
            }
        }

        onProgress?(ImportUploadProgress(phase: .finalizing, done: 0, total: 1))
        // 3. Item rows (same shape as web `buildImportItemInsertPayload`).
        let initialStatus = input.awaitGrouping ? ImportItemStatus.awaitingGrouping : .pending
        let itemRows: [[String: Any]] = plan.map { entry in
            let page = input.pages[entry.leaderIndex]
            let id = pageIds[entry.leaderIndex]
            return [
                "id": id,
                "batch_id": batchId,
                "owner_id": owner,
                "page_index": entry.pageIndex,
                "storage_path": Self.importPagePath(ownerId: owner, batchId: batchId, itemId: id),
                "thumb_path": Self.importThumbPath(ownerId: owner, batchId: batchId, itemId: id),
                "source_pdf_path": NSNull(),
                "source_pdf_page": importNullable(page.sourcePdfPage),
                "assigned_collection_id": importNullable(input.targetCollectionId),
                "assigned_page_number": NSNull(),
                "assigned_recipe_id": NSNull(),
                "is_toc": page.kind == .toc,
                "kind": page.kind.rawValue,
                "status": initialStatus.rawValue,
                "extra_storage_paths": entry.extraIndices.map {
                    Self.importPagePath(ownerId: owner, batchId: batchId, itemId: pageIds[$0])
                },
            ]
        }
        // One statement makes the whole item set visible to the worker at once.
        try await restInsert(
            table: "import_items",
            jsonBody: JSONSerialization.data(withJSONObject: itemRows, options: [.sortedKeys]),
            returnRepresentation: false
        )

        // 4. Nudge the worker (best-effort; skipped when awaiting grouping).
        var kickError: String?
        if input.kick && !input.awaitGrouping {
            onProgress?(ImportUploadProgress(phase: .kicking, done: 0, total: 1))
            do {
                try await kickOcr(batchId: batchId)
            } catch {
                kickError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        }
        onProgress?(ImportUploadProgress(phase: .done, done: total, total: total))
        return ImportBatchUploadResult(
            batchId: batchId,
            itemIds: plan.map { pageIds[$0.leaderIndex] },
            kickError: kickError
        )
    }

    /// `ocr_kick` — wakes the import worker. Throws `ImportFunctionError`
    /// with code `OCR_WORKER_NOT_CONFIGURED` when Vault has no worker config.
    public func kickOcr(batchId: String? = nil) async throws {
        let body: [String: Any] = batchId.map { ["p_batch_id": $0] } ?? [:]
        try await importRPC("ocr_kick", body)
    }

    // MARK: Reads

    public func listImportBatches(includeArchived: Bool = true, limit: Int = 100) async throws -> [ImportBatch] {
        var q = [
            URLQueryItem(name: "select", value: "*"),
            URLQueryItem(name: "order", value: "created_at.desc,id.asc"),
        ]
        if !includeArchived { q.append(URLQueryItem(name: "status", value: "eq.OPEN")) }
        return try await listImportRows(table: "import_batches", query: q, limit: limit)
    }

    public func fetchImportBatch(id: String) async throws -> ImportBatch? {
        let rows: [ImportBatch] = try await decodeRows(restSelect(table: "import_batches", queryItems: [
            URLQueryItem(name: "select", value: "*"),
            URLQueryItem(name: "id", value: "eq.\(id)"),
        ]))
        return rows.first
    }

    public func listImportItems(batchId: String) async throws -> [ImportItem] {
        try await listImportRows(table: "import_items", query: [
            URLQueryItem(name: "select", value: "*"),
            URLQueryItem(name: "batch_id", value: "eq.\(batchId)"),
            URLQueryItem(name: "order", value: "page_index.asc,id.asc"),
        ])
    }

    /// Items across many batches (for per-batch status counts on the list screen).
    public func listImportItems(batchIds: [String]) async throws -> [ImportItem] {
        try await listImportRows(table: "import_items", field: "batch_id", ids: batchIds, query: [
            URLQueryItem(name: "select", value: "id,batch_id,status,needs_fallback,last_error,page_index"),
            URLQueryItem(name: "order", value: "id.asc"),
        ])
    }

    public func fetchImportItem(id: String) async throws -> ImportItem? {
        let rows: [ImportItem] = try await decodeRows(restSelect(table: "import_items", queryItems: [
            URLQueryItem(name: "select", value: "*"),
            URLQueryItem(name: "id", value: "eq.\(id)"),
        ]))
        return rows.first
    }

    public func listImportItemAttempts(itemIds: [String]) async throws -> [ImportItemAttempt] {
        try await listImportRows(table: "import_item_attempts", field: "item_id", ids: itemIds, query: [
            URLQueryItem(name: "select", value: "*"),
            URLQueryItem(name: "order", value: "attempt_no.asc,id.asc"),
        ])
    }

    private func listImportRows<T: Decodable>(
        table: String, field: String, ids: [String], query: [URLQueryItem]
    ) async throws -> [T] {
        let unique = Array(Set(ids)).sorted()
        var result: [T] = []
        for start in stride(from: 0, to: unique.count, by: Self.importFilterChunkSize) {
            let slice = unique[start..<min(start + Self.importFilterChunkSize, unique.count)]
            result += try await listImportRows(table: table, query: query + [
                URLQueryItem(name: field, value: "in.(\(slice.joined(separator: ",")))"),
            ])
        }
        return result
    }

    private func listImportRows<T: Decodable>(
        table: String, query: [URLQueryItem], limit: Int = .max
    ) async throws -> [T] {
        var result: [T] = []
        while result.count < limit {
            let pageSize = min(Self.importReadPageSize, limit - result.count)
            let page: [T] = try await decodeRows(restSelect(table: table, queryItems: query + [
                URLQueryItem(name: "limit", value: String(pageSize)),
                URLQueryItem(name: "offset", value: String(result.count)),
            ]))
            result += page
            if page.count < pageSize { break }
            try Task.checkCancellation()
        }
        return result
    }

    /// Port of web `getEffectiveOcrConfig`: own prefs (with a matching key) win,
    /// then the household's shared config, then own prefs / any key. Nil means
    /// nothing is configured (show onboarding). `fallback` is the device-local
    /// "Fallback model" setting (web keeps it in localStorage).
    ///
    /// `fallbackDisabled` is the user's explicit "None" choice for that
    /// setting: the snapshot then carries no fallback at all. Without it a nil
    /// `fallback` means "unset" and resolves to the GPT-5.4 default, which
    /// would silently re-enable a fallback the user turned off.
    public func getEffectiveOcrConfig(fallback: SavedOcrModel? = nil, fallbackDisabled: Bool = false) async throws -> OcrBatchConfig? {
        async let prefsData = try? restSelect(table: "user_ocr_prefs", queryItems: [
            URLQueryItem(name: "select", value: "provider,model,prompt,updated_at"),
        ])
        async let keysData = try? restSelect(table: "user_ocr_keys", queryItems: [
            URLQueryItem(name: "select", value: "provider,endpoint,key_fingerprint,base_url,rotated_at"),
        ])
        let prefs = (await prefsData).flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [[String: Any]] }?.first
        let keys = (await keysData).flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [[String: Any]] } ?? []

        func own(provider: String, model: String, endpoint: String? = nil, prompt: String?, isConfigured: Bool = true) -> OcrBatchConfig {
            OcrBatchConfig(
                provider: provider, model: model, endpoint: endpoint, prompt: prompt,
                fallbackProvider: fallbackDisabled ? nil : (fallback?.provider.rawValue ?? OcrProvider.openaiCompatible.rawValue),
                fallbackModel: fallbackDisabled ? nil : (fallback?.model ?? "gpt-5.4"),
                fallbackEndpoint: fallbackDisabled ? nil : fallback.flatMap { $0.endpoint == "default" ? nil : $0.endpoint },
                keyOwnerId: nil, source: .own, isConfigured: isConfigured
            )
        }
        func endpoint(_ key: [String: Any]) -> String? {
            let value = key["endpoint"] as? String
            return value == "default" || value == "" ? nil : value
        }
        let rankedKeys = keys.sorted { (endpoint($0) ?? "") < (endpoint($1) ?? "") }
        if let prefs, let provider = prefs["provider"] as? String,
           let key = rankedKeys.first(where: { ($0["provider"] as? String) == provider }) {
            return own(provider: provider, model: prefs["model"] as? String ?? "", endpoint: endpoint(key), prompt: prefs["prompt"] as? String)
        }
        if let hhData = try? await restSelect(table: "household_ocr_config", queryItems: [
            URLQueryItem(name: "select", value: "household_id,ocr_share_enabled,provider,model,prompt,fallback_provider,fallback_model,key_owner_id,updated_at"),
        ]), let hh = ((try? JSONSerialization.jsonObject(with: hhData)) as? [[String: Any]])?.first,
           (hh["ocr_share_enabled"] as? Bool) == true {
            return OcrBatchConfig(
                provider: hh["provider"] as? String ?? OcrProvider.gemini.rawValue,
                model: hh["model"] as? String ?? "",
                endpoint: nil,
                prompt: hh["prompt"] as? String,
                fallbackProvider: hh["fallback_provider"] as? String,
                fallbackModel: hh["fallback_model"] as? String,
                fallbackEndpoint: nil,
                keyOwnerId: hh["key_owner_id"] as? String,
                source: .household, isConfigured: (hh["key_owner_id"] as? String) != nil
            )
        }
        if let prefs, let provider = prefs["provider"] as? String {
            return own(provider: provider, model: prefs["model"] as? String ?? "", prompt: prefs["prompt"] as? String, isConfigured: false)
        }
        if let first = rankedKeys.first {
            let provider = (first["provider"] as? String) == OcrProvider.openaiCompatible.rawValue
                ? OcrProvider.openaiCompatible.rawValue : OcrProvider.gemini.rawValue
            return own(provider: provider, model: "", endpoint: endpoint(first), prompt: nil)
        }
        return nil
    }

    /// Short-lived signed URL for a page/thumb image in the private `imports` bucket.
    public func importImageURL(path: String, expiresIn: Int = 3600) async throws -> URL {
        try await storageSignedURL(bucket: Self.importsBucket, path: path, expiresIn: expiresIn)
    }

    /// Download raw bytes of a stored import page/thumb from the private `imports` bucket.
    public func downloadImportImage(path: String) async throws -> Data {
        try await storageDownload(bucket: Self.importsBucket, path: path)
    }

    /// Overwrite a page's stored full + thumb JPEGs in place (used after rotating a page).
    /// The thumbnail goes first: it is derived from the full image, so if the
    /// full upload then fails the stored full is still the original and a
    /// retry (re-download → rotate → replace) converges. Uploading the full
    /// first would leave a rotated full behind a stale thumb, and a retry
    /// would rotate it twice.
    public func replaceImportItemImage(
        storagePath: String,
        thumbPath: String?,
        fullJpeg: Data,
        thumbJpeg: Data
    ) async throws {
        if let thumbPath, !thumbPath.isEmpty {
            try await storageUpload(bucket: Self.importsBucket, path: thumbPath, data: thumbJpeg, contentType: "image/jpeg", upsert: true)
        }
        try await storageUpload(bucket: Self.importsBucket, path: storagePath, data: fullJpeg, contentType: "image/jpeg", upsert: true)
    }

    // MARK: Grouping & Reorganize

    /// Persist a changed page kind (RECIPE / TOC / NOTES) on an `AWAITING_GROUPING`
    /// item before `finalizeImportGrouping` releases it to `PENDING`.
    public func updateImportItemKindPreOcr(itemId: String, kind: ImportPageKind) async throws {
        let payload: [String: Any] = [
            "kind": kind.rawValue,
            "is_toc": kind == .toc,
        ]
        try await restUpdate(
            table: "import_items",
            filterQuery: [
                URLQueryItem(name: "id", value: "eq.\(itemId)"),
                URLQueryItem(name: "status", value: "eq.AWAITING_GROUPING"),
            ],
            jsonBody: JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        )
    }

    /// `import_finalize_grouping`: confirm groups for an `AWAITING_GROUPING` batch.
    /// Each inner array is `[primaryId, ...absorbedIds]`.
    public func finalizeImportGrouping(batchId: String, groups: [[String]]) async throws {
        try await importRPC("import_finalize_grouping", [
            "p_batch_id": batchId,
            "p_groups": groups,
        ])
    }

    /// `import_set_item_kind`: re-tag an already-OCR'd item's page kind (RECIPE / TOC / NOTES)
    /// and re-arm it for a fresh OCR pass server-side.
    public func setImportItemKind(itemId: String, kind: ImportPageKind) async throws {
        try await importRPC("import_set_item_kind", [
            "p_item_id": itemId,
            "p_kind": kind.rawValue,
        ])
    }

    /// Validated `import_merge_items`: refuses to absorb an item that is
    /// already a multi-page group. The RPC only carries each absorbed item's
    /// `storage_path` across, so absorbing `B+C` would silently drop `C` from
    /// OCR — the user must Ungroup it first.
    public func mergeImportItems(primary: ImportItem, absorbing: [ImportItem]) async throws {
        guard ImportGroupingModel.canAbsorb(absorbing) else {
            throw ImportFunctionError(
                code: "GROUPED_ITEM",
                message: "One of these pages is already grouped with other pages. Ungroup it before merging."
            )
        }
        try await mergeImportItems(primaryId: primary.id, absorbIds: absorbing.map(\.id))
    }

    /// `import_merge_items`: absorb continuation items into `primaryId` and re-OCR together.
    /// Prefer `mergeImportItems(primary:absorbing:)`, which validates that no
    /// absorbed item carries its own continuation pages.
    public func mergeImportItems(primaryId: String, absorbIds: [String]) async throws {
        guard !absorbIds.isEmpty else { return }
        try await importRPC("import_merge_items", [
            "p_primary_id": primaryId,
            "p_absorb_ids": absorbIds,
        ])
    }

    /// `import_split_item`: break a committed multi-page recipe back into standalone pages.
    public func splitImportItem(primaryId: String) async throws {
        try await importRPC("import_split_item", [
            "p_primary_id": primaryId,
        ])
    }

    // MARK: Retry / Re-OCR

    /// `import_reset_item`: force-reset an item to PENDING. `config` re-snapshots
    /// OCR settings onto the batch; `useFallback` runs it against the batch's
    /// fallback config (the per-item "retry with the model I picked" path).
    public func resetImportItem(itemId: String, config: OcrBatchConfig? = nil, useFallback: Bool = false) async throws {
        var body: [String: Any] = ["p_item_id": itemId]
        if let config, config.isConfigured { body.merge(config.resetParams()) { _, new in new } }
        if useFallback { body["p_use_fallback"] = true }
        try await importRPC("import_reset_item", body)
    }

    /// `import_set_batch_fallback`: nil provider/model clears the fallback.
    public func setBatchFallback(batchId: String, provider: String?, model: String?, endpoint: String? = nil) async throws {
        var body: [String: Any] = [
            "p_batch_id": batchId,
            "p_provider": importNullable(provider),
            "p_model": importNullable(model),
        ]
        if let endpoint { body["p_endpoint"] = endpoint }
        try await importRPC("import_set_batch_fallback", body)
    }

    /// Re-OCR one item with a specific saved model (for recitation / content-filter
    /// refusals): write it as the batch fallback, reset with `p_use_fallback`, kick.
    public func retryImportItem(itemId: String, batchId: String, with model: SavedOcrModel) async throws {
        try await setBatchFallback(batchId: batchId, provider: model.provider.rawValue, model: model.model, endpoint: model.endpoint)
        try await resetImportItem(itemId: itemId, useFallback: true)
        try? await kickOcr(batchId: batchId)
    }

    /// `import_retry_recitation_failures` → number of items reset.
    @discardableResult
    public func retryRecitationFailures(batchId: String, override model: SavedOcrModel? = nil) async throws -> Int {
        var body: [String: Any] = ["p_batch_id": batchId]
        if let model {
            body["p_fallback_provider"] = model.provider.rawValue
            body["p_fallback_model"] = model.model
            body["p_fallback_endpoint"] = model.endpoint
        }
        let parked: [ImportItem] = try await listImportRows(table: "import_items", query: [
            URLQueryItem(name: "select", value: "id"),
            URLQueryItem(name: "batch_id", value: "eq.\(batchId)"),
            URLQueryItem(name: "status", value: "eq.NEEDS_FALLBACK"),
            URLQueryItem(name: "order", value: "id.asc"),
        ])
        let n = try await importRPCCount("import_retry_recitation_failures", body)
        if !parked.isEmpty {
            try await importRPC("import_set_recitation_policy", ["p_batch_id": batchId, "p_policy": "FALLBACK"])
        }
        try? await kickOcr(batchId: batchId)
        return n + parked.count
    }

    /// `import_retry_failures` → number of OCR_FAILED items reset.
    @discardableResult
    public func retryFailures(batchId: String, config: OcrBatchConfig? = nil) async throws -> Int {
        var body: [String: Any] = ["p_batch_id": batchId]
        if let config, config.isConfigured { body.merge(config.resetParams()) { _, new in new } }
        let n = try await importRPCCount("import_retry_failures", body)
        try? await kickOcr(batchId: batchId)
        return n
    }

    // MARK: Review

    /// Record the user's review of an item. Clients may only park items in
    /// REVIEWED / DISCARDED (the worker owns every other transition), so any
    /// other status is omitted — same scrub as web `pushImportItem`.
    public func updateImportItemReview(
        itemId: String,
        status: ImportItemStatus?,
        createdRecipeIds: [String]? = nil,
        remainingDrafts: [ParsedRecipeDraft]? = nil,
        assignedCollectionId: String? = nil
    ) async throws {
        var payload: [String: Any] = [:]
        if let status, status == .reviewed || status == .discarded { payload["status"] = status.rawValue }
        if let createdRecipeIds { payload["created_recipe_ids"] = createdRecipeIds }
        if let remainingDrafts {
            let data = try JSONEncoder().encode(remainingDrafts)
            payload["parsed_drafts_json"] = try JSONSerialization.jsonObject(with: data)
        }
        if let assignedCollectionId { payload["assigned_collection_id"] = assignedCollectionId }
        guard !payload.isEmpty else { return }
        try await restUpdate(
            table: "import_items",
            filterQuery: [URLQueryItem(name: "id", value: "eq.\(itemId)")],
            jsonBody: JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        )
    }

    /// Accept draft(s) that were saved locally as `recipeIds`: append to
    /// `created_recipe_ids`, drop the promoted drafts, and mark REVIEWED once
    /// no drafts remain. Returns the post-accept row (its `updatedAt` is the
    /// revision an Undo must match).
    @discardableResult
    public func markImportItemAccepted(_ item: ImportItem, acceptedDraftIndices: Set<Int>, recipeIds: [String]) async throws -> ImportItem {
        guard item.status == .ocrDone, !acceptedDraftIndices.isEmpty,
              acceptedDraftIndices.count == recipeIds.count,
              acceptedDraftIndices.allSatisfy(item.recipeDrafts.indices.contains)
        else {
            throw ImportFunctionError(code: "INVALID_REVIEW", message: "The recipe selection does not match this import item.")
        }
        let remaining = item.recipeDrafts.enumerated().filter { !acceptedDraftIndices.contains($0.offset) }.map(\.element)
        let drafts = try JSONSerialization.jsonObject(with: JSONEncoder().encode(remaining))
        var payload: [String: Any] = [
            "parsed_drafts_json": drafts,
            "created_recipe_ids": item.createdRecipeIds + recipeIds.filter { !item.createdRecipeIds.contains($0) },
        ]
        if remaining.isEmpty { payload["status"] = ImportItemStatus.reviewed.rawValue }
        var query = [
            URLQueryItem(name: "id", value: "eq.\(item.id)"),
            URLQueryItem(name: "status", value: "eq.OCR_DONE"),
            URLQueryItem(name: "select", value: "*"),
        ]
        if let revision = item.updatedAt {
            query.append(URLQueryItem(name: "updated_at", value: "eq.\(revision)"))
        }
        let url = Self.restURL(base: config.url, path: "rest/v1/import_items", queryItems: query)
        let response = try await send(method: "PATCH", url: url, extraHeaders: ["Prefer": "return=representation"],
                                      body: JSONSerialization.data(withJSONObject: payload), requireAuth: true)
        let changed: [ImportItem] = try decodeRows(response.body)
        guard let updated = changed.first else {
            throw ImportFunctionError(code: "REVIEW_CHANGED", message: "This page changed on the server. Refresh it before reviewing again.")
        }
        return updated
    }

    /// Revision-checked PATCH on one `import_items` row: matches `id`, the
    /// expected status set and (when known) the exact `updated_at`, asks for
    /// the changed row back, and throws `REVIEW_CHANGED` when nothing matched
    /// — a `return=minimal` update would report a 0-row no-op as success.
    private func conditionalImportItemPatch(
        itemId: String, statuses: [ImportItemStatus], updatedAt: String?, payload: [String: Any]
    ) async throws -> ImportItem {
        var query = [
            URLQueryItem(name: "id", value: "eq.\(itemId)"),
            URLQueryItem(
                name: "status",
                value: statuses.count == 1
                    ? "eq.\(statuses[0].rawValue)"
                    : "in.(\(statuses.map(\.rawValue).joined(separator: ",")))"
            ),
        ]
        if let updatedAt { query.append(URLQueryItem(name: "updated_at", value: "eq.\(updatedAt)")) }
        query.append(URLQueryItem(name: "select", value: "*"))
        let url = Self.restURL(base: config.url, path: "rest/v1/import_items", queryItems: query)
        let response = try await send(
            method: "PATCH", url: url, extraHeaders: ["Prefer": "return=representation"],
            body: JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]), requireAuth: true
        )
        let changed: [ImportItem] = try decodeRows(response.body)
        guard let updated = changed.first else {
            throw ImportFunctionError(code: "REVIEW_CHANGED", message: "This page changed on the server. Refresh it and try again.")
        }
        return updated
    }

    public func discardImportItem(itemId: String) async throws {
        try await updateImportItemReview(itemId: itemId, status: .discarded)
    }

    public func setImportBatchArchived(batchId: String, archived: Bool) async throws {
        try await restUpdate(
            table: "import_batches",
            filterQuery: [URLQueryItem(name: "id", value: "eq.\(batchId)")],
            jsonBody: JSONSerialization.data(withJSONObject: ["status": archived ? "ARCHIVED" : "OPEN"])
        )
    }

    /// Delete a batch: clear its bucket objects (`clear_my_import_storage` +
    /// storage remove, as `deleteOcrStorage`), then delete the row (items and
    /// attempts cascade). Recipes already accepted from it are kept.
    public func deleteImportBatch(batchId: String) async throws {
        guard let batch = try await fetchImportBatch(id: batchId) else { return }
        let data = try await importRPCData("clear_my_import_storage", ["p_scope": "batch", "p_id": batchId])
        let references = try JSONDecoder().decode([String].self, from: data)
        // Include objects with no live row reference: worker raw output, older
        // continuation thumbs, and files left by an interrupted deletion.
        let prefix = "\(batch.ownerId)/\(batchId)"
        let objects = try await listImportObjects(prefix: prefix)
        try await removeImportPaths(Array(Set(references + objects)).sorted())
        try await restDelete(table: "import_batches", filterQuery: [URLQueryItem(name: "id", value: "eq.\(batchId)")])
    }

    private func listImportObjects(prefix: String) async throws -> [String] {
        struct Entry: Decodable { let id: String?; let name: String }
        let url = config.url.appendingPathComponent("storage/v1/object/list/\(Self.importsBucket)")
        var paths: [String] = []
        var offset = 0
        while true {
            let body = try JSONSerialization.data(withJSONObject: [
                "prefix": prefix, "offset": offset, "limit": Self.importReadPageSize,
                "sortBy": ["column": "name", "order": "asc"],
            ])
            let response = try await send(method: "POST", url: url, body: body, requireAuth: true)
            let page: [Entry] = try decodeRows(response.body)
            for entry in page {
                let path = "\(prefix)/\(entry.name)"
                if entry.id == nil {
                    paths += try await listImportObjects(prefix: path)
                } else {
                    paths.append(path)
                }
            }
            if page.count < Self.importReadPageSize { return paths }
            offset += page.count
        }
    }

    private func removeImportPaths(_ paths: [String]) async throws {
        for start in stride(from: 0, to: paths.count, by: 500) {
            try await storageRemove(bucket: Self.importsBucket, paths: Array(paths[start..<min(start + 500, paths.count)]))
        }
    }

    /// `DELETE /storage/v1/object/<bucket>` with `{ prefixes }` (supabase-js `remove`).
    public func storageRemove(bucket: String, paths: [String]) async throws {
        guard !paths.isEmpty else { return }
        let url = config.url.appendingPathComponent("storage/v1/object/\(bucket)")
        let body = try JSONSerialization.data(withJSONObject: ["prefixes": paths])
        _ = try await send(method: "DELETE", url: url, body: body, requireAuth: true)
    }

    // MARK: Single-source LLM importers

    /// `video-import`: extract recipe drafts from a recipe page / YouTube / TikTok /
    /// Instagram link. Pass `caption` on a retry after a `NEEDS_CAPTION` error.
    public func importFromLink(url: String, caption: String? = nil) async throws -> VideoImportResult {
        var body: [String: Any] = ["url": url.trimmingCharacters(in: .whitespacesAndNewlines)]
        if let caption, !caption.isEmpty { body["caption"] = caption }
        let data = try await importFunction("video-import", body)
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw ImportFunctionError(code: "UNKNOWN", message: "video-import returned an unreadable response.")
        }
        return VideoImportResult(
            platform: obj["platform"] as? String ?? VideoPlatform.website.rawValue,
            platformTitle: obj["platformTitle"] as? String ?? "Web",
            sourceUrl: obj["sourceUrl"] as? String ?? url,
            recipeDrafts: try decodeFunctionDrafts(obj["drafts"])
        )
    }

    /// `pdf-import`: OCR every rendered page of a shared PDF in one call into a
    /// single recipe. `pagesBase64` are base64 JPEGs in page order. `filename`
    /// is used locally as a title fallback (the function doesn't take it).
    public func importFromPdf(pagesBase64: [String], sourceUrl: String? = nil, filename: String? = nil) async throws -> PdfImportResult {
        let pages = pagesBase64.filter { !$0.isEmpty }
        guard !pages.isEmpty, pages.count <= 20 else {
            throw ImportFunctionError(code: "EXTRACTION_FAILED", message: "Supply between 1 and 20 PDF pages.")
        }
        guard pages.reduce(0, { $0 + $1.utf8.count }) <= 24 * 1024 * 1024 else {
            throw ImportFunctionError(code: "EXTRACTION_FAILED", message: "The PDF is too large to import in one request.")
        }
        let body: [String: Any] = [
            "pages": pages,
            "sourceUrl": importNullable(sourceUrl),
            "mimeType": "image/jpeg",
        ]
        let data = try await importFunction("pdf-import", body)
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw ImportFunctionError(code: "UNKNOWN", message: "pdf-import returned an unreadable response.")
        }
        var drafts = try decodeFunctionDrafts(obj["drafts"])
        if let filename, !drafts.isEmpty, drafts[0].draft.title == nil {
            let stem = (filename as NSString).deletingPathExtension.trimmingCharacters(in: .whitespaces)
            if !stem.isEmpty { drafts[0].draft.title = stem }
        }
        return PdfImportResult(
            sourceUrl: obj["sourceUrl"] as? String,
            platformTitle: obj["platformTitle"] as? String ?? "PDF Imports",
            recipeDrafts: drafts
        )
    }

    /// `isbn-scan`: read the ISBN off a cover / barcode photo. Returns a nil
    /// `isbn` when the function reports `NO_ISBN_FOUND`.
    public func scanIsbn(imageBase64: String, mimeType: String = "image/jpeg") async throws -> IsbnLookupResult {
        do {
            let data = try await importFunction("isbn-scan", ["imageBase64": imageBase64, "mimeType": mimeType])
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            guard let raw = obj?["isbn"] as? String, let isbn = ISBN.normalize(raw) else {
                throw ImportFunctionError(code: "SCAN_FAILED", message: "ISBN scan returned an invalid ISBN.")
            }
            return IsbnLookupResult(isbn: isbn)
        } catch let err as ImportFunctionError where err.code == "NO_ISBN_FOUND" {
            return IsbnLookupResult(isbn: nil)
        }
    }

    // MARK: Internals

    private func decodeFunctionDrafts(_ raw: Any?) throws -> [ImportRecipeDraft] {
        guard let raw, JSONSerialization.isValidJSONObject(raw) else {
            throw ImportFunctionError(code: "EXTRACTION_FAILED", message: "The importer returned no recipe drafts.")
        }
        let data = try JSONSerialization.data(withJSONObject: raw)
        let drafts = ImportRecipeDraft.decodeList(try JSONDecoder().decode(ImportJSONValue.self, from: data))
        guard !drafts.isEmpty else {
            throw ImportFunctionError(code: "EXTRACTION_FAILED", message: "The importer returned no recipe drafts.")
        }
        return drafts
    }

    private func importFunction(_ name: String, _ body: [String: Any]) async throws -> Data {
        let json = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        do {
            return try await invokeFunction(name, jsonBody: json)
        } catch {
            throw ImportFunctionError.from(error)
        }
    }

    @discardableResult
    private func importRPCData(_ name: String, _ body: [String: Any]) async throws -> Data {
        let json = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        do {
            return try await rpc(name, jsonBody: json)
        } catch {
            throw ImportFunctionError.from(error)
        }
    }

    private func importRPC(_ name: String, _ body: [String: Any]) async throws {
        _ = try await importRPCData(name, body)
    }

    private func importRPCCount(_ name: String, _ body: [String: Any]) async throws -> Int {
        let data = try await importRPCData(name, body)
        if let n = (try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])) as? Int { return n }
        return Int(String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
    }

    private func decodeRows<T: Decodable>(_ data: Data) throws -> [T] {
        do {
            return try JSONDecoder().decode([T].self, from: data)
        } catch {
            throw SupabaseError.invalidResponse("Could not decode \(T.self) rows: \(error)")
        }
    }
}

// MARK: - ToC entries, notes, batch management

/// `import_toc_entries` row (`supabase/migrations/20260522000000_imports.sql`):
/// one extracted Table-of-Contents line, written by the worker.
public struct ImportTocEntry: Sendable, Codable, Hashable, Identifiable {
    public let id: String
    public let batchId: String
    public let itemId: String
    public let ownerId: String
    public let title: String
    public let pageNumber: Int?
    public let confidence: Double

    public init(id: String, batchId: String, itemId: String, ownerId: String = "", title: String, pageNumber: Int? = nil, confidence: Double = 0) {
        self.id = id
        self.batchId = batchId
        self.itemId = itemId
        self.ownerId = ownerId
        self.title = title
        self.pageNumber = pageNumber
        self.confidence = confidence
    }

    /// The pure-domain projection `TocMatcher` works on.
    public var tocEntry: TocEntry { TocEntry(id: id, title: title, pageNumber: pageNumber) }

    enum CodingKeys: String, CodingKey {
        case id, title, confidence
        case batchId = "batch_id"
        case itemId = "item_id"
        case ownerId = "owner_id"
        case pageNumber = "page_number"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        batchId = (try? c.decode(String.self, forKey: .batchId)) ?? ""
        itemId = (try? c.decode(String.self, forKey: .itemId)) ?? ""
        ownerId = (try? c.decode(String.self, forKey: .ownerId)) ?? ""
        title = (try? c.decode(String.self, forKey: .title)) ?? ""
        pageNumber = (try? c.decodeIfPresent(Int.self, forKey: .pageNumber)) ?? nil
        confidence = (try? c.decode(Double.self, forKey: .confidence)) ?? 0
    }
}

/// Status filter chips on the batch board (native superset of web `Filter`:
/// grouping / refused split out so each recovery action has its own tab).
public enum ImportBatchFilter: String, Sendable, Hashable, CaseIterable, Identifiable {
    case all, grouping, processing, ready, refused, failed, toc, notes, done

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .all: "All"
        case .grouping: "Grouping"
        case .processing: "Processing"
        case .ready: "Ready"
        case .refused: "Refused"
        case .failed: "Failed"
        case .toc: "ToC"
        case .notes: "Notes"
        case .done: "Done"
        }
    }

    /// `refused` decides recitation refusals (it may also consult attempts).
    public func matches(_ item: ImportItem, refused: (ImportItem) -> Bool = { $0.isRecitationRefusal }) -> Bool {
        switch self {
        case .all: return item.status != .discarded
        case .grouping: return item.status == .awaitingGrouping
        case .processing: return item.status.isInFlight
        case .ready:
            // Filed notes live in the Notes tab, not the review queue (web NEEDS_REVIEW).
            return item.kind != ImportPageKind.notes.rawValue && (item.status == .ocrDone || item.status == .bakeoffReady)
        case .refused: return refused(item)
        case .failed: return item.status == .ocrFailed && !refused(item)
        case .toc: return item.kind == ImportPageKind.toc.rawValue && item.status != .discarded
        case .notes: return item.kind == ImportPageKind.notes.rawValue && item.status != .discarded
        case .done: return item.status == .reviewed
        }
    }

    /// Merge-absorbed pages are DISCARDED with their storage path folded into
    /// another item's extras — hidden from the grid and counts (web `isMergeAbsorbed`).
    public static func isMergeAbsorbed(_ item: ImportItem, absorbedPaths: Set<String>) -> Bool {
        item.status == .discarded && absorbedPaths.contains(item.storagePath)
    }
}

/// Port of `isDraftAutoAcceptable` / `autoAcceptableDraftIndices`
/// (`packages/domain/src/services/draftPromotion.ts`, `promoteDraft.ts`).
public enum ImportAutoAccept {
    public static let minIngredients = 3
    public static let minInstructions = 1

    public static func isDraftAutoAcceptable(_ draft: ParsedRecipeDraft) -> Bool {
        if draft.complete == false { return false }
        guard let title = draft.title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        if draft.ingredients.count < minIngredients { return false }
        if draft.instructions.count < minInstructions { return false }
        return draft.leftover.isEmpty
    }

    /// Indices of the drafts on `item` that clear the bar; empty when the item
    /// itself is ineligible (not OCR_DONE, a ToC/notes page, or nowhere to file).
    public static func draftIndices(_ item: ImportItem, batchTargetCollectionId: String?) -> [Int] {
        guard item.status == .ocrDone, item.kind == ImportPageKind.recipe.rawValue,
              (item.assignedCollectionId ?? batchTargetCollectionId) != nil else { return [] }
        return item.parsedDrafts.indices.filter { isDraftAutoAcceptable(item.parsedDrafts[$0]) }
    }
}

/// Scope for `clear_my_import_storage` (web `StorageDeleteScope`).
public enum ImportStorageScope: Sendable, Hashable {
    case item(String)
    case batch(String)
    case all

    var wire: (scope: String, id: String?) {
        switch self {
        case .item(let id): ("item", id)
        case .batch(let id): ("batch", id)
        case .all: ("all", nil)
        }
    }
}

extension SupabaseClient {
    /// ToC lines for a batch (optionally one item), ordered like web
    /// `listTocEntries`: page asc (missing pages last), then title.
    public func listImportTocEntries(batchId: String, itemId: String? = nil) async throws -> [ImportTocEntry] {
        var q = [
            URLQueryItem(name: "select", value: "id,batch_id,item_id,owner_id,title,page_number,confidence"),
            URLQueryItem(name: "batch_id", value: "eq.\(batchId)"),
            URLQueryItem(name: "order", value: "page_number.asc.nullslast,title.asc,id.asc"),
        ]
        if let itemId { q.append(URLQueryItem(name: "item_id", value: "eq.\(itemId)")) }
        // Paginated: a whole-batch read can exceed PostgREST's 1,000-row cap.
        return try await listImportRows(table: "import_toc_entries", query: q)
    }

    /// The note the worker auto-filed for a NOTES page (`import_complete_notes`
    /// upserts one `collection_notes` row per `import_item_id`). Nil until OCR
    /// finishes.
    public func fetchImportNote(itemId: String) async throws -> CollectionNote? {
        struct Row: Decodable {
            let id: String
            let collection_id: String?
            let owner_id: String?
            let import_item_id: String?
            let title: String?
            let body: String?
            let source_image_text: String?
            let page_numbers: [Int]?
            let sort_order: Int?
        }
        let data = try await restSelect(table: "collection_notes", queryItems: [
            URLQueryItem(name: "select", value: "id,collection_id,owner_id,import_item_id,title,body,source_image_text,page_numbers,sort_order"),
            URLQueryItem(name: "import_item_id", value: "eq.\(itemId)"),
            URLQueryItem(name: "limit", value: "1"),
        ])
        guard let row = try JSONDecoder().decode([Row].self, from: data).first else { return nil }
        return CollectionNote(
            id: row.id, collectionId: row.collection_id, ownerId: row.owner_id ?? "",
            importItemId: row.import_item_id ?? itemId, title: row.title, body: row.body ?? "",
            pageNumbers: (row.page_numbers ?? []).isEmpty ? nil : row.page_numbers,
            sourceImageText: row.source_image_text, sortOrder: row.sort_order ?? 0
        )
    }

    /// Close out a ToC / notes page: REVIEWED, remembering the chosen cookbook.
    /// Only moves the row out of a reviewable status (`OCR_DONE`, or an
    /// already-`REVIEWED` page being re-filed) at the exact revision the user
    /// was looking at, so a page that was reset to `PENDING` or re-claimed by
    /// the worker meanwhile is never forced to `REVIEWED`. Throws
    /// `REVIEW_CHANGED` when the row moved on.
    @discardableResult
    public func markImportItemReviewed(
        itemId: String, assignedCollectionId: String?,
        expectedStatus: ImportItemStatus, expectedUpdatedAt: String?
    ) async throws -> ImportItem {
        guard Self.reviewableStatuses.contains(expectedStatus) else {
            throw ImportFunctionError(code: "INVALID_REVIEW", message: "This page isn't ready for review yet.")
        }
        var payload: [String: Any] = ["status": ImportItemStatus.reviewed.rawValue]
        if let assignedCollectionId { payload["assigned_collection_id"] = assignedCollectionId }
        return try await conditionalImportItemPatch(
            itemId: itemId, statuses: [expectedStatus], updatedAt: expectedUpdatedAt, payload: payload
        )
    }

    /// Convenience over `markImportItemReviewed(itemId:…)` for a loaded row.
    @discardableResult
    public func markImportItemReviewed(_ item: ImportItem, assignedCollectionId: String?) async throws -> ImportItem {
        try await markImportItemReviewed(
            itemId: item.id, assignedCollectionId: assignedCollectionId,
            expectedStatus: item.status, expectedUpdatedAt: item.updatedAt
        )
    }

    /// Statuses a client may move to `REVIEWED`.
    public static let reviewableStatuses: Set<ImportItemStatus> = [.ocrDone, .reviewed]

    /// Inline batch rename (web `updateBatch({ name })`).
    public func renameImportBatch(batchId: String, name: String) async throws {
        try await restUpdate(
            table: "import_batches",
            filterQuery: [URLQueryItem(name: "id", value: "eq.\(batchId)")],
            jsonBody: JSONSerialization.data(withJSONObject: ["name": name.trimmingCharacters(in: .whitespacesAndNewlines)])
        )
    }

    /// Port of `deleteOcrStorage`: `clear_my_import_storage` nulls the path
    /// references server-side and returns them; then remove the bucket objects
    /// in chunks of 500. Batch metadata and accepted recipes are kept.
    /// Returns the number of objects removed.
    @discardableResult
    public func clearImportStorage(_ scope: ImportStorageScope) async throws -> Int {
        let wire = scope.wire
        var body: [String: Any] = ["p_scope": wire.scope]
        if let id = wire.id { body["p_id"] = id }
        let data = try await importRPCData("clear_my_import_storage", body)
        let paths = ((try? JSONSerialization.jsonObject(with: data)) as? [String]) ?? []
        var removed = 0
        for start in stride(from: 0, to: paths.count, by: 500) {
            let slice = Array(paths[start..<min(start + 500, paths.count)])
            do {
                try await storageRemove(bucket: Self.importsBucket, paths: slice)
            } catch {
                throw ImportFunctionError(
                    code: "STORAGE_PARTIAL",
                    message: "Cleared \(start) of \(paths.count) bucket objects, then storage delete failed: \(importErrorText(error))"
                )
            }
            removed += slice.count
        }
        return removed
    }

    /// Undo an auto-accept: put the drafts and created ids back and re-open the
    /// item for review. Requires the exact post-accept row — `acceptedStatus`
    /// and `acceptedUpdatedAt` as returned by `markImportItemAccepted` — so a
    /// later manual accept, a fresh OCR pass, or another device's change is
    /// never overwritten with the stale snapshot. Throws `REVIEW_CHANGED` when
    /// the row no longer matches; callers must run this BEFORE touching the
    /// promoted local recipes.
    @discardableResult
    public func restoreImportItemAfterUndo(
        itemId: String, drafts: [ImportRecipeDraft], createdRecipeIds: [String],
        acceptedStatus: ImportItemStatus, acceptedUpdatedAt: String?
    ) async throws -> ImportItem {
        guard acceptedStatus == .reviewed || acceptedStatus == .ocrDone else {
            throw ImportFunctionError(code: "REVIEW_CHANGED", message: "This page changed on the server. Refresh it and try again.")
        }
        let payload: [String: Any] = [
            "parsed_drafts_json": try JSONSerialization.jsonObject(with: JSONEncoder().encode(drafts)),
            "created_recipe_ids": createdRecipeIds,
            "status": ImportItemStatus.ocrDone.rawValue,
        ]
        return try await conditionalImportItemPatch(
            itemId: itemId, statuses: [acceptedStatus], updatedAt: acceptedUpdatedAt, payload: payload
        )
    }
}

private func importErrorText(_ error: Error) -> String {
    (error as? LocalizedError)?.errorDescription ?? String(describing: error)
}
