import CookYourBooksData
import CookYourBooksDomain
import CookYourBooksSync
import SwiftUI

/// The batch board: every page of one OCR batch, polled while the worker is
/// busy — parity with web `ImportBatchPage` + `RecitationBanner`: status filter
/// chips, multi-select discard / merge, inline rename, the batch fallback
/// model, bulk "Accept All Ready", one-tap auto-accept of clean drafts with
/// Undo, retry-failures, the recitation retry picker, and clearing the
/// batch's uploaded images.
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

    // Board tools
    @State private var filter: ImportBatchFilter = .all
    @State private var selecting = false
    @State private var selected: Set<String> = []
    @State private var nameDraft = ""
    @State private var editingName = false
    @State private var showFallbackSheet = false
    @State private var confirmMerge = false
    @State private var confirmDiscard = false
    @State private var confirmClearStorage = false
    @State private var autoAccepted: [AutoAcceptedEntry] = []

    /// One item's auto-accept, retained so Undo can fully reverse it.
    struct AutoAcceptedEntry {
        let itemId: String
        let outcomes: [ImportSaver.PromoteOutcome]
        let prevDrafts: [ImportRecipeDraft]
        let prevCreatedRecipeIds: [String]
    }

    init(batchId: String, initialBatch: ImportBatch? = nil, initialMessage: String? = nil) {
        self.batchId = batchId
        _batch = State(initialValue: initialBatch)
        _infoMessage = State(initialValue: initialMessage)
    }

    var body: some View {
        List {
            if autoAcceptedRecipeCount > 0 { undoSection }
            headerSection
            if awaitingGroupingCount > 0 { awaitingGroupingSection }
            if recitationCount > 0 { recitationSection }
            if failedOtherCount > 0 { failuresSection }
            if readyItems.count > 0 { acceptSection }
            filterSection
            if selecting { selectionSection }
            itemsSection
            storageSection
        }
        .navigationTitle(batch.flatMap { $0.name.isEmpty ? nil : $0.name } ?? "Import Batch")
        .toolbar {
            if !activeItems.isEmpty {
                ToolbarItem(placement: .automatic) {
                    Button(selecting ? "Done" : "Select") {
                        selecting.toggle()
                        if !selecting { selected = [] }
                    }
                }
            }
            if !activeItems.isEmpty && !selecting {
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
        .sheet(isPresented: $showFallbackSheet) {
            if let batch {
                BatchFallbackSheet(batch: batch, savedModels: savedModels) { message in
                    infoMessage = message
                    Task { await load() }
                }
            }
        }
        .confirmationDialog(mergeConfirmTitle, isPresented: $confirmMerge, titleVisibility: .visible) {
            Button("Merge & Re-OCR") { mergeSelected() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Combines the selected scans into one item and re-runs OCR with all images at once. Useful when a recipe spans a page break.")
        }
        .confirmationDialog("Discard \(selected.count) page\(selected.count == 1 ? "" : "s")?", isPresented: $confirmDiscard, titleVisibility: .visible) {
            Button("Discard", role: .destructive) { discardSelected() }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Delete this batch's uploaded images?", isPresented: $confirmClearStorage, titleVisibility: .visible) {
            Button("Delete Images", role: .destructive) { clearStorage() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Removes the page photos from the server. The batch and every recipe you've already accepted are kept; pages can no longer be re-OCR'd.")
        }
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

    private var undoSection: some View {
        Section {
            Label("\(autoAcceptedRecipeCount) recipe\(autoAcceptedRecipeCount == 1 ? "" : "s") auto-accepted", systemImage: "checkmark.seal.fill")
                .foregroundStyle(Color.green)
            Text("Clean pages were saved for you — only pages that need a look stay in Ready.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            HStack {
                Button("Undo") { undoAutoAccepts() }
                    .buttonStyle(.borderless)
                    .disabled(isWorking)
                Spacer()
                Button("Dismiss") { autoAccepted = [] }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var headerSection: some View {
        Section {
            HStack(spacing: 8) {
                if editingName {
                    TextField("Batch name", text: $nameDraft)
                        .onSubmit(saveName)
                        .submitLabel(.done)
                    Button("Save", action: saveName).buttonStyle(.borderless).disabled(isWorking)
                    Button("Cancel") {
                        editingName = false
                        nameDraft = batch?.name ?? ""
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                } else {
                    Text(batch.flatMap { $0.name.isEmpty ? nil : $0.name } ?? "(untitled)")
                        .font(.headline)
                    Spacer()
                    Button {
                        nameDraft = batch?.name ?? ""
                        editingName = true
                    } label: {
                        Label("Rename", systemImage: "pencil")
                    }
                    .buttonStyle(.borderless)
                    .disabled(batch == nil)
                }
            }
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
                HStack {
                    LabeledContent("Fallback", value: fallbackLabel(batch))
                    Button("Edit") { showFallbackSheet = true }
                        .buttonStyle(.borderless)
                }
            }
            if let infoMessage { Label(infoMessage, systemImage: "info.circle").font(.footnote) }
            if let errorMessage { Label(errorMessage, systemImage: "exclamationmark.triangle").foregroundStyle(Color.red).font(.footnote) }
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
            Button("Edit Batch Fallback Model…") { showFallbackSheet = true }
                .disabled(batch == nil)
        } header: {
            Text("Model Refusals")
        } footer: {
            if savedModels.isEmpty {
                Text("Add models under Settings → Saved models to pick one here. Without a pick, the batch's fallback model is used.")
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
            if autoAcceptDraftCount > 0 {
                Button {
                    autoAcceptClean()
                } label: {
                    Label("Auto-Accept Clean Drafts (\(autoAcceptDraftCount))", systemImage: "wand.and.stars")
                }
                .disabled(isWorking)
            }
        } footer: {
            Text("Accept All saves every extracted recipe. Auto-Accept saves only unambiguous drafts — a clear title, at least 3 ingredients and a step, nothing unread, not a partial page — and can be undone. Open a page to edit before accepting.")
        }
    }

    private var filterSection: some View {
        Section {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(ImportBatchFilter.allCases) { f in
                        let count = visibleItems.filter { f.matches($0, refused: isRefused) }.count
                        Button {
                            filter = f
                        } label: {
                            Text("\(f.label) (\(count))")
                                .font(.caption.weight(filter == f ? .semibold : .regular))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(filter == f ? Color.accentColor : Color.secondary.opacity(0.12), in: Capsule())
                                .foregroundStyle(filter == f ? Color.white : Color.primary)
                        }
                        .buttonStyle(.plain)
                        .opacity(count == 0 && f != .all && filter != f ? 0.5 : 1)
                    }
                }
                .padding(.vertical, 2)
            }
        }
    }

    private var selectionSection: some View {
        Section {
            HStack {
                Text("\(selected.count) selected").font(.subheadline)
                Spacer()
                Button(selected.count == filteredItems.count ? "Select None" : "Select All") {
                    selected = selected.count == filteredItems.count ? [] : Set(filteredItems.map(\.id))
                }
                .buttonStyle(.borderless)
            }
            Button(role: .destructive) {
                confirmDiscard = true
            } label: {
                Label("Discard Selected", systemImage: "trash")
            }
            .disabled(isWorking || selected.isEmpty)
            Button {
                confirmMerge = true
            } label: {
                Label("Merge \(selected.count) Pages into One Item", systemImage: "rectangle.stack.badge.plus")
            }
            .disabled(isWorking || selected.count < 2)
        } footer: {
            Text(selected.count == 1
                 ? "Select one more page to merge them into one recipe."
                 : "Merge when a recipe spans a page break and OCR split it in two.")
        }
    }

    private var itemsSection: some View {
        Section(filter == .all ? "Pages" : filter.label) {
            ForEach(filteredItems) { item in
                if selecting {
                    Button {
                        if selected.contains(item.id) { selected.remove(item.id) } else { selected.insert(item.id) }
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: selected.contains(item.id) ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(selected.contains(item.id) ? Color.accentColor : Color.secondary)
                            ImportItemRow(item: item, attempts: attempts[item.id] ?? [])
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                } else {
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
            }
            if filteredItems.isEmpty {
                Text("No pages match this filter.").font(.caption).foregroundStyle(.secondary)
            }
            let discarded = visibleItems.filter { $0.status == .discarded }.count
            if discarded > 0 && filter == .all {
                Text("\(discarded) discarded page\(discarded == 1 ? "" : "s") hidden").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var storageSection: some View {
        Section {
            Button(role: .destructive) {
                confirmClearStorage = true
            } label: {
                Label("Delete All Uploaded Images", systemImage: "photo.badge.minus")
            }
            .disabled(isWorking || items.isEmpty)
        } header: {
            Text("Storage")
        } footer: {
            Text("Frees the page photos for this batch. Accepted recipes and the batch history stay.")
        }
    }

    // MARK: Derived

    private var absorbedPaths: Set<String> { Set(items.flatMap(\.extraStoragePaths)) }
    /// Items minus merge-absorbed continuations (shown under their primary).
    private var visibleItems: [ImportItem] {
        let absorbed = absorbedPaths
        return items.filter { !ImportBatchFilter.isMergeAbsorbed($0, absorbedPaths: absorbed) }
    }
    private var filteredItems: [ImportItem] { visibleItems.filter { filter.matches($0, refused: isRefused) } }
    private var activeItems: [ImportItem] { items.filter { $0.status != .discarded } }
    private var awaitingGroupingCount: Int { items.filter { $0.status == .awaitingGrouping }.count }
    private var inFlightCount: Int { items.filter { $0.status.isInFlight }.count }
    private var readyItems: [ImportItem] { items.filter { $0.isReadyForReview && $0.kind == ImportPageKind.recipe.rawValue } }
    private var readyDraftCount: Int { readyItems.reduce(0) { $0 + $1.parsedDrafts.count } }
    private var recitationCount: Int { items.filter(isRefused).count }
    private var autoAcceptedRecipeCount: Int { autoAccepted.reduce(0) { $0 + $1.outcomes.count } }

    private var autoAcceptCandidates: [(item: ImportItem, indices: [Int], collectionId: String)] {
        guard let batch, batch.batchKind == "STANDARD" else { return [] }
        return items.compactMap { item in
            let indices = ImportAutoAccept.draftIndices(item, batchTargetCollectionId: batch.targetCollectionId)
            guard !indices.isEmpty, let collectionId = targetCollection(for: item) else { return nil }
            return (item, indices, collectionId)
        }
    }
    private var autoAcceptDraftCount: Int { autoAcceptCandidates.reduce(0) { $0 + $1.indices.count } }

    private func isRefused(_ item: ImportItem) -> Bool {
        item.isRecitationRefusal || (item.status == .ocrFailed && attempts[item.id]?.last?.isRecitation == true)
    }
    private var failedOtherCount: Int { items.filter { $0.status == .ocrFailed && !isRefused($0) }.count }
    private var doneCount: Int { items.filter { $0.status == .reviewed }.count }

    private var needsFallbackCollection: Bool {
        readyItems.contains { targetCollection(for: $0) == nil }
    }

    private var mergeConfirmTitle: String {
        let chosen = items.filter { selected.contains($0.id) }.sorted { $0.pageIndex < $1.pageIndex }
        guard let primary = chosen.first, chosen.count >= 2 else { return "Merge pages?" }
        let extra = chosen.count - 1
        return "Merge \(extra) extra page\(extra == 1 ? "" : "s") onto page \(primary.pageIndex + 1)?"
    }

    private func targetCollection(for item: ImportItem) -> String? {
        ImportSaver.destination(for: item, batch: batch, model: model)
    }

    private func collectionTitle(_ id: String?) -> String? {
        guard let id else { return nil }
        return model.collectionSummaries.first { $0.id == id }?.title
    }

    private func fallbackLabel(_ batch: ImportBatch) -> String {
        guard batch.hasFallback, let model = batch.fallbackModel else { return "None" }
        let provider = batch.fallbackProvider.flatMap(OcrProvider.init(rawValue:))?.label ?? batch.fallbackProvider ?? ""
        return "\(model) (\(provider))"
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
            let live = Set(fetchedItems.filter { $0.status != .discarded }.map(\.id))
            selected.formIntersection(live)
            errorMessage = nil
        } catch {
            if !Task.isCancelled { errorMessage = importErrorMessage(error) }
        }
    }

    private func loadModels() async {
        guard model.canUseCloudImport else { return }
        savedModels = (try? await model.supabaseClient.listSavedOcrModels()) ?? []
    }

    private func saveName() {
        let name = nameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let batch else { return }
        guard name != batch.name else {
            editingName = false
            return
        }
        runWork {
            try await model.supabaseClient.renameImportBatch(batchId: batch.id, name: name)
            editingName = false
            infoMessage = "Renamed batch."
        }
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
            let cfg = try? await model.supabaseClient.getEffectiveOcrConfig(fallback: FallbackModelPrefs.load().resolved)
            let n = try await model.supabaseClient.retryFailures(batchId: batchId, config: cfg)
            infoMessage = "Re-OCR queued for \(n) page\(n == 1 ? "" : "s")."
        }
    }

    private func discardSelected() {
        let ids = items.filter { selected.contains($0.id) }.map(\.id)
        runWork {
            for id in ids { try await model.supabaseClient.discardImportItem(itemId: id) }
            selected = []
            selecting = false
            infoMessage = "Discarded \(ids.count) page\(ids.count == 1 ? "" : "s")."
        }
    }

    /// Lowest page index is the primary so the result lands on the earlier
    /// scan; the rest are absorbed (web parity), then the worker is kicked.
    private func mergeSelected() {
        let chosen = items.filter { selected.contains($0.id) }.sorted { $0.pageIndex < $1.pageIndex }
        guard let primary = chosen.first, chosen.count >= 2 else { return }
        let absorb = chosen.dropFirst().map(\.id)
        runWork {
            let client = model.supabaseClient
            try await client.mergeImportItems(primaryId: primary.id, absorbIds: Array(absorb))
            try? await client.kickOcr(batchId: batchId)
            selected = []
            selecting = false
            infoMessage = "Merged \(chosen.count) pages onto page \(primary.pageIndex + 1); re-running OCR."
        }
    }

    private func clearStorage() {
        runWork {
            let n = try await model.supabaseClient.clearImportStorage(.batch(batchId))
            infoMessage = n == 0 ? "No uploaded images left to delete." : "Deleted \(n) uploaded image\(n == 1 ? "" : "s")."
        }
    }

    private func acceptAllReady() {
        let ready = readyItems
        runWork {
            var promoted: [(item: ImportItem, recipeIds: [String])] = []
            for item in ready {
                guard let collectionId = targetCollection(for: item) ?? (fallbackCollectionId.isEmpty ? nil : fallbackCollectionId) else { continue }
                var ids: [String] = []
                for index in item.recipeDrafts.indices {
                    ids.append(try ImportSaver.promote(item, index: index, model: model, collectionId: collectionId, excluding: Set(ids)))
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

    /// Promote every draft that clears `ImportAutoAccept`'s bar; weak siblings
    /// stay on their page for review. Each item's prior state is retained so
    /// Undo can reverse it.
    private func autoAcceptClean() {
        let candidates = autoAcceptCandidates
        runWork {
            var promoted: [(item: ImportItem, indices: [Int], outcomes: [ImportSaver.PromoteOutcome])] = []
            for c in candidates {
                var outcomes: [ImportSaver.PromoteOutcome] = []
                for index in c.indices {
                    outcomes.append(try ImportSaver.promoteDetailed(
                        c.item, index: index, model: model, collectionId: c.collectionId,
                        excluding: Set(outcomes.map(\.recipeId))
                    ))
                }
                promoted.append((c.item, c.indices, outcomes))
            }
            guard !promoted.isEmpty else { return }
            try await ImportSaver.syncBeforeReview(model: model)
            for entry in promoted {
                try await model.supabaseClient.markImportItemAccepted(
                    entry.item, acceptedDraftIndices: Set(entry.indices), recipeIds: entry.outcomes.map(\.recipeId)
                )
                autoAccepted.append(AutoAcceptedEntry(
                    itemId: entry.item.id, outcomes: entry.outcomes,
                    prevDrafts: entry.item.recipeDrafts, prevCreatedRecipeIds: entry.item.createdRecipeIds
                ))
            }
            infoMessage = nil
        }
    }

    /// Reverse each auto-accept: delete recipes it created (restoring any
    /// placeholder it overwrote) and put the page back in review.
    private func undoAutoAccepts() {
        let entries = autoAccepted
        guard !entries.isEmpty else { return }
        runWork {
            guard let repo = model.repository else { throw ImportSaveError.noLibrary }
            var remaining = entries
            for entry in entries {
                for outcome in entry.outcomes {
                    if let replaced = outcome.replaced {
                        try repo.saveRecipe(replaced, collectionId: outcome.collectionId)
                    } else {
                        try repo.deleteRecipe(id: outcome.recipeId)
                    }
                }
                try await model.supabaseClient.restoreImportItemAfterUndo(
                    itemId: entry.itemId, drafts: entry.prevDrafts, createdRecipeIds: entry.prevCreatedRecipeIds
                )
                remaining.removeFirst()
                autoAccepted = remaining
            }
            model.refreshOutboxCount()
            ImportSaver.syncSoon(model: model)
            infoMessage = "Undid the auto-accept — those pages are back in Ready."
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
                await load()
            }
        }
    }
}

/// Edit the batch's fallback model (`import_set_batch_fallback`) — what
/// recitation / content-filter retries run against. Port of the web
/// "Fallback model" inline editor, plus quick picks from Saved models.
struct BatchFallbackSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    let batch: ImportBatch
    let savedModels: [SavedOcrModel]
    let onSaved: @MainActor (String) -> Void

    /// "" = none.
    @State private var provider: String
    @State private var modelName: String
    @State private var endpoint: String?
    @State private var isSaving = false
    @State private var errorMessage: String?

    init(batch: ImportBatch, savedModels: [SavedOcrModel], onSaved: @escaping @MainActor (String) -> Void) {
        self.batch = batch
        self.savedModels = savedModels
        self.onSaved = onSaved
        _provider = State(initialValue: batch.fallbackProvider ?? "")
        _modelName = State(initialValue: batch.fallbackModel ?? "")
        _endpoint = State(initialValue: batch.fallbackEndpoint)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Provider", selection: $provider) {
                        Text("None").tag("")
                        ForEach(OcrProvider.allCases) { p in Text(p.label).tag(p.rawValue) }
                    }
                    .onChange(of: provider) { _, value in
                        endpoint = nil
                        if let p = OcrProvider(rawValue: value), modelName.trimmingCharacters(in: .whitespaces).isEmpty {
                            modelName = p.defaultModel
                        }
                    }
                    if let p = OcrProvider(rawValue: provider) {
                        TextField(p.defaultModel, text: $modelName)
                            .autocorrectionDisabled()
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            #endif
                        if let endpoint { LabeledContent("Endpoint", value: endpoint) }
                    }
                } footer: {
                    Text("Pages refused for recitation / content filtering are retried with this model.")
                }
                if !savedModels.isEmpty {
                    Section("Saved models") {
                        ForEach(savedModels) { m in
                            Button {
                                provider = m.provider.rawValue
                                modelName = m.model
                                endpoint = m.endpoint == "default" ? nil : m.endpoint
                            } label: {
                                HStack {
                                    Text(m.displayName)
                                    Spacer()
                                    if provider == m.provider.rawValue && modelName == m.model {
                                        Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
                                    }
                                }
                            }
                        }
                    }
                }
                if let errorMessage {
                    Section { Label(errorMessage, systemImage: "exclamationmark.triangle").foregroundStyle(Color.red) }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Fallback Model")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isSaving ? "Saving…" : "Save", action: save).disabled(isSaving)
                }
            }
        }
    }

    private func save() {
        let p = OcrProvider(rawValue: provider)
        let trimmed = modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedModel: String? = p.map { trimmed.isEmpty ? $0.defaultModel : trimmed }
        let resolvedEndpoint = p == nil ? nil : endpoint
        isSaving = true
        errorMessage = nil
        let batchId = batch.id
        Task {
            defer { isSaving = false }
            do {
                try await model.supabaseClient.setBatchFallback(
                    batchId: batchId, provider: p?.rawValue, model: resolvedModel, endpoint: resolvedEndpoint
                )
                onSaved(resolvedModel.map { "Fallback set to \($0)." } ?? "Fallback cleared.")
                dismiss()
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
