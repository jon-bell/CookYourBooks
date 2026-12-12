import CookYourBooksDomain
import CookYourBooksSync
import SwiftUI

/// Import entry point: quick-action cards for every import flow, and the
/// router for content handed over by the Share Extension
/// (`model.pendingSharePayload` / `model.pendingSharedURL`).
struct ImportHubView: View {
    @Environment(AppModel.self) private var model
    @State private var route: ImportRoute?

    var body: some View {
        List {
            Section {
                ImportActionLink(
                    title: "Scan Cookbook Pages",
                    subtitle: "Photograph pages; AI OCR turns them into recipes in bulk.",
                    systemImage: "doc.viewfinder",
                    tint: .orange
                ) { ScanPagesView() }
                ImportActionLink(
                    title: "Import from Link or Video",
                    subtitle: "Recipe websites, YouTube, TikTok, Instagram.",
                    systemImage: "link",
                    tint: .blue
                ) { LinkImportView() }
                ImportActionLink(
                    title: "Import PDF Recipe",
                    subtitle: "A printed-to-PDF web recipe or recipe card.",
                    systemImage: "doc.richtext",
                    tint: .red
                ) { PdfImportView() }
                ImportActionLink(
                    title: "Paste Plain Text",
                    subtitle: "Instant on-device parser — works offline.",
                    systemImage: "doc.plaintext",
                    tint: .green
                ) { PlainTextImportView() }
            } header: {
                Text("Add Recipes")
            }

            Section {
                ImportActionLink(
                    title: "Import Queue",
                    subtitle: "Active and past OCR batches — review, accept, retry.",
                    systemImage: "tray.full",
                    tint: .purple
                ) { ImportBatchesView() }
            } header: {
                Text("Review")
            } footer: {
                if !model.canUseCloudImport {
                    Text("AI imports (scan, link, PDF) need you to be signed in. Plain-text import works offline.")
                }
            }
        }
        .navigationTitle("Import")
        .navigationDestination(item: $route) { route in
            switch route {
            case .link(let url): LinkImportView(initialURL: url, autoStart: true)
            case .pdf(let url): PdfImportView(initialURL: url)
            case .images(let urls): ScanPagesView(sharedFileURLs: urls)
            case .text(let text): PlainTextImportView(initialText: text)
            }
        }
        .onAppear(perform: consumeShare)
        .onChange(of: model.pendingSharePayload) { _, _ in consumeShare() }
        .onChange(of: model.pendingSharedURL) { _, _ in consumeShare() }
    }

    /// Route a pending share exactly once, then clear it on the model.
    private func consumeShare() {
        if let payload = model.pendingSharePayload {
            model.pendingSharePayload = nil
            model.pendingSharedURL = nil
            switch payload.kind {
            case .link:
                route = .link(payload.value)
            case .pdf:
                if let url = payload.fileURLs.first ?? URL(string: payload.value) { route = .pdf(url) }
            case .images:
                let urls = payload.fileURLs.isEmpty ? [URL(string: payload.value)].compactMap { $0 } : payload.fileURLs
                if !urls.isEmpty { route = .images(urls) }
            case .text:
                // A shared "text" that is really a lone URL goes to the link importer.
                let trimmed = payload.value.trimmingCharacters(in: .whitespacesAndNewlines)
                if let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme), !trimmed.contains(" ") {
                    route = .link(trimmed)
                } else {
                    route = .text(payload.value)
                }
            }
            return
        }
        if let url = model.pendingSharedURL {
            model.pendingSharedURL = nil
            if url.isFileURL {
                route = url.pathExtension.lowercased() == "pdf" ? .pdf(url) : .images([url])
            } else if let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme) {
                route = .link(url.absoluteString)
            }
        }
    }
}

enum ImportRoute: Hashable, Identifiable {
    case link(String)
    case pdf(URL)
    case images([URL])
    case text(String)

    var id: String {
        switch self {
        case .link(let s): "link:\(s)"
        case .pdf(let u): "pdf:\(u.absoluteString)"
        case .images(let us): "images:\(us.map(\.absoluteString).joined(separator: ","))"
        case .text(let t): "text:\(t.hashValue)"
        }
    }
}

/// Card-style navigation row used by the hub.
struct ImportActionLink<Destination: View>: View {
    let title: String
    let subtitle: String
    let systemImage: String
    let tint: Color
    @ViewBuilder let destination: () -> Destination

    var body: some View {
        NavigationLink {
            destination()
        } label: {
            HStack(spacing: 14) {
                Image(systemName: systemImage)
                    .font(.title3)
                    .foregroundStyle(.white)
                    .frame(width: 40, height: 40)
                    .background(tint.gradient, in: RoundedRectangle(cornerRadius: 10))
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.body.weight(.semibold))
                    Text(subtitle).font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 4)
        }
    }
}

/// Paste-a-recipe importer using the on-device `RecipeTextParser` (offline).
struct PlainTextImportView: View {
    @Environment(AppModel.self) private var model

    @State private var rawText: String
    @State private var collectionSelection = ""
    @State private var editor: ImportDraftEditorState?
    @State private var draft: ParsedRecipeDraft?
    @State private var statusMessage: String?
    @State private var errorMessage: String?

    init(initialText: String = "") {
        _rawText = State(initialValue: initialText)
    }

    var body: some View {
        Form {
            Section {
                TextEditor(text: $rawText)
                    .frame(minHeight: 180)
                    .font(.callout)
                Button {
                    parse()
                } label: {
                    Label("Parse Recipe", systemImage: "doc.text.magnifyingglass")
                }
                .disabled(rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } header: {
                Text("Recipe Text")
            } footer: {
                Text("Paste a recipe with a title, an ingredients list, and steps. Parsing happens on this device.")
            }

            if let draft, editor != nil {
                Section("Destination") {
                    if model.collectionSummaries.isEmpty {
                        Text("Create a collection in Library first.").foregroundStyle(.secondary)
                    } else {
                        ImportCollectionPicker(selection: $collectionSelection)
                    }
                }
                ImportDraftEditorSections(state: Binding(get: { editor! }, set: { editor = $0 }), leftover: draft.leftover)
                Section {
                    Button(action: save) {
                        Label("Save to Library", systemImage: "tray.and.arrow.down")
                    }
                    .disabled(collectionSelection.isEmpty)
                }
            }

            if let statusMessage { Section { Label(statusMessage, systemImage: "checkmark.circle").foregroundStyle(.green) } }
            if let errorMessage { Section { Label(errorMessage, systemImage: "exclamationmark.triangle").foregroundStyle(.red) } }
        }
        .formStyle(.grouped)
        .navigationTitle("Paste Plain Text")
        .onAppear {
            if collectionSelection.isEmpty {
                collectionSelection = model.collectionSummaries.first { $0.ownerId == model.currentOwnerId }?.id ?? ""
            }
            if draft == nil, !rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { parse() }
        }
    }

    private func parse() {
        let parsed = RecipeTextParser.parse(rawText)
        draft = parsed
        editor = ImportDraftEditorState(draft: parsed)
        statusMessage = nil
        errorMessage = nil
    }

    private func save() {
        guard let draft, let editor, !collectionSelection.isEmpty else { return }
        do {
            let recipe = editor.recipe(from: draft, sourceUrl: nil)
            try ImportSaver.save(recipe, model: model, collectionId: collectionSelection)
            ImportSaver.syncSoon(model: model)
            statusMessage = "Saved “\(recipe.title)” (\(recipe.ingredients.count) ingredients, \(recipe.instructions.count) steps)."
            rawText = ""
            self.draft = nil
            self.editor = nil
        } catch {
            errorMessage = importErrorMessage(error)
        }
    }
}
