import CookYourBooksData
import CookYourBooksDomain
import CookYourBooksSync
import SwiftUI

/// The batch board: every page of one OCR batch, polled while the worker is
/// busy, with bulk "Accept All Ready", retry-failures, and the recitation /
/// content-filter retry picker (parity with web `ImportBatchPage` +
/// `RecitationBanner`).
struct ImportBatchDetailView: View {
    @Environment(AppModel.self) private var model

    let batchId: String
    @State private var batch: ImportBatch?
    @State private var items: [ImportItem] = []
    @State private var attempts: [String: [ImportItemAttempt]] = [:]
    @State private var savedModels: [SavedOcrModel] = []
    @State private var retryModelId = ""
    @State private var fallbackCollectionId = ""
    @State private var isLoading = false
    @State private var isWorking = false
    @State private var errorMessage: String?
    @State private var infoMessage: String?

    init(batchId: String, initialBatch: ImportBatch? = nil, initialMessage: String? = nil) {
        self.batchId = batchId
        _batch = State(initialValue: initialBatch)
        _infoMessage = State(initialValue: initialMessage)
    }

    var body: some View {
        List {
            headerSection
            if awaitingGroupingCount > 0 { awaitingGroupingSection }
            if recitationCount > 0 { recitationSection }
            if failedOtherCount > 0 { failuresSection }
            if readyItems.count > 0 { acceptSection }
            itemsSection
        }
        .navigationTitle(batch.flatMap { $0.name.isEmpty ? nil : $0.name } ?? "Import Batch")
        .toolbar {
            if !activeItems.isEmpty {
                ToolbarItem(placement: .automatic) {
                    NavigationLink {
                        ImportGroupingView(
                            batchId: batchId,
                            batchName: batch?.name ?? "Import Batch"
                        ) {
                            Task { await load() }
                        }
                    } label: {
                        Label("Organize", systemImage: "square.grid.2x2")
                    }
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Button { Task { await load() } } label: {
                    if isLoading { ProgressView().controlSize(.small) } else { Label("Refresh", systemImage: "arrow.clockwise") }
                }
            }
        }
        .refreshable { await load() }
        .task {
            await loadModels()
            // Poll every 3s while the worker owns any item; slow to 20s once idle.
            while !Task.isCancelled {
                if !isWorking { await load() }
                try? await Task.sleep(for: .seconds(inFlightCount > 0 ? 3 : 20))
            }
        }
    }

    // MARK: Sections

    private var headerSection: some View {
        Section {
            HStack(spacing: 6) {
                if awaitingGroupingCount > 0 { ImportStatusBadge(text: "\(awaitingGroupingCount) to organize", color: .purple) }
                if inFlightCount > 0 { ImportStatusBadge(text: "\(inFlightCount) processing", color: .blue, spinning: true) }
                if readyItems.count > 0 { ImportStatusBadge(text: "\(readyItems.count) ready", color: .green) }
                if recitationCount > 0 { ImportStatusBadge(text: "\(recitationCount) refused", color: .orange) }
                if failedOtherCount > 0 { ImportStatusBadge(text: "\(failedOtherCount) failed", color: .red) }
                if doneCount > 0 { ImportStatusBadge(text: "\(doneCount) done", color: .gray) }
            }
            if let batch {
                LabeledContent("Cookbook", value: collectionTitle(batch.targetCollectionId) ?? "Not set")
                LabeledContent("Model", value: batch.defaultModel.isEmpty ? batch.defaultProvider : batch.defaultModel)
            }
            if let infoMessage { Label(infoMessage, systemImage: "info.circle").font(.footnote) }
            if let errorMessage { Label(errorMessage, systemImage: "exclamationmark.triangle").foregroundStyle(.red).font(.footnote) }
            if !activeItems.isEmpty && awaitingGroupingCount == 0 {
                NavigationLink {
                    ImportGroupingView(
                        batchId: batchId,
                        batchName: batch?.name ?? "Import Batch"
                    ) {
                        Task { await load() }
                    }
                } label: {
                    Label("Organize / Re-group Pages", systemImage: "square.grid.2x2")
                }
            }
            if inFlightCount > 0 {
                Button("Process Now") { kick() }
                    .disabled(isWorking)
            }
        }
    }

    private var awaitingGroupingSection: some View {
        Section {
            Text("\(awaitingGroupingCount) page\(awaitingGroupingCount == 1 ? "" : "s") waiting to be grouped into recipes before OCR starts.")
                .font(.footnote)
            NavigationLink {
                ImportGroupingView(
                    batchId: batchId,
                    batchName: batch?.name ?? "Import Batch"
                ) {
                    Task { await load() }
                }
            } label: {
                Label("Organize Pages & Start OCR", systemImage: "square.grid.2x2")
                    .font(.body.weight(.semibold))
            }
        } header: {
            Text("Needs Grouping")
        }
    }

    private var recitationSection: some View {
        Section {
            Text("\(recitationCount) page\(recitationCount == 1 ? "" : "s") hit a recitation / content-filter refusal. Retry with a different model:")
                .font(.footnote)
            ImportRetryModelPicker(models: savedModels, selection: $retryModelId)
            Button {
                retryRecitation()
            } label: {
                Label("Retry Refused Pages", systemImage: "arrow.uturn.forward")
            }
            .disabled(isWorking || (retryModelId.isEmpty && !(batch?.hasFallback ?? false)))
        } header: {
            Text("Model Refusals")
        } footer: {
            if savedModels.isEmpty {
                Text("Add models under Settings → Saved models (on the web) to pick one here. Without a pick, the batch's fallback model is used.")
            }
        }
    }

    private var failuresSection: some View {
        Section("Failures") {
            Text("\(failedOtherCount) page\(failedOtherCount == 1 ? "" : "s") failed to OCR.").font(.footnote)
            Button {
                retryFailures()
            } label: {
                Label("Re-OCR All Failures", systemImage: "arrow.clockwise")
            }
            .disabled(isWorking)
        }
    }

    private var acceptSection: some View {
        Section {
            if needsFallbackCollection {
                ImportCollectionPicker(selection: $fallbackCollectionId)
            }
            Button {
                acceptAllReady()
            } label: {
                Label("Accept All Ready (\(readyDraftCount) recipe\(readyDraftCount == 1 ? "" : "s"))", systemImage: "checkmark.circle")
            }
            .disabled(isWorking || (needsFallbackCollection && fallbackCollectionId.isEmpty))
        } footer: {
            Text("Saves every extracted recipe to its cookbook. Open a page to edit before accepting.")
        }
    }

    private var itemsSection: some View {
        Section("Pages") {
            ForEach(items.filter { $0.status != .discarded }) { item in
                NavigationLink {
                    ImportItemReviewView(
                        item: item,
                        batch: batch,
                        savedModels: savedModels,
                        attempts: attempts[item.id] ?? []
                    ) {
                        Task { await load() }
                    }
                } label: {
                    ImportItemRow(item: item, attempts: attempts[item.id] ?? [])
                }
            }
            let discarded = items.filter { $0.status == .discarded }.count
            if discarded > 0 {
                Text("\(discarded) discarded page\(discarded == 1 ? "" : "s") hidden").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    // MARK: Derived

    private var activeItems: [ImportItem] { items.filter { $0.status != .discarded } }
    private var awaitingGroupingCount: Int { items.filter { $0.status == .awaitingGrouping }.count }
    private var inFlightCount: Int { items.filter { $0.status.isInFlight }.count }
    private var readyItems: [ImportItem] { items.filter { $0.isReadyForReview && $0.kind == ImportPageKind.recipe.rawValue } }
    private var readyDraftCount: Int { readyItems.reduce(0) { $0 + $1.parsedDrafts.count } }
    private var recitationCount: Int { items.filter(isRefused).count }

    private func isRefused(_ item: ImportItem) -> Bool {
        item.isRecitationRefusal || (item.status == .ocrFailed && attempts[item.id]?.last?.isRecitation == true)
    }
    private var failedOtherCount: Int { items.filter { $0.status == .ocrFailed && !isRefused($0) }.count }
    private var doneCount: Int { items.filter { $0.status == .reviewed }.count }

    private var needsFallbackCollection: Bool {
        readyItems.contains { targetCollection(for: $0) == nil }
    }

    private func targetCollection(for item: ImportItem) -> String? {
        ImportSaver.destination(for: item, batch: batch, model: model)
    }

    private func collectionTitle(_ id: String?) -> String? {
        guard let id else { return nil }
        return model.collectionSummaries.first { $0.id == id }?.title
    }

    // MARK: Actions

    private func load() async {
        guard model.canUseCloudImport, !isLoading, !Task.isCancelled else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            let client = model.supabaseClient
            async let b = client.fetchImportBatch(id: batchId)
            async let its = client.listImportItems(batchId: batchId)
            let (fetchedBatch, fetchedItems) = try await (b, its)
            let failedIds = fetchedItems.filter { $0.status == .ocrFailed || $0.status == .needsFallback }.map(\.id)
            let list = (try? await client.listImportItemAttempts(itemIds: failedIds)) ?? []
            try Task.checkCancellation()
            batch = fetchedBatch
            items = fetchedItems
            attempts = Dictionary(grouping: list, by: \.itemId)

            errorMessage = nil
        } catch {
            if !Task.isCancelled { errorMessage = importErrorMessage(error) }
        }
    }

    private func loadModels() async {
        guard model.canUseCloudImport else { return }
        savedModels = (try? await model.supabaseClient.listSavedOcrModels()) ?? []
    }

    private func kick() {
        runWork {
            try await model.supabaseClient.kickOcr(batchId: batchId)
            infoMessage = "Worker nudged."
        }
    }

    private func retryRecitation() {
        let pick = savedModels.first { $0.id == retryModelId }
        runWork {
            let n = try await model.supabaseClient.retryRecitationFailures(batchId: batchId, override: pick)
            infoMessage = "Retrying \(n) page\(n == 1 ? "" : "s")\(pick.map { " with \($0.displayName)" } ?? "")."
        }
    }

    private func retryFailures() {
        runWork {
            let cfg = try? await model.supabaseClient.getEffectiveOcrConfig()
            let n = try await model.supabaseClient.retryFailures(batchId: batchId, config: cfg)
            infoMessage = "Re-OCR queued for \(n) page\(n == 1 ? "" : "s")."
        }
    }

    private func acceptAllReady() {
        let ready = readyItems
        runWork {
            var promoted: [(item: ImportItem, recipeIds: [String])] = []
            for item in ready {
                guard let collectionId = targetCollection(for: item) ?? (fallbackCollectionId.isEmpty ? nil : fallbackCollectionId) else { continue }
                let ids = try item.recipeDrafts.indices.map {
                    try ImportSaver.promote(item, index: $0, model: model, collectionId: collectionId)
                }
                promoted.append((item, ids))
            }
            guard !promoted.isEmpty else { return }
            try await ImportSaver.syncBeforeReview(model: model)
            var saved = 0
            for entry in promoted {
                try await model.supabaseClient.markImportItemAccepted(
                    entry.item, acceptedDraftIndices: Set(entry.item.recipeDrafts.indices), recipeIds: entry.recipeIds
                )
                saved += entry.recipeIds.count
            }
            infoMessage = "Accepted \(saved) recipe\(saved == 1 ? "" : "s")."
        }
    }

    private func runWork(_ op: @escaping @MainActor () async throws -> Void) {
        guard !isWorking else { return }
        isWorking = true
        errorMessage = nil
        Task {
            defer { isWorking = false }
            do {
                try await op()
                await load()
            } catch {
                errorMessage = importErrorMessage(error)
            }
        }
    }
}

struct ImportItemRow: View {
    let item: ImportItem
    let attempts: [ImportItemAttempt]

    var body: some View {
        HStack(spacing: 12) {
            ImportStorageThumbnail(path: item.thumbPath ?? item.storagePath)
                .frame(width: 44, height: 58)
                .clipShape(RoundedRectangle(cornerRadius: 4))
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text("Page \(item.pageIndex + 1)").font(.subheadline.weight(.medium))
                    if item.pageCount > 1 { Text("+\(item.pageCount - 1)").font(.caption).foregroundStyle(.secondary) }
                    if item.kind != ImportPageKind.recipe.rawValue {
                        Text(item.kind == ImportPageKind.toc.rawValue ? "ToC" : "Notes").font(.caption).foregroundStyle(.secondary)
                    }
                }
                if let first = item.parsedDrafts.first {
                    Text(first.title ?? "Untitled recipe").font(.caption).lineLimit(1)
                    if item.parsedDrafts.count > 1 {
                        Text("+\(item.parsedDrafts.count - 1) more").font(.caption2).foregroundStyle(.secondary)
                    }
                } else if let reason = ImportFailureReason.describe(item: item, attempts: attempts) {
                    Text(reason).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            Spacer()
            ImportItemStatusBadge(item: item)
        }
    }
}

struct ImportItemStatusBadge: View {
    let item: ImportItem

    var body: some View {
        switch item.status {
        case .pending, .bakeoffPending, .awaitingGrouping: ImportStatusBadge(text: item.status.label, color: .gray)
        case .claimed: ImportStatusBadge(text: item.status.label, color: .blue, spinning: true)
        case .ocrDone, .bakeoffReady: ImportStatusBadge(text: item.status.label, color: .green)
        case .needsFallback: ImportStatusBadge(text: "Refused", color: .orange)
        case .ocrFailed: ImportStatusBadge(text: item.isRecitationRefusal ? "Refused" : "Failed", color: item.isRecitationRefusal ? .orange : .red)
        case .reviewed: ImportStatusBadge(text: item.status.label, color: .secondary)
        case .discarded: ImportStatusBadge(text: item.status.label, color: .secondary)
        }
    }
}

/// Picker over the user's `user_ocr_models` for a retry.
struct ImportRetryModelPicker: View {
    let models: [SavedOcrModel]
    @Binding var selection: String
    var defaultLabel = "Batch fallback"

    var body: some View {
        if !models.isEmpty {
            Picker("Model", selection: $selection) {
                Text(defaultLabel).tag("")
                ForEach(models) { m in Text(m.displayName).tag(m.id) }
            }
        }
    }
}

/// Plain-language failure reasons from `last_error` + the latest attempt's `error_kind`.
enum ImportFailureReason {
    static func describe(item: ImportItem, attempts: [ImportItemAttempt]) -> String? {
        let last = attempts.max { $0.attemptNo < $1.attemptNo }
        if item.isRecitationRefusal || last?.isRecitation == true {
            return "The model refused (recitation / content filter). Try another model."
        }
        switch last?.errorKind {
        case "RATE_LIMIT": return "Rate limited by the provider — retry in a minute."
        case "AUTH": return "The API key was rejected. Check it in Settings → OCR."
        case "NETWORK", "TIMEOUT": return "The provider timed out. Retry."
        case "PARSE": return "The model's answer couldn't be parsed. Retry or pick another model."
        default: break
        }
        if let err = item.lastError ?? last?.errorMessage, !err.isEmpty { return err }
        return item.status == .ocrFailed ? "OCR failed." : nil
    }
}
