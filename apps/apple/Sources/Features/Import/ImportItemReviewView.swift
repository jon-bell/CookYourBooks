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

            if let reason = ImportFailureReason.describe(item: item, attempts: attempts), !item.isReadyForReview {
                Section("Problem") {
                    Label(reason, systemImage: item.isRecitationRefusal ? "hand.raised" : "exclamationmark.triangle")
                        .foregroundStyle(item.isRecitationRefusal ? .orange : .red)
                }
            }

            if item.status.isInFlight {
                Section {
                    HStack { ProgressView().controlSize(.small); Text("OCR in progress…") }
                }
            }

            if item.kind != ImportPageKind.recipe.rawValue && item.status == .ocrDone {
                Section {
                    Text(item.kind == ImportPageKind.toc.rawValue
                         ? "This is a table-of-contents page. Its entries are matched to your cookbook's recipes on the web batch board."
                         : "This notes page was filed as a collection note.")
                        .font(.footnote)
                    Button("Mark Reviewed") { markReviewed() }
                }
            }

            if item.isReadyForReview, editor != nil {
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
                    state: Binding(get: { editor! }, set: { editor = $0 }),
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
                    ImportRetryModelPicker(models: savedModels, selection: $retryModelId)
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

            if !attempts.isEmpty {
                Section("Attempts") {
                    ForEach(attempts) { a in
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
                ScrollView([.horizontal, .vertical]) {
                    ImportStorageThumbnail(path: item.storagePath)
                        .scaledToFit()
                        .frame(minWidth: 320, minHeight: 480)
                }
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { showFullImage = false } }
                }
            }
        }
        .onAppear(perform: setUp)
        .onChange(of: draftIndex) { _, idx in
            if let d = item.parsedDrafts[importSafe: idx] { editor = ImportDraftEditorState(draft: d) }
        }
    }

    // MARK: Actions

    private func setUp() {
        if editor == nil, let first = item.parsedDrafts.first { editor = ImportDraftEditorState(draft: first) }
        if collectionSelection.isEmpty {
            let candidates = [item.assignedCollectionId, batch?.targetCollectionId].compactMap { $0 }
            collectionSelection = candidates.first { id in model.collectionSummaries.contains { $0.id == id } }
                ?? model.collectionSummaries.first { $0.ownerId == model.currentOwnerId }?.id
                ?? ""
        }
    }

    private func acceptCurrent() {
        guard let editor, let draft = item.parsedDrafts[importSafe: draftIndex] else { return }
        let recipe = editor.recipe(from: draft, sourceUrl: nil)
        accept(recipes: [recipe], indices: [draftIndex])
    }

    private func acceptAll() {
        var recipes: [Recipe] = []
        for (i, draft) in item.parsedDrafts.enumerated() {
            let state = i == draftIndex ? (editor ?? ImportDraftEditorState(draft: draft)) : ImportDraftEditorState(draft: draft)
            recipes.append(state.recipe(from: draft, sourceUrl: nil))
        }
        accept(recipes: recipes, indices: Set(item.parsedDrafts.indices))
    }

    private func accept(recipes: [Recipe], indices: Set<Int>) {
        let collectionId = collectionSelection
        let current = item
        run {
            for r in recipes { try ImportSaver.save(r, model: model, collectionId: collectionId) }
            try await model.supabaseClient.markImportItemAccepted(current, acceptedDraftIndices: indices, recipeIds: recipes.map(\.id))
            ImportSaver.syncSoon(model: model)
            infoMessage = recipes.count == 1 ? "Saved “\(recipes[0].title)”." : "Saved \(recipes.count) recipes."
            let remaining = current.parsedDrafts.enumerated().filter { !indices.contains($0.offset) }.map(\.element)
            if remaining.isEmpty {
                onChange()
                dismiss()
            } else {
                item = ImportItem(
                    id: current.id, batchId: current.batchId, ownerId: current.ownerId, pageIndex: current.pageIndex,
                    storagePath: current.storagePath, thumbPath: current.thumbPath, sourcePdfPage: current.sourcePdfPage,
                    assignedCollectionId: current.assignedCollectionId, isToc: current.isToc, kind: current.kind,
                    status: current.status, attempts: current.attempts, lastError: current.lastError,
                    parsedDrafts: remaining, modelUsed: current.modelUsed, createdRecipeIds: current.createdRecipeIds + recipes.map(\.id),
                    needsFallback: current.needsFallback, extraStoragePaths: current.extraStoragePaths
                )
                draftIndex = 0
                editor = remaining.first.map(ImportDraftEditorState.init(draft:))
                onChange()
            }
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

    private func markReviewed() {
        let id = item.id
        run {
            try await model.supabaseClient.updateImportItemReview(itemId: id, status: .reviewed)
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
                let cfg = try? await client.getEffectiveOcrConfig()
                try await client.resetImportItem(itemId: current.id, config: cfg)
                try? await client.kickOcr(batchId: current.batchId)
            }
            infoMessage = "Re-OCR queued\(pick.map { " with \($0.displayName)" } ?? "")."
            if let refreshed = try? await client.fetchImportItem(id: current.id) { item = refreshed }
            editor = nil
            onChange()
        }
    }

    private func run(_ op: @escaping @MainActor () async throws -> Void) {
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
