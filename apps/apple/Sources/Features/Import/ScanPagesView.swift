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
    @State private var collectionSelection: String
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
    @State private var lookedUpIsbn: String?

    // OCR config
    @State private var ocrConfig: OcrBatchConfig?
    @State private var configLoaded = false
    @State private var savedModels: [SavedOcrModel] = []
    @State private var modelOverrideId = ""

    // Capture
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var showFileImporter = false
    @State private var showLiveScanner = false
    @State private var showDocumentCamera = false
    @State private var isPreparing = false
    /// Lifted from the organizer so a Rotate All in flight blocks upload (an
    /// upload would otherwise snapshot half-rotated pages and then clear them).
    @State private var isRotating = false
    @State private var preparation: Task<Void, Never>?
    @State private var uploadTask: Task<Void, Never>?

    // Upload
    @State private var isUploading = false
    @State private var tracker = ImportUploadTracker()
    @State private var errorMessage: String?
    @State private var createdBatch: ImportBatchRoute?

    private static let maxPages = 200
    private static let maxPreparedBytes = 96 * 1024 * 1024

    static let newCookbookTag = "__new_cookbook__"

    init(
        initialPages: [ImportPreparedPage] = [],
        sourceKind: ImportSourceKind = .images,
        suggestedName: String = "",
        sharedFileURLs: [URL] = [],
        initialCollectionId: String? = nil
    ) {
        _pages = State(initialValue: initialPages)
        _sourceKind = State(initialValue: sourceKind)
        _batchName = State(initialValue: suggestedName)
        _collectionSelection = State(initialValue: initialCollectionId ?? "")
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
        .fileImporter(isPresented: $showFileImporter, allowedContentTypes: [.image], allowsMultipleSelection: true) { res in
            switch res {
            case .success(let urls): addFiles(urls)
            case .failure(let error): errorMessage = importErrorMessage(error)
            }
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
        #if os(iOS)
        .fullScreenCover(isPresented: $showLiveScanner) {
            LiveCameraScannerView(
                maxShots: max(0, Self.maxPages - pages.count),
                maxBytes: max(0, remainingBytes),
                onDone: { captured in
                    showLiveScanner = false
                    appendPrepared(captured, requested: captured.count)
                },
                onCancel: {
                    showLiveScanner = false
                },
                onFallbackToDocumentScanner: {
                    showLiveScanner = false
                    #if canImport(VisionKit)
                    if VNDocumentCameraViewController.isSupported {
                        showDocumentCamera = true
                    }
                    #endif
                }
            )
        }
        #endif
        #if canImport(VisionKit) && os(iOS)
        .fullScreenCover(isPresented: $showDocumentCamera) {
            ImportDocumentCamera { prepared, count in
                showDocumentCamera = false
                appendPrepared(prepared, requested: count)
            } onCancel: { message in
                showDocumentCamera = false
                if let message { errorMessage = message }
            }
            .ignoresSafeArea()
        }
        #endif
        .navigationDestination(item: $createdBatch) { route in
            ImportBatchDetailView(batchId: route.id, initialMessage: route.kickError)
        }
        .task(id: model.currentOwnerId) {
            if collectionSelection.isEmpty {
                collectionSelection = model.collectionSummaries.first { $0.ownerId == model.currentOwnerId && $0.sourceType == SourceType.publishedBook.rawValue }?.id
                    ?? model.collectionSummaries.first { $0.ownerId == model.currentOwnerId }?.id
                    ?? Self.newCookbookTag
            }
            if !sharedFileURLs.isEmpty, pages.isEmpty,
               sharedFileURLs.contains(where: { ImportSharedFiles.validatedFile($0) != nil }) {
                addFiles(sharedFileURLs, shared: true)
            }
            await loadConfig()
        }
        .onDisappear {
            preparation?.cancel()
            uploadTask?.cancel()
        }
    }

    // MARK: Sections

    private var captureSection: some View {
        Section {
            #if os(iOS)
            Button {
                showLiveScanner = true
            } label: {
                Label("Rapid Book Scanner (Volume Buttons)", systemImage: "camera.viewfinder")
                    .font(.body.weight(.semibold))
            }
            .disabled(atCapacity)
            #if canImport(VisionKit)
            if VNDocumentCameraViewController.isSupported {
                Button {
                    showDocumentCamera = true
                } label: {
                    Label("Auto-Crop Document Scanner", systemImage: "doc.viewfinder")
                }
                .disabled(atCapacity)
            }
            #endif
            #endif
            if atCapacity {
                Text("This batch is full (\(Self.maxPages) pages or \(Self.maxPreparedBytes / (1024 * 1024)) MB). Upload it, or remove pages, to add more.")
                    .font(.footnote)
                    .foregroundStyle(Color.orange)
            }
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
            #if os(iOS)
            Text("Use the Rapid Book Scanner to shoot page after page: press Volume Down for a new recipe, Volume Up to continue the last recipe, or tap recent thumbnails to zoom and re-tag.")
            #else
            Text("Pick cookbook page photos, organize them into recipe groups, and tag Contents or Notes pages before uploading.")
            #endif
        }
        .disabled(isPreparing || isUploading || isRotating)
    }

    @ViewBuilder
    private var pagesSection: some View {
        if !pages.isEmpty {
            LocalPageOrganizerSection(pages: $pages, isRotating: $isRotating, disabled: isPreparing || isUploading)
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
            } else if model.canUseCloudImport {
                OcrSetupGuideRows {
                    Task { await loadConfig() }
                }
            } else {
                Text(ImportSaveError.notSignedIn.localizedDescription).font(.footnote).foregroundStyle(.secondary)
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
        !pages.isEmpty && !collectionSelection.isEmpty && !isUploading && !isPreparing && !isRotating
            && model.canUseCloudImport && ocrConfig != nil
            && (collectionSelection != Self.newCookbookTag || !newTitle.trimmingCharacters(in: .whitespaces).isEmpty)
    }

    private var uploadLabel: String {
        guard isUploading, let progress = tracker.progress else {
            return pages.isEmpty ? "Upload & Start OCR" : "Upload & Start OCR (\(recipeCount) \(recipeCount == 1 ? "group" : "groups"))"
        }
        switch progress.phase {
        case .uploading: return "Uploading \(progress.done)/\(progress.total)…"
        case .finalizing: return "Creating batch…"
        case .kicking: return "Starting OCR…"
        case .done: return "Done"
        }
    }

    // MARK: Capture actions

    private func addPhotoItems(_ items: [PhotosPickerItem]) {
        prepare(count: items.count) { index in
            let item = items[index]
            guard let data = try? await item.loadTransferable(type: Data.self) else { return nil }
            return await Task.detached(priority: .userInitiated) {
                autoreleasepool { ImportImageProcessor.prepare(imageData: data) }
            }.value
        }
    }

    private func addFiles(_ urls: [URL], shared: Bool = false) {
        prepare(count: urls.count, sharedFiles: shared ? urls : []) { index in
            let url = urls[index]
            return await Task.detached(priority: .userInitiated) {
                autoreleasepool { ImportImageProcessor.prepare(fileURL: url) }
            }.value
        }
    }

    private func prepare(
        count: Int, sharedFiles: [URL] = [], load: @escaping @MainActor (Int) async -> ImportPreparedPage?
    ) {
        guard !isPreparing, !isUploading else { return }
        isPreparing = true
        errorMessage = nil
        preparation = Task {
            defer { isPreparing = false }
            var prepared: [ImportPreparedPage] = []
            var available = remainingBytes
            for index in 0..<min(count, max(0, Self.maxPages - pages.count)) {
                guard !Task.isCancelled else { return }
                guard let page = await load(index) else { continue }
                available -= page.fullJpeg.count + page.thumbJpeg.count
                guard available >= 0 else { break }
                prepared.append(page)
            }
            guard !Task.isCancelled else { return }
            appendPrepared(prepared, requested: count)
            if prepared.count == count { ImportSharedFiles.remove(sharedFiles) }
        }
    }

    private var remainingBytes: Int {
        Self.maxPreparedBytes - pages.reduce(0) { $0 + $1.fullJpeg.count + $1.thumbJpeg.count }
    }

    /// No room for another page (count or bytes) — capture is disabled.
    private var atCapacity: Bool {
        pages.count >= Self.maxPages || remainingBytes <= 0
    }

    private func appendPrepared(_ prepared: [ImportPreparedPage], requested: Int) {
        var added = 0
        var available = remainingBytes
        let hadPages = !pages.isEmpty
        for (idx, var page) in prepared.prefix(max(0, Self.maxPages - pages.count)).enumerated() {
            available -= page.fullJpeg.count + page.thumbJpeg.count
            guard available >= 0 else { break }
            if !hadPages && idx == 0 {
                page.joinsPrevious = false
            }
            pages.append(page)
            added += 1
        }
        errorMessage = added < requested
            ? "Added \(added) of \(requested) images. Some could not be read or exceeded the scan size limit."
            : nil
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
        newIsbn = isbn
        let metadata = await OpenLibrary.lookup(isbn: isbn)
        guard !Task.isCancelled, ISBN.normalize(newIsbn) == isbn else { return }
        lookedUp = metadata
        lookedUpIsbn = metadata == nil ? nil : isbn
        if let meta = metadata {
            if let title = meta.title, newTitle.isEmpty { newTitle = title }
            if let author = meta.author, newAuthor.isEmpty { newAuthor = author }
            if batchName.isEmpty, let title = meta.title { batchName = title }
            isbnMessage = "Found “\(meta.title ?? isbn)”\(meta.publicationYear.map { " (\($0))" } ?? "")."
        } else {
            isbnMessage = "No Open Library match for \(isbn). Enter the details by hand."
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
            ocrConfig = nil
            configLoaded = true
            return
        }
        let client = model.supabaseClient
        async let cfg = try? client.effectiveOcrConfigWithDeviceFallback()
        async let models = try? client.listSavedOcrModels()
        let (config, choices) = await (cfg, models)
        guard !Task.isCancelled else { return }
        ocrConfig = config.flatMap { $0.isConfigured ? $0 : nil }
        savedModels = choices ?? []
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
        guard canUpload, let config = effectiveConfig() else { return }
        guard let repo = model.repository else {
            errorMessage = ImportSaveError.noLibrary.localizedDescription
            return
        }
        isUploading = true
        errorMessage = nil
        let capturedPages = pages.map(\.upload)
        let selection = collectionSelection
        uploadTask = Task {
            defer { isUploading = false }
            do {
                let owner = model.currentOwnerId
                var targetId = selection
                var name = batchName.trimmingCharacters(in: .whitespacesAndNewlines)
                if selection == Self.newCookbookTag {
                    let isbn = ISBN.normalize(newIsbn)
                    let metadata = isbn == lookedUpIsbn ? lookedUp : nil
                    let title = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                    let cookbook = RecipeCollection.cookbook(
                        ownerId: owner,
                        title: title,
                        author: newAuthor.isEmpty ? nil : newAuthor,
                        isbn: isbn,
                        publisher: metadata?.publisher,
                        publicationYear: metadata?.publicationYear
                    )
                    try repo.saveCollection(cookbook, ownerId: owner)
                    model.refreshOutboxCount()
                    targetId = cookbook.id
                    collectionSelection = cookbook.id
                    if name.isEmpty { name = title }
                }
                guard let destination = try repo.fetchCollectionRecord(id: targetId),
                      !destination.deleted, destination.ownerId == owner else {
                    throw ImportSaveError.collectionNotWritable
                }
                if name.isEmpty {
                    name = model.collectionSummaries.first { $0.id == targetId }?.title ?? "Scan \(Date().formatted(date: .abbreviated, time: .shortened))"
                }
                // import_batches.target_collection_id is an FK: make sure a freshly
                // created (outbox-pending) collection reaches the server first.
                if model.pendingOutboxCount > 0 {
                    while model.isSyncing { try await Task.sleep(for: .milliseconds(200)) }
                    await model.syncNow()
                }
                try Task.checkCancellation()
                guard owner == model.currentOwnerId else { throw ImportSaveError.notSignedIn }
                // Multi-page batches upload group-first: every page gets its
                // own `import_items` row, then the planned groups are
                // finalized server-side. Continuation pages thereby have real
                // DISCARDED rows that `import_split_item` can revive, so a
                // later Ungroup never loses them.
                let groupFirst = capturedPages.count > 1
                let input = ImportBatchUploadInput(
                    ownerId: owner,
                    name: name,
                    targetCollectionId: targetId,
                    config: config,
                    sourceKind: sourceKind,
                    pages: capturedPages,
                    awaitGrouping: groupFirst
                )
                let tracker = self.tracker
                tracker.progress = nil
                let client = model.supabaseClient
                let result = try await client.uploadImportBatch(input, onProgress: { p in
                    Task { @MainActor in tracker.progress = p }
                })
                // The batch exists from here on: pages are safely uploaded.
                ImportSharedFiles.remove(sharedFileURLs)
                pages.removeAll()
                var notice = result.kickError
                if groupFirst {
                    notice = await Self.finalizeGroupFirst(
                        client: client, batchId: result.batchId, pages: capturedPages, itemIds: result.itemIds
                    )
                }
                guard !Task.isCancelled else { return }
                createdBatch = ImportBatchRoute(id: result.batchId, kickError: notice)
            } catch {
                if !Task.isCancelled { errorMessage = importErrorMessage(error) }
            }
        }
    }
}

extension ScanPagesView {
    /// Release a group-first batch: finalize the capture-time grouping
    /// (`ImportPagePlanner`'s leader + continuations, one item id per page)
    /// and kick the worker. Returns a notice for the batch board on failure —
    /// the pages are uploaded either way, and an unfinalized batch can still
    /// be organized and started from the board.
    static func finalizeGroupFirst(
        client: SupabaseClient, batchId: String, pages: [ImportPageUpload], itemIds: [String]
    ) async -> String? {
        guard itemIds.count == pages.count else {
            return "Pages uploaded. Open Organize to group them and start OCR."
        }
        let groups = ImportPagePlanner.plan(pages).map { entry in
            [itemIds[entry.leaderIndex]] + entry.extraIndices.map { itemIds[$0] }
        }
        do {
            try await client.finalizeImportGrouping(batchId: batchId, groups: groups)
        } catch {
            return "Pages uploaded, but OCR couldn't start: \(importErrorMessage(error)) Open Organize to group them and start OCR."
        }
        do {
            try await client.kickOcr(batchId: batchId)
        } catch {
            return importErrorMessage(error)
        }
        return nil
    }
}

struct ImportBatchRoute: Identifiable, Hashable {
    let id: String
    let kickError: String?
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
    let onFinish: @MainActor @Sendable ([ImportPreparedPage], Int) -> Void
    let onCancel: @MainActor @Sendable (String?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onFinish: onFinish, onCancel: onCancel) }

    func makeUIViewController(context: Context) -> VNDocumentCameraViewController {
        let vc = VNDocumentCameraViewController()
        vc.delegate = context.coordinator
        return vc
    }

    func updateUIViewController(_ uiViewController: VNDocumentCameraViewController, context: Context) {}

    final class Coordinator: NSObject, VNDocumentCameraViewControllerDelegate, @unchecked Sendable {
        let onFinish: @MainActor @Sendable ([ImportPreparedPage], Int) -> Void
        let onCancel: @MainActor @Sendable (String?) -> Void

        init(onFinish: @escaping @MainActor @Sendable ([ImportPreparedPage], Int) -> Void,
             onCancel: @escaping @MainActor @Sendable (String?) -> Void) {
            self.onFinish = onFinish
            self.onCancel = onCancel
        }

        nonisolated func documentCameraViewController(_ controller: VNDocumentCameraViewController, didFinishWith scan: VNDocumentCameraScan) {
            let count = scan.pageCount
            var pages: [ImportPreparedPage] = []
            var bytes = 0
            for index in 0..<min(count, 120) {
                let page = autoreleasepool {
                    scan.imageOfPage(at: index).jpegData(compressionQuality: 0.9)
                        .flatMap { ImportImageProcessor.prepare(imageData: $0) }
                }
                guard let page else { continue }
                bytes += page.fullJpeg.count + page.thumbJpeg.count
                guard bytes <= 48 * 1024 * 1024 else { break }
                pages.append(page)
            }
            let prepared = pages
            Task { @MainActor in onFinish(prepared, count) }
        }

        nonisolated func documentCameraViewControllerDidCancel(_ controller: VNDocumentCameraViewController) {
            Task { @MainActor in onCancel(nil) }
        }

        nonisolated func documentCameraViewController(_ controller: VNDocumentCameraViewController, didFailWithError error: Error) {
            let message = error.localizedDescription
            Task { @MainActor in onCancel(message) }
        }
    }
}
#endif
