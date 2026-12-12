import CookYourBooksData
import CookYourBooksDomain
import CookYourBooksSync
import Observation
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit
#endif
#if canImport(VisionKit) && os(iOS)
import VisionKit
#endif

/// Bulk OCR capture: photograph / pick cookbook pages, order them, choose a
/// target cookbook, then upload + create the batch + kick the worker — parity
/// with web `ScanPagesPage` → `uploadBatch`. Lands on the batch board.
struct ScanPagesView: View {
    @Environment(AppModel.self) private var model

    @State private var pages: [ImportPreparedPage]
    @State private var batchName: String
    @State private var collectionSelection = ""
    @State private var sourceKind: ImportSourceKind
    private let sharedFileURLs: [URL]

    // Quick new cookbook
    @State private var newTitle = ""
    @State private var newAuthor = ""
    @State private var newIsbn = ""
    @State private var isbnBusy = false
    @State private var isbnMessage: String?
    @State private var isbnPhotoItem: PhotosPickerItem?
    @State private var lookedUp: BookMetadata?

    // OCR config
    @State private var ocrConfig: OcrBatchConfig?
    @State private var configLoaded = false
    @State private var savedModels: [SavedOcrModel] = []
    @State private var modelOverrideId = ""

    // Capture
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var showFileImporter = false
    @State private var showDocumentCamera = false
    @State private var isPreparing = false

    // Upload
    @State private var isUploading = false
    @State private var tracker = ImportUploadTracker()
    @State private var errorMessage: String?
    @State private var createdBatch: ImportBatchRoute?

    static let newCookbookTag = "__new_cookbook__"

    init(initialPages: [ImportPreparedPage] = [], sourceKind: ImportSourceKind = .images, suggestedName: String = "", sharedFileURLs: [URL] = []) {
        _pages = State(initialValue: initialPages)
        _sourceKind = State(initialValue: sourceKind)
        _batchName = State(initialValue: suggestedName)
        self.sharedFileURLs = sharedFileURLs
    }

    var body: some View {
        Form {
            captureSection
            pagesSection
            destinationSection
            if collectionSelection == Self.newCookbookTag { newCookbookSection }
            ocrSection
            uploadSection
        }
        .formStyle(.grouped)
        .navigationTitle("Scan Cookbook Pages")
        #if os(iOS)
        .toolbar {
            if !pages.isEmpty {
                ToolbarItem(placement: .primaryAction) { EditButton() }
            }
        }
        #endif
        .fileImporter(isPresented: $showFileImporter, allowedContentTypes: [.image], allowsMultipleSelection: true) { res in
            if case .success(let urls) = res { addFiles(urls) }
        }
        .onChange(of: photoItems) { _, items in
            guard !items.isEmpty else { return }
            addPhotoItems(items)
            photoItems = []
        }
        .onChange(of: isbnPhotoItem) { _, item in
            guard let item else { return }
            scanIsbn(from: item)
            isbnPhotoItem = nil
        }
        #if canImport(VisionKit) && os(iOS)
        .fullScreenCover(isPresented: $showDocumentCamera) {
            ImportDocumentCamera { images in
                showDocumentCamera = false
                addImageData(images)
            } onCancel: {
                showDocumentCamera = false
            }
            .ignoresSafeArea()
        }
        #endif
        .navigationDestination(item: $createdBatch) { route in
            ImportBatchDetailView(batchId: route.id)
        }
        .task {
            if collectionSelection.isEmpty {
                collectionSelection = model.collectionSummaries.first { $0.ownerId == model.currentOwnerId && $0.sourceType == SourceType.publishedBook.rawValue }?.id
                    ?? model.collectionSummaries.first { $0.ownerId == model.currentOwnerId }?.id
                    ?? Self.newCookbookTag
            }
            if !sharedFileURLs.isEmpty, pages.isEmpty { addFiles(sharedFileURLs) }
            await loadConfig()
        }
    }

    // MARK: Sections

    private var captureSection: some View {
        Section {
            #if canImport(VisionKit) && os(iOS)
            if VNDocumentCameraViewController.isSupported {
                Button {
                    showDocumentCamera = true
                } label: {
                    Label("Scan with Camera", systemImage: "doc.viewfinder")
                }
            }
            #endif
            PhotosPicker(selection: $photoItems, maxSelectionCount: 60, matching: .images) {
                Label("Choose from Photos", systemImage: "photo.on.rectangle.angled")
            }
            Button {
                showFileImporter = true
            } label: {
                Label("Choose Image Files…", systemImage: "folder")
            }
            if isPreparing {
                HStack { ProgressView().controlSize(.small); Text("Preparing pages…") }
            }
        } header: {
            Text("Add Pages")
        } footer: {
            Text("Shoot one recipe page per photo. Mark a page as “continues previous” when a recipe runs across a page break.")
        }
    }

    @ViewBuilder
    private var pagesSection: some View {
        if !pages.isEmpty {
            Section {
                ForEach(Array(pages.enumerated()), id: \.element.id) { index, page in
                    pageRow(index: index, page: page)
                }
                .onMove { pages.move(fromOffsets: $0, toOffset: $1) }
                .onDelete { pages.remove(atOffsets: $0) }
            } header: {
                HStack {
                    Text("\(pages.count) page\(pages.count == 1 ? "" : "s") · \(recipeCount) item\(recipeCount == 1 ? "" : "s")")
                    Spacer()
                    Button("Clear", role: .destructive) { pages.removeAll() }
                        .font(.caption)
                }
            }
        }
    }

    private func pageRow(index: Int, page: ImportPreparedPage) -> some View {
        HStack(spacing: 12) {
            ImportJPEGThumbnail(data: page.thumbJpeg)
                .frame(width: 48, height: 64)
                .clipShape(RoundedRectangle(cornerRadius: 4))
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(.secondary.opacity(0.3)))
            VStack(alignment: .leading, spacing: 2) {
                Text("Page \(index + 1)").font(.subheadline.weight(.medium))
                HStack(spacing: 6) {
                    if page.kind != .recipe {
                        Text(page.kind == .toc ? "Table of contents" : "Notes")
                    }
                    if page.joinsPrevious && index > 0 {
                        Label("Continues previous", systemImage: "arrow.turn.left.up")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer()
            Menu {
                Button {
                    pages[index].joinsPrevious.toggle()
                } label: {
                    Label(page.joinsPrevious ? "Start a New Recipe Here" : "Continues Previous Page", systemImage: "link")
                }
                .disabled(index == 0)
                Picker("Page Type", selection: Binding(get: { pages[index].kind }, set: { pages[index].kind = $0 })) {
                    Text("Recipe").tag(ImportPageKind.recipe)
                    Text("Table of Contents").tag(ImportPageKind.toc)
                    Text("Notes").tag(ImportPageKind.notes)
                }
                Divider()
                Button { move(index, by: -1) } label: { Label("Move Up", systemImage: "arrow.up") }
                    .disabled(index == 0)
                Button { move(index, by: 1) } label: { Label("Move Down", systemImage: "arrow.down") }
                    .disabled(index == pages.count - 1)
                Button(role: .destructive) { pages.remove(at: index) } label: { Label("Remove", systemImage: "trash") }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.button)
            .buttonStyle(.borderless)
            .fixedSize()
        }
    }

    private var destinationSection: some View {
        Section("Destination") {
            TextField("Batch name (e.g. the cookbook title)", text: $batchName)
            Picker("Cookbook", selection: $collectionSelection) {
                Text("New Cookbook…").tag(Self.newCookbookTag)
                ForEach(model.collectionSummaries.filter { $0.ownerId == model.currentOwnerId }) { c in
                    Text(c.title).tag(c.id)
                }
            }
        }
    }

    private var newCookbookSection: some View {
        Section {
            TextField("Title", text: $newTitle)
            TextField("Author", text: $newAuthor)
            HStack {
                TextField("ISBN", text: $newIsbn)
                #if os(iOS)
                    .keyboardType(.numbersAndPunctuation)
                #endif
                Button("Look Up") { lookupIsbn(newIsbn) }
                    .disabled(isbnBusy || ISBN.normalize(newIsbn) == nil)
            }
            PhotosPicker(selection: $isbnPhotoItem, matching: .images) {
                Label("Scan ISBN from Cover / Barcode Photo", systemImage: "barcode.viewfinder")
            }
            .disabled(isbnBusy || !model.canUseCloudImport)
            if isbnBusy { ProgressView().controlSize(.small) }
            if let isbnMessage { Text(isbnMessage).font(.footnote).foregroundStyle(.secondary) }
        } header: {
            Text("Quick New Cookbook")
        } footer: {
            Text("Book details come from Open Library. The ISBN photo scan reads digits with your Gemini key.")
        }
    }

    private var ocrSection: some View {
        Section {
            if !configLoaded {
                HStack { ProgressView().controlSize(.small); Text("Loading OCR settings…") }
            } else if let ocrConfig {
                LabeledContent("Model", value: ocrConfig.model.isEmpty ? "Default (\(OcrProvider(rawValue: ocrConfig.provider)?.label ?? ocrConfig.provider))" : ocrConfig.model)
                if ocrConfig.source == .household {
                    Text("Using your household's shared OCR key.").font(.caption).foregroundStyle(.secondary)
                }
                if !savedModels.isEmpty {
                    Picker("Run with", selection: $modelOverrideId) {
                        Text("Default settings").tag("")
                        ForEach(savedModels) { m in Text(m.displayName).tag(m.id) }
                    }
                }
            } else {
                Label("OCR isn't set up yet. Add a Gemini or OpenAI-compatible key in CookYourBooks on the web (Settings → OCR), then come back.", systemImage: "key")
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }
        } header: {
            Text("OCR")
        }
    }

    private var uploadSection: some View {
        Section {
            Button(action: upload) {
                HStack {
                    if isUploading { ProgressView().controlSize(.small) }
                    Label(uploadLabel, systemImage: "icloud.and.arrow.up")
                }
            }
            .disabled(!canUpload)
            if let progress = tracker.progress, isUploading {
                ProgressView(value: Double(progress.done), total: Double(max(progress.total, 1)))
            }
            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle").foregroundStyle(.red).font(.footnote)
            }
        } footer: {
            if !model.canUseCloudImport { Text(ImportSaveError.notSignedIn.localizedDescription) }
        }
    }

    // MARK: Derived

    private var recipeCount: Int {
        ImportPagePlanner.plan(pages.map(\.upload)).count
    }

    private var canUpload: Bool {
        !pages.isEmpty && !isUploading && !isPreparing && model.canUseCloudImport && ocrConfig != nil
            && (collectionSelection != Self.newCookbookTag || !newTitle.trimmingCharacters(in: .whitespaces).isEmpty)
    }

    private var uploadLabel: String {
        guard isUploading, let progress = tracker.progress else { return "Upload & Start OCR" }
        switch progress.phase {
        case .uploading: return "Uploading \(progress.done)/\(progress.total)…"
        case .finalizing: return "Creating batch…"
        case .kicking: return "Starting OCR…"
        case .done: return "Done"
        }
    }

    // MARK: Capture actions

    private func move(_ index: Int, by delta: Int) {
        let target = index + delta
        guard pages.indices.contains(index), pages.indices.contains(target) else { return }
        pages.swapAt(index, target)
    }

    private func addPhotoItems(_ items: [PhotosPickerItem]) {
        isPreparing = true
        Task {
            var datas: [Data] = []
            for item in items {
                if let d = try? await item.loadTransferable(type: Data.self) { datas.append(d) }
            }
            await prepareAndAppend(datas)
        }
    }

    private func addFiles(_ urls: [URL]) {
        isPreparing = true
        Task {
            let datas = urls.compactMap { try? ImportSharedFiles.readData(at: $0) }
            await prepareAndAppend(datas)
        }
    }

    private func addImageData(_ datas: [Data]) {
        isPreparing = true
        Task { await prepareAndAppend(datas) }
    }

    private func prepareAndAppend(_ datas: [Data]) async {
        let prepared = await Task.detached(priority: .userInitiated) {
            datas.compactMap { ImportImageProcessor.prepare(imageData: $0) }
        }.value
        pages.append(contentsOf: prepared)
        if prepared.count < datas.count {
            errorMessage = "\(datas.count - prepared.count) image(s) couldn't be read."
        }
        isPreparing = false
    }

    // MARK: ISBN

    private func lookupIsbn(_ raw: String) {
        guard let isbn = ISBN.normalize(raw) else { return }
        isbnBusy = true
        isbnMessage = nil
        Task {
            await performLookup(isbn)
            isbnBusy = false
        }
    }

    private func performLookup(_ isbn: String) async {
        do {
            newIsbn = isbn
            if let meta = await OpenLibrary.lookup(isbn: isbn) {
                lookedUp = meta
                if let t = meta.title, newTitle.isEmpty { newTitle = t }
                if let a = meta.author, newAuthor.isEmpty { newAuthor = a }
                if batchName.isEmpty, let t = meta.title { batchName = t }
                isbnMessage = "Found “\(meta.title ?? isbn)”\(meta.publicationYear.map { " (\($0))" } ?? "")."
            } else {
                isbnMessage = "No Open Library match for \(isbn). Enter the details by hand."
            }
        }
    }

    private func scanIsbn(from item: PhotosPickerItem) {
        isbnBusy = true
        isbnMessage = nil
        Task {
            defer { isbnBusy = false }
            do {
                guard let raw = try await item.loadTransferable(type: Data.self),
                      let prepared = await Task.detached(operation: { ImportImageProcessor.prepare(imageData: raw) }).value
                else {
                    isbnMessage = "Couldn't read that photo."
                    return
                }
                let result = try await model.supabaseClient.scanIsbn(imageBase64: prepared.fullJpeg.base64EncodedString())
                if let isbn = result.isbn {
                    await performLookup(isbn)
                } else {
                    isbnMessage = "No ISBN found in that photo. Try the barcode on the back cover."
                }
            } catch {
                isbnMessage = importErrorMessage(error)
            }
        }
    }

    // MARK: Upload

    private func loadConfig() async {
        guard model.canUseCloudImport else {
            configLoaded = true
            return
        }
        let client = model.supabaseClient
        async let cfg = try? client.getEffectiveOcrConfig()
        async let models = try? client.listSavedOcrModels()
        ocrConfig = await cfg
        savedModels = (await models) ?? []
        configLoaded = true
    }

    private func effectiveConfig() -> OcrBatchConfig? {
        guard var cfg = ocrConfig else { return nil }
        if let m = savedModels.first(where: { $0.id == modelOverrideId }) {
            cfg.provider = m.provider.rawValue
            cfg.model = m.model
            cfg.endpoint = m.endpoint == "default" ? nil : m.endpoint
            cfg.keyOwnerId = nil
        }
        return cfg
    }

    private func upload() {
        guard canUpload, let config = effectiveConfig(), let repo = model.repository else { return }
        isUploading = true
        errorMessage = nil
        Task {
            defer { isUploading = false }
            do {
                let owner = model.currentOwnerId
                var targetId: String? = collectionSelection
                var name = batchName.trimmingCharacters(in: .whitespacesAndNewlines)
                if collectionSelection == Self.newCookbookTag {
                    let title = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                    let cookbook = RecipeCollection.cookbook(
                        ownerId: owner,
                        title: title,
                        author: newAuthor.isEmpty ? nil : newAuthor,
                        isbn: ISBN.normalize(newIsbn),
                        publisher: lookedUp?.publisher,
                        publicationYear: lookedUp?.publicationYear
                    )
                    try repo.saveCollection(cookbook, ownerId: owner)
                    model.refreshOutboxCount()
                    targetId = cookbook.id
                    collectionSelection = cookbook.id
                    if name.isEmpty { name = title }
                }
                if name.isEmpty {
                    name = model.collectionSummaries.first { $0.id == targetId }?.title ?? "Scan \(Date().formatted(date: .abbreviated, time: .shortened))"
                }
                // import_batches.target_collection_id is an FK: make sure a freshly
                // created (outbox-pending) collection reaches the server first.
                if model.pendingOutboxCount > 0 {
                    while model.isSyncing { try? await Task.sleep(for: .milliseconds(200)) }
                    await model.syncNow()
                }
                let input = ImportBatchUploadInput(
                    ownerId: owner,
                    name: name,
                    targetCollectionId: targetId,
                    config: config,
                    sourceKind: sourceKind,
                    pages: pages.map(\.upload)
                )
                let tracker = self.tracker
                tracker.progress = nil
                let result = try await model.supabaseClient.uploadImportBatch(input, onProgress: { p in
                    Task { @MainActor in tracker.progress = p }
                })
                if let kickError = result.kickError {
                    errorMessage = kickError
                }
                ImportSharedFiles.remove(sharedFileURLs)
                pages.removeAll()
                createdBatch = ImportBatchRoute(id: result.batchId)
            } catch {
                errorMessage = importErrorMessage(error)
            }
        }
    }
}

struct ImportBatchRoute: Identifiable, Hashable {
    let id: String
}

/// Main-actor progress relay so the `@Sendable` upload callback never captures the view.
@Observable
@MainActor
final class ImportUploadTracker {
    var progress: ImportUploadProgress?
}

// MARK: - iOS document camera

#if canImport(VisionKit) && os(iOS)
/// `VNDocumentCameraViewController` wrapper returning one JPEG per scanned page.
struct ImportDocumentCamera: UIViewControllerRepresentable {
    let onFinish: @MainActor @Sendable ([Data]) -> Void
    let onCancel: @MainActor @Sendable () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onFinish: onFinish, onCancel: onCancel) }

    func makeUIViewController(context: Context) -> VNDocumentCameraViewController {
        let vc = VNDocumentCameraViewController()
        vc.delegate = context.coordinator
        return vc
    }

    func updateUIViewController(_ uiViewController: VNDocumentCameraViewController, context: Context) {}

    final class Coordinator: NSObject, VNDocumentCameraViewControllerDelegate, @unchecked Sendable {
        let onFinish: @MainActor @Sendable ([Data]) -> Void
        let onCancel: @MainActor @Sendable () -> Void

        init(onFinish: @escaping @MainActor @Sendable ([Data]) -> Void, onCancel: @escaping @MainActor @Sendable () -> Void) {
            self.onFinish = onFinish
            self.onCancel = onCancel
        }

        nonisolated func documentCameraViewController(_ controller: VNDocumentCameraViewController, didFinishWith scan: VNDocumentCameraScan) {
            var datas: [Data] = []
            for i in 0..<scan.pageCount {
                if let d = scan.imageOfPage(at: i).jpegData(compressionQuality: 0.9) { datas.append(d) }
            }
            let captured = datas
            let finish = self.onFinish
            MainActor.assumeIsolated {
                finish(captured)
            }
        }

        nonisolated func documentCameraViewControllerDidCancel(_ controller: VNDocumentCameraViewController) {
            let cancel = self.onCancel
            MainActor.assumeIsolated { cancel() }
        }

        nonisolated func documentCameraViewController(_ controller: VNDocumentCameraViewController, didFailWithError error: Error) {
            let cancel = self.onCancel
            MainActor.assumeIsolated { cancel() }
        }
    }
}
#endif
