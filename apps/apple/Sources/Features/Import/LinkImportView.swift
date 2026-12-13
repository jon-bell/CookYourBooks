import CookYourBooksDomain
import CookYourBooksSync
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Single-recipe import from a pasted / shared link (recipe page, YouTube,
/// TikTok, Instagram) via the `video-import` Edge Function — parity with
/// web `ImportLinkPage` + `saveSingleShot`.
struct LinkImportView: View {
    @Environment(AppModel.self) private var model

    @State private var urlText: String
    @State private var caption = ""
    @State private var needsCaption = false
    @State private var isExtracting = false
    @State private var errorMessage: String?
    @State private var result: VideoImportResult?
    @State private var selectedDraftIndex = 0
    @State private var editors: [Int: ImportDraftEditorState] = [:]
    @State private var savedDrafts: Set<Int> = []
    @State private var didAutoStart = false
    @State private var extraction: Task<Void, Never>?
    @State private var captionSource: String?
    @State private var collectionSelection = ImportCollectionChoice.automatic
    @State private var savedMessage: String?
    private let autoStart: Bool

    init(initialURL: String = "", autoStart: Bool = false) {
        _urlText = State(initialValue: initialURL)
        self.autoStart = autoStart && !initialURL.isEmpty
    }

    var body: some View {
        Form {
            Section {
                TextField("https://… (recipe page, YouTube, TikTok, Instagram)", text: $urlText)
                    .autocorrectionDisabled()
                #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                #endif
                    .onSubmit(extract)
                    .disabled(isExtracting)
                #if os(iOS)
                    Button {
                        if let s = UIPasteboard.general.string { urlText = s.trimmingCharacters(in: .whitespacesAndNewlines) }
                    } label: {
                        Label("Paste from Clipboard", systemImage: "doc.on.clipboard")
                    }
                    .disabled(isExtracting)
                #endif
                if needsCaption, captionSource == trimmedURL {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("This post's caption couldn't be fetched automatically. Paste the caption (or recipe text) below.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        TextEditor(text: $caption).frame(minHeight: 100)
                    }
                }
                Button(action: extract) {
                    HStack {
                        if isExtracting { ProgressView().controlSize(.small) }
                        Label(isExtracting ? "Extracting…" : "Extract Recipe", systemImage: "sparkles")
                    }
                }
                .disabled(isExtracting || trimmedURL.isEmpty || !model.canUseCloudImport)
            } header: {
                Text("Link")
            } footer: {
                if !model.canUseCloudImport {
                    Text(ImportSaveError.notSignedIn.localizedDescription)
                } else {
                    Text("Uses your Gemini key stored on the server. Costs appear in the LLM Cost Center.")
                }
            }

            if let errorMessage {
                Section { Label(errorMessage, systemImage: "exclamationmark.triangle").foregroundStyle(.red) }
            }

            if let result {
                let pending = result.recipeDrafts.indices.filter { !savedDrafts.contains($0) }
                if pending.count > 1 {
                    Section("Recipes found") {
                        Picker("Recipe", selection: $selectedDraftIndex) {
                            ForEach(pending, id: \.self) { index in
                                Text(result.recipeDrafts[index].draft.title ?? "Recipe \(index + 1)").tag(index)
                            }
                        }
                    }
                }
                Section("Source") {
                    LabeledContent("Platform", value: result.platformTitle)
                    if let url = importWebURL(result.sourceUrl) {
                        Link(result.sourceUrl, destination: url).font(.footnote).lineLimit(2)
                    }
                    ImportCollectionPicker(
                        selection: $collectionSelection,
                        allowAutomatic: true,
                        automaticLabel: "“\(result.platformTitle)” collection"
                    )
                }
                if let draft = result.recipeDrafts[importSafe: selectedDraftIndex]?.draft {
                    let index = selectedDraftIndex
                    ImportDraftEditorSections(
                        state: Binding(get: { editors[index] ?? ImportDraftEditorState(draft: draft) },
                                       set: { editors[index] = $0 }),
                        leftover: draft.leftover
                    )
                }
                Section {
                    Button { save(indices: [selectedDraftIndex]) } label: {
                        Label("Save to Library", systemImage: "tray.and.arrow.down")
                    }
                    .disabled(!pending.contains(selectedDraftIndex))
                    if pending.count > 1 {
                        Button { save(indices: pending) } label: {
                            Label("Save All \(pending.count) Recipes", systemImage: "tray.full")
                        }
                    }
                }
            }

            if let savedMessage {
                Section { Label(savedMessage, systemImage: "checkmark.circle").foregroundStyle(.green) }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Import from Link")
        .task {
            if autoStart, !didAutoStart, model.canUseCloudImport {
                didAutoStart = true
                extract()
            }
        }
        .onDisappear { extraction?.cancel() }
    }

    private var trimmedURL: String { urlText.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func extract() {
        guard !isExtracting, model.canUseCloudImport else { return }
        guard let url = importWebURL(trimmedURL)?.absoluteString else {
            errorMessage = "Enter a valid website or video URL."
            return
        }
        let submittedURL = trimmedURL
        let suppliedCaption = captionSource == submittedURL ? caption.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        isExtracting = true
        errorMessage = nil
        savedMessage = nil
        resetResult()
        extraction = Task {
            defer { isExtracting = false }
            do {
                let response = try await model.supabaseClient.importFromLink(url: url, caption: suppliedCaption)
                try Task.checkCancellation()
                guard !response.recipeDrafts.isEmpty else {
                    errorMessage = "No recipe found at that link."
                    return
                }
                result = response
                needsCaption = false
                captionSource = nil
                caption = ""
            } catch let error as ImportFunctionError where error.code == "NEEDS_CAPTION" {
                guard !Task.isCancelled else { return }
                if captionSource != submittedURL { caption = "" }
                captionSource = submittedURL
                needsCaption = true
                errorMessage = importErrorMessage(error)
            } catch {
                if !Task.isCancelled { errorMessage = importErrorMessage(error) }
            }
        }
    }

    private func save(indices: [Int]) {
        guard let result else { return }
        var saved = 0
        errorMessage = nil
        do {
            let collectionId = try ImportSaver.resolveCollection(
                model: model, selection: collectionSelection,
                platformTitle: result.platformTitle, sourceUrl: result.sourceUrl
            )
            for index in indices where !savedDrafts.contains(index) {
                guard var entry = result.recipeDrafts[importSafe: index] else { continue }
                if let editor = editors[index] { entry.draft = editor.editedDraft(entry.draft) }
                try ImportSaver.save(entry.recipe(sourceUrl: result.sourceUrl), model: model, collectionId: collectionId)
                savedDrafts.insert(index)
                saved += 1
            }
        } catch {
            errorMessage = importErrorMessage(error)
        }
        if let next = result.recipeDrafts.indices.first(where: { !savedDrafts.contains($0) }) {
            selectedDraftIndex = next
        } else {
            resetResult()
            urlText = ""
        }
        if saved > 0 {
            ImportSaver.syncSoon(model: model)
            savedMessage = "Saved \(saved) recipe\(saved == 1 ? "" : "s")."
        }
    }

    private func resetResult() {
        result = nil
        editors = [:]
        savedDrafts = []
        selectedDraftIndex = 0
        collectionSelection = ImportCollectionChoice.automatic
    }

}

extension Array {
    subscript(importSafe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
