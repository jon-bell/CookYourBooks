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
    @Environment(\.dismiss) private var dismiss

    @State private var urlText: String
    @State private var caption = ""
    @State private var needsCaption = false
    @State private var isExtracting = false
    @State private var errorMessage: String?
    @State private var result: VideoImportResult?
    @State private var selectedDraftIndex = 0
    @State private var editor: ImportDraftEditorState?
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
                #if os(iOS)
                    Button {
                        if let s = UIPasteboard.general.string { urlText = s.trimmingCharacters(in: .whitespacesAndNewlines) }
                    } label: {
                        Label("Paste from Clipboard", systemImage: "doc.on.clipboard")
                    }
                #endif
                if needsCaption {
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
                if result.drafts.count > 1 {
                    Section("Recipes found") {
                        Picker("Recipe", selection: $selectedDraftIndex) {
                            ForEach(Array(result.drafts.enumerated()), id: \.offset) { i, d in
                                Text(d.title ?? "Recipe \(i + 1)").tag(i)
                            }
                        }
                        .onChange(of: selectedDraftIndex) { _, idx in
                            editor = ImportDraftEditorState(draft: result.drafts[idx])
                        }
                    }
                }
                Section("Source") {
                    LabeledContent("Platform", value: result.platformTitle)
                    if let url = URL(string: result.sourceUrl) {
                        Link(result.sourceUrl, destination: url).font(.footnote).lineLimit(2)
                    }
                    ImportCollectionPicker(
                        selection: $collectionSelection,
                        allowAutomatic: true,
                        automaticLabel: "“\(result.platformTitle)” collection"
                    )
                }
                if editor != nil {
                    ImportDraftEditorSections(
                        state: Binding(get: { editor! }, set: { editor = $0 }),
                        leftover: result.drafts[importSafe: selectedDraftIndex]?.leftover ?? []
                    )
                }
                Section {
                    Button(action: save) {
                        Label("Save to Library", systemImage: "tray.and.arrow.down")
                    }
                    .disabled(editor == nil)
                    if result.drafts.count > 1 {
                        Button(action: saveAll) {
                            Label("Save All \(result.drafts.count) Recipes", systemImage: "tray.full")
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
            if autoStart, result == nil, !isExtracting { extract() }
        }
    }

    private var trimmedURL: String { urlText.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func extract() {
        let url = trimmedURL
        guard !url.isEmpty, !isExtracting else { return }
        isExtracting = true
        errorMessage = nil
        savedMessage = nil
        Task {
            defer { isExtracting = false }
            do {
                let r = try await model.supabaseClient.importFromLink(url: url, caption: needsCaption ? caption : nil)
                guard let first = r.drafts.first else {
                    errorMessage = "No recipe found at that link."
                    return
                }
                result = r
                selectedDraftIndex = 0
                editor = ImportDraftEditorState(draft: first)
                needsCaption = false
            } catch let err as ImportFunctionError where err.code == "NEEDS_CAPTION" {
                needsCaption = true
                errorMessage = err.localizedDescription
            } catch {
                errorMessage = importErrorMessage(error)
            }
        }
    }

    private func save() {
        guard let result, let editor, let draft = result.drafts[importSafe: selectedDraftIndex] else { return }
        do {
            let collectionId = try ImportSaver.resolveCollection(
                model: model, selection: collectionSelection,
                platformTitle: result.platformTitle, sourceUrl: result.sourceUrl
            )
            let recipe = editor.recipe(from: draft, sourceUrl: result.sourceUrl)
            try ImportSaver.save(recipe, model: model, collectionId: collectionId)
            ImportSaver.syncSoon(model: model)
            savedMessage = "Saved “\(recipe.title)”."
            if result.drafts.count <= 1 { reset() }
        } catch {
            errorMessage = importErrorMessage(error)
        }
    }

    private func saveAll() {
        guard let result else { return }
        do {
            let collectionId = try ImportSaver.resolveCollection(
                model: model, selection: collectionSelection,
                platformTitle: result.platformTitle, sourceUrl: result.sourceUrl
            )
            for (i, draft) in result.drafts.enumerated() {
                let state = i == selectedDraftIndex ? (editor ?? ImportDraftEditorState(draft: draft)) : ImportDraftEditorState(draft: draft)
                try ImportSaver.save(state.recipe(from: draft, sourceUrl: result.sourceUrl), model: model, collectionId: collectionId)
            }
            ImportSaver.syncSoon(model: model)
            savedMessage = "Saved \(result.drafts.count) recipes."
            reset()
        } catch {
            errorMessage = importErrorMessage(error)
        }
    }

    private func reset() {
        result = nil
        editor = nil
        urlText = ""
        caption = ""
    }
}

extension Array {
    subscript(importSafe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
