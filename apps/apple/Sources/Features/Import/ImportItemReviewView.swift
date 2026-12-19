import CookYourBooksData
import CookYourBooksDomain
import CookYourBooksSync
import SwiftUI

/// Review one OCR'd page: preview the scan, edit each extracted draft, accept
/// into the library, discard, or Re-OCR with a different saved model (the
/// recitation / content-filter escape hatch) — parity with web `ImportItemPage`.
struct ImportItemReviewView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    @State private var item: ImportItem
    let batch: ImportBatch?
    let savedModels: [SavedOcrModel]
    let attempts: [ImportItemAttempt]
    let onChange: @MainActor () -> Void

    @State private var draftIndex = 0
    @State private var editor: ImportDraftEditorState?
    @State private var collectionSelection = ""
    @State private var retryModelId = ""
    @State private var isWorking = false
    @State private var errorMessage: String?
    @State private var infoMessage: String?
    @State private var showFullImage = false
    @State private var currentAttempts: [ImportItemAttempt]?

    init(item: ImportItem, batch: ImportBatch?, savedModels: [SavedOcrModel], attempts: [ImportItemAttempt], onChange: @escaping @MainActor () -> Void) {
        _item = State(initialValue: item)
        self.batch = batch
        self.savedModels = savedModels
        self.attempts = attempts
        self.onChange = onChange
    }

    var body: some View {
        Form {
            Section {
                ImportStorageThumbnail(path: item.storagePath)
                    .frame(maxWidth: .infinity)
                    .frame(height: 220)
                    .clipped()
                    .contentShape(Rectangle())
                    .onTapGesture { showFullImage = true }
                HStack {
                    Text("Page \(item.pageIndex + 1)\(item.pageCount > 1 ? " (+\(item.pageCount - 1) continued)" : "")")
                    Spacer()
                    ImportItemStatusBadge(item: item)
                }
                if let used = item.modelUsed {
                    LabeledContent("Model", value: used)
                }
            }

            if let reason = ImportFailureReason.describe(item: item, attempts: currentAttempts ?? attempts), !item.isReadyForReview {
                Section("Problem") {
                    Label(reason, systemImage: item.isRecitationRefusal ? "hand.raised" : "exclamationmark.triangle")
                        .foregroundStyle(item.isRecitationRefusal ? .orange : .red)
                }
            }

            if item.status == .awaitingGrouping {
                Section {
                    NavigationLink {
                        ImportGroupingView(
                            batchId: item.batchId,
                            batchName: batch?.name ?? "Import Batch"
                        ) {
                            onChange()
                            Task { try? await refresh() }
                        }
                    } label: {
                        Label("Organize Pages & Start OCR", systemImage: "square.grid.2x2")
                    }
                }
            }

            if item.status == .bakeoffReady {
                Section {
                    Text("Choose a model result on the web batch board to finish the comparison.")
                }
            }

            if item.status.isInFlight {
                Section {
                    HStack { ProgressView().controlSize(.small); Text("OCR in progress…") }
                }
            }

            if item.kind == ImportPageKind.toc.rawValue, item.status != .discarded {
                TocReviewSections(item: item, batch: batch) { created in
                    infoMessage = created > 0
                        ? "Created \(created) placeholder\(created == 1 ? "" : "s") and marked the page reviewed."
                        : "Marked the page reviewed."
                    onChange()
                    Task { try? await refresh() }
                }
            } else if item.kind == ImportPageKind.notes.rawValue, item.status != .discarded {
                NotesReviewSections(item: item, batch: batch) {
                    onChange()
                    Task { try? await refresh() }
                }
            }

            if item.isReadyForReview, item.kind == ImportPageKind.recipe.rawValue, let currentEditor = editor {
                if item.parsedDrafts.count > 1 {
                    Section("Recipes on this page") {
                        Picker("Recipe", selection: $draftIndex) {
                            ForEach(Array(item.parsedDrafts.enumerated()), id: \.offset) { i, d in
                                Text(d.title ?? "Recipe \(i + 1)").tag(i)
                            }
                        }
                        .pickerStyle(.menu)
                    }
                }
                Section("Destination") {
                    ImportCollectionPicker(selection: $collectionSelection)
                }
                ImportDraftEditorSections(
                    state: Binding(get: { editor ?? currentEditor }, set: { editor = $0 }),
                    leftover: item.parsedDrafts[importSafe: draftIndex]?.leftover ?? []
                )
                Section {
                    Button(action: acceptCurrent) {
                        Label("Accept Recipe", systemImage: "checkmark.circle.fill")
                    }
                    .disabled(isWorking || collectionSelection.isEmpty)
                    if item.parsedDrafts.count > 1 {
                        Button(action: acceptAll) {
                            Label("Accept All \(item.parsedDrafts.count) Recipes", systemImage: "checkmark.circle")
                        }
                        .disabled(isWorking || collectionSelection.isEmpty)
                    }
                }
            }

            if item.canRetry || item.status == .ocrDone {
                Section {
                    ImportRetryModelPicker(models: savedModels, selection: $retryModelId, defaultLabel: "Current settings")
                    Button(action: reOcr) {
                        Label(retryModelId.isEmpty ? "Re-OCR with Current Settings" : "Re-OCR with Selected Model", systemImage: "arrow.clockwise")
                    }
                    .disabled(isWorking)
                } header: {
                    Text("Re-OCR")
                } footer: {
                    if item.isRecitationRefusal {
                        Text("Some providers refuse to transcribe copyrighted pages. Picking a different model or provider usually works.")
                    }
                }
            }

            if !item.status.isTerminal {
                Section {
                    Button(role: .destructive, action: discard) {
                        Label("Discard Page", systemImage: "trash")
                    }
                    .disabled(isWorking)
                }
            }

            if !(currentAttempts ?? attempts).isEmpty {
                Section("Attempts") {
                    ForEach(currentAttempts ?? attempts) { a in
                        VStack(alignment: .leading, spacing: 2) {
                            Text("#\(a.attemptNo) · \(a.model.isEmpty ? a.provider : a.model)").font(.caption.weight(.medium))
                            Text([a.errorKind, a.errorMessage].compactMap { $0 }.joined(separator: " — "))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(3)
                        }
                    }
                }
            }

            if let infoMessage { Section { Label(infoMessage, systemImage: "checkmark.circle").foregroundStyle(.green) } }
            if let errorMessage { Section { Label(errorMessage, systemImage: "exclamationmark.triangle").foregroundStyle(.red) } }
        }
        .formStyle(.grouped)
        .navigationTitle(item.parsedDrafts.first?.title ?? "Review Page")
        .sheet(isPresented: $showFullImage) {
            NavigationStack {
                TabView {
                    ForEach([item.storagePath] + item.extraStoragePaths, id: \.self) { path in
                        ImportZoomableContainer(resetID: path) {
                            ImportStorageThumbnail(path: path, fits: true)
                        }
                        .background(Color.black)
                    }
                }
                #if os(iOS)
                .tabViewStyle(.page(indexDisplayMode: .automatic))
                #endif
                .background(Color.black)
                .navigationTitle("Page \(item.pageIndex + 1)")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { showFullImage = false } }
                }
            }
        }
        .onAppear(perform: setUp)
        .task {
            repeat {
                do {
                    let previous = item.status
                    if !isWorking { try await refresh() }
                    if previous != item.status { onChange() }
                    if item.status.isInFlight { try await Task.sleep(for: .seconds(3)) }
                } catch {
                    if !Task.isCancelled { errorMessage = importErrorMessage(error) }
                    return
                }
            } while item.status.isInFlight && !Task.isCancelled
        }
        .onChange(of: draftIndex) { _, idx in
            if let d = item.parsedDrafts[importSafe: idx] { editor = ImportDraftEditorState(draft: d) }
        }
    }

    // MARK: Actions

    private func setUp() {
        if editor == nil, let first = item.parsedDrafts.first { editor = ImportDraftEditorState(draft: first) }
        if collectionSelection.isEmpty {
            collectionSelection = ImportSaver.destination(for: item, batch: batch, model: model)
                ?? model.collectionSummaries.first { $0.ownerId == model.currentOwnerId }?.id
                ?? ""
        }
    }

    private func acceptCurrent() {
        accept(indices: [draftIndex])
    }

    private func acceptAll() {
        accept(indices: Array(item.recipeDrafts.indices))
    }

    private func accept(indices: [Int]) {
        let collectionId = collectionSelection
        let current = item
        let editedIndex = draftIndex
        let currentEditor = editor
        run {
            var ids: [String] = []
            for index in indices {
                ids.append(try ImportSaver.promote(
                    current, index: index, editor: index == editedIndex ? currentEditor : nil,
                    model: model, collectionId: collectionId, excluding: Set(ids)
                ))
            }
            try await ImportSaver.syncBeforeReview(model: model)
            do {
                try await model.supabaseClient.markImportItemAccepted(current, acceptedDraftIndices: Set(indices), recipeIds: ids)
            } catch let error as ImportFunctionError where error.code == "REVIEW_CHANGED" {
                try await refresh()
                onChange()
                throw error
            }
            infoMessage = "Saved \(ids.count) recipe\(ids.count == 1 ? "" : "s")."
            if indices.count == current.recipeDrafts.count {
                onChange()
                dismiss()
            } else {
                do {
                    try await refresh()
                    onChange()
                } catch {
                    dismiss()
                    onChange()
                }
            }
        }
    }

    private func refresh() async throws {
        let client = model.supabaseClient
        guard let fresh = try await client.fetchImportItem(id: item.id) else { return }
        try Task.checkCancellation()
        if item.updatedAt != fresh.updatedAt || item.status != fresh.status {
            item = fresh
            draftIndex = 0
            editor = fresh.parsedDrafts.first.map(ImportDraftEditorState.init(draft:))
        }
        if !fresh.status.isInFlight {
            let latest = try? await client.listImportItemAttempts(itemIds: [fresh.id])
            if !Task.isCancelled { currentAttempts = latest }
        }
    }

    private func discard() {
        let id = item.id
        run {
            try await model.supabaseClient.discardImportItem(itemId: id)
            onChange()
            dismiss()
        }
    }

    private func reOcr() {
        let current = item
        let pick = savedModels.first { $0.id == retryModelId }
        run {
            let client = model.supabaseClient
            if let pick {
                try await client.retryImportItem(itemId: current.id, batchId: current.batchId, with: pick)
            } else {
                let cfg = try? await client.getEffectiveOcrConfig(fallback: FallbackModelPrefs.load().resolved)
                try await client.resetImportItem(itemId: current.id, config: cfg)
                try? await client.kickOcr(batchId: current.batchId)
            }
            infoMessage = "Re-OCR queued\(pick.map { " with \($0.displayName)" } ?? "")."
            try await refresh()
            onChange()
            dismiss()
        }
    }

    private func run(_ op: @escaping @MainActor () async throws -> Void) {
        guard !isWorking else { return }
        isWorking = true
        errorMessage = nil
        infoMessage = nil
        Task {
            defer { isWorking = false }
            do {
                try await op()
            } catch {
                errorMessage = importErrorMessage(error)
            }
        }
    }
}
