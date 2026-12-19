import CookYourBooksDomain
import CookYourBooksSync
import SwiftUI

/// Import entry point: quick-action cards for every import flow, and the
/// router for content handed over by the Share Extension
/// (`model.pendingSharePayload` / `model.pendingSharedURL`).
struct ImportHubView: View {
    @Environment(AppModel.self) private var model
    @State private var route: ImportRoute?
    @Environment(\.scenePhase) private var scenePhase

    @State private var ocrConfigured: Bool?

    var body: some View {
        List {
            if ocrConfigured == false {
                Section {
                    OcrSetupGuideRows {
                        ocrConfigured = true
                    }
                }
            }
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
                ImportActionLink(
                    title: "Background Activity",
                    subtitle: "Live monitor for OCR, rewrites, remixes, and cover jobs.",
                    systemImage: "waveform.path.ecg",
                    tint: .teal
                ) { ActivityView() }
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
        .onAppear {
            consumeShare()
            // Popping back from Advanced setup may have added a key.
            if ocrConfigured == false {
                Task { ocrConfigured = await OcrSetupState.isConfigured(model: model) ?? ocrConfigured }
            }
        }
        .task(id: model.currentOwnerId) {
            ocrConfigured = await OcrSetupState.isConfigured(model: model)
        }
        .onChange(of: model.pendingSharePayload) { _, _ in consumeShare() }
        .onChange(of: model.pendingSharedURL) { _, _ in consumeShare() }
        #if os(iOS)
        .onChange(of: model.selectedIOSTab) { _, _ in consumeShare() }
        #endif
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                consumeShare()
                // Returning from Google AI Studio / Settings may have added a key.
                if ocrConfigured == false {
                    Task { ocrConfigured = await OcrSetupState.isConfigured(model: model) ?? ocrConfigured }
                }
            }
        }
        .onChange(of: route) { old, value in
            if old != value {
                switch old {
                case .pdf(let url): ImportSharedFiles.remove([url])
                case .images(let urls): ImportSharedFiles.remove(urls)
                default: break
                }
            }
            if value == nil { consumeShare() }
        }
    }

    /// Route a pending share exactly once, then clear it on the model.
    private func consumeShare() {
        #if os(iOS)
        guard model.selectedIOSTab == .importHub else { return }
        #endif
        if let payload = model.pendingSharePayload {
            model.pendingSharePayload = nil
            model.pendingSharedURL = nil
            switch payload.kind {
            case .link, .text:
                route = textRoute(payload.value)
            case .pdf:
                if let file = payload.fileURLs.first.flatMap(ImportSharedFiles.validatedFile) { route = .pdf(file) }
            case .images:
                let files = payload.fileURLs.compactMap(ImportSharedFiles.validatedFile)
                if !files.isEmpty { route = .images(files) }
            }
            return
        }
        if let url = model.pendingSharedURL {
            model.pendingSharedURL = nil
            if let file = ImportSharedFiles.validatedFile(url) {
                route = file.pathExtension.lowercased() == "pdf" ? .pdf(file) : .images([file])
            } else if let link = importWebURL(url.absoluteString) {
                route = .link(link.absoluteString)
            }
            return
        }

        guard route == nil else { return }
        for pending in ImportSharedFiles.pending() {
            let manifest = pending.folder.appendingPathComponent("share.json")
            switch pending.share.kind {
            case "link", "text":
                if let value = pending.share.values.first { route = textRoute(value) }
            case "pdf", "images":
                let files = pending.share.values.compactMap { name -> URL? in
                    guard !name.isEmpty, name == (name as NSString).lastPathComponent else { return nil }
                    return ImportSharedFiles.validatedFile(pending.folder.appendingPathComponent(name))
                }
                if files.count == pending.share.values.count, let first = files.first {
                    route = pending.share.kind == "pdf" ? .pdf(first) : .images(files)
                }
            default: break
            }
            if let route {
                switch route {
                case .link, .text: try? FileManager.default.removeItem(at: pending.folder)
                case .pdf, .images: try? FileManager.default.removeItem(at: manifest)
                }
                return
            }
        }
    }

    private func textRoute(_ value: String) -> ImportRoute {
        if let link = importWebURL(value) { return .link(link.absoluteString) }
        return .text(value)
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

            if let draft, let currentEditor = editor {
                Section("Destination") {
                    if !model.collectionSummaries.contains { $0.ownerId == model.currentOwnerId } {
                        Text("Create a collection in Library first.").foregroundStyle(.secondary)
                    } else {
                        ImportCollectionPicker(selection: $collectionSelection)
                    }
                }
                ImportDraftEditorSections(state: Binding(get: { editor ?? currentEditor }, set: { editor = $0 }), leftover: draft.leftover)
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
