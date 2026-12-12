import CookYourBooksDomain
import Foundation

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

public enum OcrProvider: String, Sendable, Codable, Hashable, CaseIterable {
    case gemini
    case openaiCompatible = "openai-compatible"

    public var label: String {
        switch self {
        case .gemini: "Gemini"
        case .openaiCompatible: "OpenAI-compatible"
        }
    }
}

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
    public let parsedDrafts: [ParsedRecipeDraft]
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
        updatedAt: String? = nil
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
        self.parsedDrafts = parsedDrafts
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
        if status == .needsFallback || needsFallback { return true }
        guard status == .ocrFailed, let lastError else { return false }
        let upper = lastError.uppercased()
        return upper.contains("RECITATION") || upper.contains("CONTENT_FILTER") || upper.contains("CONTENT FILTER")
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
        isToc = (try? c.decode(Bool.self, forKey: .isToc)) ?? false
        kind = (try? c.decode(String.self, forKey: .kind)) ?? (isToc ? "TOC" : "RECIPE")
        status = ImportItemStatus(wire: try? c.decode(String.self, forKey: .status))
        attempts = (try? c.decode(Int.self, forKey: .attempts)) ?? 0
        lastError = try? c.decodeIfPresent(String.self, forKey: .lastError)
        if let raw = try? c.decodeIfPresent(ImportJSONValue.self, forKey: .parsedDrafts) {
            parsedDrafts = ImportDraftDecoder.decodeDrafts(raw.foundationValue)
        } else {
            parsedDrafts = []
        }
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
        try c.encode(parsedDrafts, forKey: .parsedDrafts)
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

/// One row of `user_ocr_models` — the retry picker's dropdown.
public struct SavedOcrModel: Sendable, Codable, Hashable, Identifiable {
    public let id: String
    public let provider: String
    /// Named endpoint slug; `default` = the provider's primary key.
    public let endpoint: String
    public let model: String
    public let label: String?
    public let sortIndex: Int

    public init(id: String, provider: String, endpoint: String = "default", model: String, label: String? = nil, sortIndex: Int = 0) {
        self.id = id
        self.provider = provider
        self.endpoint = endpoint
        self.model = model
        self.label = label
        self.sortIndex = sortIndex
    }

    /// Mirrors `formatSavedModel` (`apps/web/src/import/savedModelFormat.ts`).
    public var displayName: String {
        if let label, !label.trimmingCharacters(in: .whitespaces).isEmpty { return label }
        let providerLabel = OcrProvider(rawValue: provider)?.label ?? provider
        let where_ = endpoint == "default" ? providerLabel : "\(providerLabel) · \(endpoint)"
        return "\(model) (\(where_))"
    }

    enum CodingKeys: String, CodingKey {
        case id, provider, endpoint, model, label
        case sortIndex = "sort_index"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        provider = (try? c.decode(String.self, forKey: .provider)) ?? "gemini"
        endpoint = (try? c.decode(String.self, forKey: .endpoint)) ?? "default"
        model = (try? c.decode(String.self, forKey: .model)) ?? ""
        label = try? c.decodeIfPresent(String.self, forKey: .label)
        sortIndex = (try? c.decode(Int.self, forKey: .sortIndex)) ?? 0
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

    public init(
        provider: String = OcrProvider.gemini.rawValue, model: String = "", endpoint: String? = nil,
        prompt: String? = nil, fallbackProvider: String? = nil, fallbackModel: String? = nil,
        fallbackEndpoint: String? = nil, keyOwnerId: String? = nil, source: Source = .own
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
    }

    /// The `p_*` override params shared by `import_reset_item` / `import_retry_failures`.
    func resetParams() -> [String: Any] {
        var p: [String: Any] = ["p_provider": provider, "p_model": model]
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
    public var kick: Bool

    public init(
        ownerId: String, name: String, targetCollectionId: String?, config: OcrBatchConfig,
        sourceKind: ImportSourceKind = .images, pages: [ImportPageUpload], kick: Bool = true
    ) {
        self.ownerId = ownerId
        self.name = name
        self.targetCollectionId = targetCollectionId
        self.config = config
        self.sourceKind = sourceKind
        self.pages = pages
        self.kick = kick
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

// MARK: - Edge function results

public enum VideoPlatform: String, Sendable, Codable, Hashable {
    case youtube, tiktok, instagram, website
}

public struct VideoImportResult: Sendable, Codable, Hashable, Identifiable {
    public let platform: String
    /// Display title for the per-platform collection ("YouTube", or the site's name).
    public let platformTitle: String
    public let sourceUrl: String
    public let drafts: [ParsedRecipeDraft]

    public var id: String { sourceUrl }
    public var platformKind: VideoPlatform { VideoPlatform(rawValue: platform) ?? .website }

    public init(platform: String, platformTitle: String, sourceUrl: String, drafts: [ParsedRecipeDraft]) {
        self.platform = platform
        self.platformTitle = platformTitle
        self.sourceUrl = sourceUrl
        self.drafts = drafts
    }
}

public struct PdfImportResult: Sendable, Codable, Hashable, Identifiable {
    public let sourceUrl: String?
    public let platformTitle: String
    public let drafts: [ParsedRecipeDraft]

    public var id: String { sourceUrl ?? platformTitle }

    public init(sourceUrl: String?, platformTitle: String, drafts: [ParsedRecipeDraft]) {
        self.sourceUrl = sourceUrl
        self.platformTitle = platformTitle
        self.drafts = drafts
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

    public init(code: String, message: String, platform: String? = nil, statusCode: Int = 0) {
        self.code = code
        self.message = message
        self.platform = platform
        self.statusCode = statusCode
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
        return ImportFunctionError(code: code, message: message, platform: obj?["platform"] as? String, statusCode: status)
    }
}

// MARK: - Draft decoding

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
            servings = Servings(uncheckedAmount: amount, description: s["description"] as? String, amountMax: number(s["amountMax"]))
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
        let pageNumbers = (obj["pageNumbers"] as? [Any])?.compactMap { number($0).map { Int($0) } }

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
        if let d = v as? Double { return d }
        if let i = v as? Int { return Double(i) }
        if let n = v as? NSNumber { return n.doubleValue }
        if let s = v as? String { return Double(s.trimmingCharacters(in: .whitespaces)) }
        return nil
    }
}

/// Minimal JSON tree so `Decodable` rows can carry an arbitrary JSONB column.
private enum ImportJSONValue: Decodable {
    case null, bool(Bool), number(Double), string(String), array([ImportJSONValue]), object([String: ImportJSONValue])

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let n = try? c.decode(Double.self) { self = .number(n) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([ImportJSONValue].self) { self = .array(a) }
        else { self = .object(try c.decode([String: ImportJSONValue].self)) }
    }

    var foundationValue: Any {
        switch self {
        case .null: NSNull()
        case .bool(let b): b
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
        guard !lines.isEmpty else { return nil }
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
        URL(string: "https://openlibrary.org/api/books?bibkeys=ISBN:\(isbn)&format=json&jscmd=data")!
    }

    public static func coverURL(isbn: String) -> URL {
        URL(string: "https://covers.openlibrary.org/b/isbn/\(isbn)-L.jpg?default=false")!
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
    static let importItemPushChunk = 100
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
        let owner = input.ownerId
        let pageIds = input.pages.map { _ in makeId() }
        let plan = ImportPagePlanner.plan(input.pages)

        // 1. Upload every page + thumb (leaders and continuations) with bounded concurrency.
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
                    try await self.storageUpload(
                        bucket: Self.importsBucket,
                        path: Self.importThumbPath(ownerId: owner, batchId: batchId, itemId: id),
                        data: page.thumbJpeg,
                        contentType: "image/jpeg"
                    )
                }
            }
            for _ in 0..<min(Self.importUploadConcurrency, total) { addNext() }
            while try await group.next() != nil {
                completed += 1
                onProgress?(ImportUploadProgress(phase: .uploading, done: completed, total: total))
                addNext()
            }
        }

        // 2. Batch row (same shape as web `pushImportBatchInsert`).
        onProgress?(ImportUploadProgress(phase: .finalizing, done: 0, total: 1))
        let cfg = input.config
        let prompt = cfg.prompt?.trimmingCharacters(in: .whitespacesAndNewlines)
        let batchRow: [String: Any] = [
            "id": batchId,
            "owner_id": owner,
            "name": input.name,
            "batch_kind": "STANDARD",
            "source_kind": input.sourceKind.rawValue,
            "target_collection_id": importNullable(input.targetCollectionId),
            "default_model": cfg.model,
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
        try await restUpsert(
            table: "import_batches",
            jsonBody: JSONSerialization.data(withJSONObject: batchRow, options: [.sortedKeys]),
            onConflict: "id"
        )

        // 3. Item rows (same shape as web `buildImportItemInsertPayload`).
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
                "status": ImportItemStatus.pending.rawValue,
                "extra_storage_paths": entry.extraIndices.map {
                    Self.importPagePath(ownerId: owner, batchId: batchId, itemId: pageIds[$0])
                },
            ]
        }
        var offset = 0
        while offset < itemRows.count {
            let slice = Array(itemRows[offset..<min(offset + Self.importItemPushChunk, itemRows.count)])
            try await restUpsert(
                table: "import_items",
                jsonBody: JSONSerialization.data(withJSONObject: slice, options: [.sortedKeys]),
                onConflict: "id"
            )
            offset += Self.importItemPushChunk
        }

        // 4. Nudge the worker (best-effort; pg_cron's tick picks the batch up otherwise).
        var kickError: String?
        if input.kick {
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
            URLQueryItem(name: "order", value: "created_at.desc"),
            URLQueryItem(name: "limit", value: String(limit)),
        ]
        if !includeArchived { q.append(URLQueryItem(name: "status", value: "eq.OPEN")) }
        return try await decodeRows(restSelect(table: "import_batches", queryItems: q))
    }

    public func fetchImportBatch(id: String) async throws -> ImportBatch? {
        let rows: [ImportBatch] = try await decodeRows(restSelect(table: "import_batches", queryItems: [
            URLQueryItem(name: "select", value: "*"),
            URLQueryItem(name: "id", value: "eq.\(id)"),
        ]))
        return rows.first
    }

    public func listImportItems(batchId: String) async throws -> [ImportItem] {
        try await decodeRows(restSelect(table: "import_items", queryItems: [
            URLQueryItem(name: "select", value: "*"),
            URLQueryItem(name: "batch_id", value: "eq.\(batchId)"),
            URLQueryItem(name: "order", value: "page_index.asc"),
        ]))
    }

    /// Items across many batches (for per-batch status counts on the list screen).
    public func listImportItems(batchIds: [String]) async throws -> [ImportItem] {
        guard !batchIds.isEmpty else { return [] }
        return try await decodeRows(restSelect(table: "import_items", queryItems: [
            URLQueryItem(name: "select", value: "id,batch_id,status,needs_fallback,last_error,page_index"),
            URLQueryItem(name: "batch_id", value: "in.(\(batchIds.joined(separator: ",")))"),
        ]))
    }

    public func fetchImportItem(id: String) async throws -> ImportItem? {
        let rows: [ImportItem] = try await decodeRows(restSelect(table: "import_items", queryItems: [
            URLQueryItem(name: "select", value: "*"),
            URLQueryItem(name: "id", value: "eq.\(id)"),
        ]))
        return rows.first
    }

    public func listImportItemAttempts(itemIds: [String]) async throws -> [ImportItemAttempt] {
        guard !itemIds.isEmpty else { return [] }
        return try await decodeRows(restSelect(table: "import_item_attempts", queryItems: [
            URLQueryItem(name: "select", value: "*"),
            URLQueryItem(name: "item_id", value: "in.(\(itemIds.joined(separator: ",")))"),
            URLQueryItem(name: "order", value: "attempt_no.asc"),
        ]))
    }

    public func listSavedOcrModels() async throws -> [SavedOcrModel] {
        try await decodeRows(restSelect(table: "user_ocr_models", queryItems: [
            URLQueryItem(name: "select", value: "id,provider,endpoint,model,label,sort_index"),
            URLQueryItem(name: "order", value: "sort_index.asc,created_at.asc"),
        ]))
    }

    /// Port of web `getEffectiveOcrConfig`: own prefs (with a matching key) win,
    /// then the household's shared config, then own prefs / any key. Nil means
    /// nothing is configured (show onboarding). `fallback` is the device-local
    /// "Fallback model" setting (web keeps it in localStorage).
    public func getEffectiveOcrConfig(fallback: SavedOcrModel? = nil) async throws -> OcrBatchConfig? {
        async let prefsData = try? restSelect(table: "user_ocr_prefs", queryItems: [
            URLQueryItem(name: "select", value: "provider,model,prompt,updated_at"),
        ])
        async let keysData = try? restSelect(table: "user_ocr_keys", queryItems: [
            URLQueryItem(name: "select", value: "provider,endpoint,key_fingerprint,base_url,rotated_at"),
        ])
        let prefs = (await prefsData).flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [[String: Any]] }?.first
        let keys = (await keysData).flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [[String: Any]] } ?? []

        func own(provider: String, model: String, prompt: String?) -> OcrBatchConfig {
            OcrBatchConfig(
                provider: provider, model: model, endpoint: nil, prompt: prompt,
                fallbackProvider: fallback?.provider, fallbackModel: fallback?.model,
                fallbackEndpoint: fallback.flatMap { $0.endpoint == "default" ? nil : $0.endpoint },
                keyOwnerId: nil, source: .own
            )
        }
        if let prefs, let provider = prefs["provider"] as? String,
           keys.contains(where: { ($0["provider"] as? String) == provider }) {
            return own(provider: provider, model: prefs["model"] as? String ?? "", prompt: prefs["prompt"] as? String)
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
                source: .household
            )
        }
        if let prefs, let provider = prefs["provider"] as? String {
            return own(provider: provider, model: prefs["model"] as? String ?? "", prompt: prefs["prompt"] as? String)
        }
        if let first = keys.first {
            let provider = (first["provider"] as? String) == OcrProvider.openaiCompatible.rawValue
                ? OcrProvider.openaiCompatible.rawValue : OcrProvider.gemini.rawValue
            return own(provider: provider, model: "", prompt: nil)
        }
        return nil
    }

    /// Short-lived signed URL for a page/thumb image in the private `imports` bucket.
    public func importImageURL(path: String, expiresIn: Int = 3600) async throws -> URL {
        try await storageSignedURL(bucket: Self.importsBucket, path: path, expiresIn: expiresIn)
    }

    // MARK: Retry / Re-OCR

    /// `import_reset_item`: force-reset an item to PENDING. `config` re-snapshots
    /// OCR settings onto the batch; `useFallback` runs it against the batch's
    /// fallback config (the per-item "retry with the model I picked" path).
    public func resetImportItem(itemId: String, config: OcrBatchConfig? = nil, useFallback: Bool = false) async throws {
        var body: [String: Any] = ["p_item_id": itemId]
        if let config { body.merge(config.resetParams()) { _, new in new } }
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
        try await setBatchFallback(batchId: batchId, provider: model.provider, model: model.model, endpoint: model.endpoint)
        try await resetImportItem(itemId: itemId, useFallback: true)
        try? await kickOcr(batchId: batchId)
    }

    /// `import_retry_recitation_failures` → number of items reset.
    @discardableResult
    public func retryRecitationFailures(batchId: String, override model: SavedOcrModel? = nil) async throws -> Int {
        var body: [String: Any] = ["p_batch_id": batchId]
        if let model {
            body["p_fallback_provider"] = model.provider
            body["p_fallback_model"] = model.model
            body["p_fallback_endpoint"] = model.endpoint
        }
        let n = try await importRPCCount("import_retry_recitation_failures", body)
        try? await kickOcr(batchId: batchId)
        return n
    }

    /// `import_retry_failures` → number of OCR_FAILED items reset.
    @discardableResult
    public func retryFailures(batchId: String, config: OcrBatchConfig? = nil) async throws -> Int {
        var body: [String: Any] = ["p_batch_id": batchId]
        if let config { body.merge(config.resetParams()) { _, new in new } }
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
    /// no drafts remain.
    public func markImportItemAccepted(_ item: ImportItem, acceptedDraftIndices: Set<Int>, recipeIds: [String]) async throws {
        let remaining = item.parsedDrafts.enumerated().filter { !acceptedDraftIndices.contains($0.offset) }.map(\.element)
        try await updateImportItemReview(
            itemId: item.id,
            status: remaining.isEmpty ? .reviewed : nil,
            createdRecipeIds: item.createdRecipeIds + recipeIds,
            remainingDrafts: remaining
        )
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
        let data = try await importRPCData("clear_my_import_storage", ["p_scope": "batch", "p_id": batchId])
        let paths = ((try? JSONSerialization.jsonObject(with: data)) as? [Any])?.compactMap { $0 as? String } ?? []
        var offset = 0
        while offset < paths.count {
            let slice = Array(paths[offset..<min(offset + 500, paths.count)])
            try? await storageRemove(bucket: Self.importsBucket, paths: slice)
            offset += 500
        }
        try await restDelete(table: "import_batches", filterQuery: [URLQueryItem(name: "id", value: "eq.\(batchId)")])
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
            drafts: ImportDraftDecoder.decodeDrafts(obj["drafts"])
        )
    }

    /// `pdf-import`: OCR every rendered page of a shared PDF in one call into a
    /// single recipe. `pagesBase64` are base64 JPEGs in page order. `filename`
    /// is used locally as a title fallback (the function doesn't take it).
    public func importFromPdf(pagesBase64: [String], sourceUrl: String? = nil, filename: String? = nil) async throws -> PdfImportResult {
        let body: [String: Any] = [
            "pages": pagesBase64,
            "sourceUrl": importNullable(sourceUrl),
            "mimeType": "image/jpeg",
        ]
        let data = try await importFunction("pdf-import", body)
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw ImportFunctionError(code: "UNKNOWN", message: "pdf-import returned an unreadable response.")
        }
        var drafts = ImportDraftDecoder.decodeDrafts(obj["drafts"])
        if let filename, !drafts.isEmpty, drafts[0].title == nil {
            let stem = (filename as NSString).deletingPathExtension.trimmingCharacters(in: .whitespaces)
            if !stem.isEmpty { drafts[0].title = stem }
        }
        return PdfImportResult(
            sourceUrl: obj["sourceUrl"] as? String,
            platformTitle: obj["platformTitle"] as? String ?? "PDF Imports",
            drafts: drafts
        )
    }

    /// `isbn-scan`: read the ISBN off a cover / barcode photo. Returns a nil
    /// `isbn` when the function reports `NO_ISBN_FOUND`.
    public func scanIsbn(imageBase64: String, mimeType: String = "image/jpeg") async throws -> IsbnLookupResult {
        do {
            let data = try await importFunction("isbn-scan", ["imageBase64": imageBase64, "mimeType": mimeType])
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let raw = obj?["isbn"] as? String
            return IsbnLookupResult(isbn: raw.map { ISBN.normalize($0) ?? $0 })
        } catch let err as ImportFunctionError where err.code == "NO_ISBN_FOUND" {
            return IsbnLookupResult(isbn: nil)
        }
    }

    // MARK: Internals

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
