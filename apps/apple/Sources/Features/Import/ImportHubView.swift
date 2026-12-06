import CookYourBooksDomain
import SwiftUI

struct ImportHubView: View {
    @Environment(AppModel.self) private var model
    @State private var rawText = ""
    @State private var linkUrl = ""
    @State private var selectedCollectionId = ""
    @State private var statusMessage: String?
    @State private var isImportingLink = false

    var body: some View {
        Form {
            Section("Target Collection") {
                if model.collectionSummaries.isEmpty {
                    Text("Create a collection in Library first.").foregroundStyle(.secondary)
                } else {
                    Picker("Save to", selection: $selectedCollectionId) {
                        ForEach(model.collectionSummaries) { c in
                            Text(c.title).tag(c.id)
                        }
                    }
                }
            }

            Section("Import from Link / Video") {
                TextField("https://… (recipe page, YouTube, TikTok, Instagram)", text: $linkUrl)
                Button {
                    importFromLink()
                } label: {
                    if isImportingLink {
                        ProgressView()
                    } else {
                        Label("Extract Recipe via Edge Function", systemImage: "link")
                    }
                }
                .disabled(isImportingLink || linkUrl.trimmingCharacters(in: .whitespaces).isEmpty)
            }

            Section("Paste Plain-Text Recipe (Instant Offline Parser)") {
                TextEditor(text: $rawText)
                    .frame(minHeight: 160)
                Button {
                    importPlainText()
                } label: {
                    Label("Parse & Save Locally", systemImage: "doc.text.magnifyingglass")
                }
                .disabled(rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || targetCollectionId == nil)
            }

            if let statusMessage {
                Section("Status") {
                    Text(statusMessage).font(.footnote)
                }
            }
        }
        .navigationTitle("Import")
        .onAppear {
            if selectedCollectionId.isEmpty, let first = model.collectionSummaries.first {
                selectedCollectionId = first.id
            }
            if let shared = model.pendingSharedURL {
                linkUrl = shared.absoluteString
                model.pendingSharedURL = nil
            }
        }
    }

    private var targetCollectionId: String? {
        selectedCollectionId.isEmpty ? model.collectionSummaries.first?.id : selectedCollectionId
    }

    private func importPlainText() {
        guard let repo = model.repository, let colId = targetCollectionId else { return }
        let draft = RecipeTextParser.parse(rawText)
        let recipe = draft.toRecipe()
        do {
            try repo.saveRecipe(recipe, collectionId: colId)
            model.refreshOutboxCount()
            statusMessage = "Saved \"\(recipe.title)\" (\(recipe.ingredients.count) ingredients, \(recipe.instructions.count) steps)."
            rawText = ""
        } catch {
            statusMessage = "Failed: \(error.localizedDescription)"
        }
    }

    private func importFromLink() {
        let trimmed = linkUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        isImportingLink = true
        statusMessage = nil
        Task {
            defer { isImportingLink = false }
            do {
                _ = try await model.supabaseClient.invokeFunction("video-import", jsonPayload: ["url": trimmed])
                await model.syncNow()
                statusMessage = "Imported link and synced library."
                linkUrl = ""
            } catch {
                statusMessage = "Link import failed: \(error.localizedDescription)"
            }
        }
    }
}
