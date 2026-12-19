import CookYourBooksData
import CookYourBooksDomain
import CookYourBooksSync
import Foundation
import SwiftUI

/// Data, privacy & danger zone: library export, sync maintenance, the
/// interaction-signal opt-out (`ProductImprovementSection`) and account
/// deletion (`DangerZoneSection`).
struct DangerZoneView: View {
    @Environment(AppModel.self) private var model

    // Export
    @State private var exportJSONURL: URL?
    @State private var exportMarkdownURL: URL?
    @State private var exporting = false
    @State private var exportSummary: String?

    // Maintenance
    @State private var maintenanceMessage: String?
    @State private var confirmResync = false
    @State private var resyncing = false

    // Privacy
    @State private var shareSignals = true
    @State private var signalsLoaded = false
    @State private var signalsLoading = false
    @State private var signalsSaving = false

    // Image cache
    @State private var imageCacheBytes: Int64?
    @State private var clearingImageCache = false

    // OCR uploaded images
    @State private var confirmOcrDelete = false
    @State private var deletingOcrImages = false
    @State private var ocrDeleteResult: String?
    @State private var ocrDeleteError: String?

    // Delete account
    @State private var showDeleteSheet = false

    @State private var error: String?

    private var isOffline: Bool { model.session?.accessToken.isEmpty != false }

    var body: some View {
        Form {
            if let error { Section { SettingsMessage(text: error) } }

            exportSection
            maintenanceSection
            if !isOffline {
                ocrStorageSection
                privacySection
                deleteSection
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Data & Privacy")
        .settingsInlineTitle()
        .task {
            imageCacheBytes = await ImageCache.shared.diskUsageBytes()
            await loadSignals()
        }
        .refreshable { await loadSignals() }
        .confirmationDialog("Force a full resync?", isPresented: $confirmResync, titleVisibility: .visible) {
            Button("Resync Everything") { Task { await forceFullResync() } }
        } message: {
            Text("Clears this device's sync watermarks and downloads your library and any shared household content. Sync tries to upload pending changes first and keeps any changes still queued.")
        }
        .confirmationDialog("Delete all uploaded OCR images?", isPresented: $confirmOcrDelete, titleVisibility: .visible) {
            Button("Delete All Uploaded Images", role: .destructive) { Task { await deleteOcrImages() } }
        } message: {
            Text("This permanently removes every page photo you've uploaded for OCR import. Recipes already in your library stay; you won't be able to re-run OCR on those pages.")
        }
        .sheet(isPresented: $showDeleteSheet) {
            DeleteAccountSheet()
        }
    }

    // MARK: - Export

    @ViewBuilder
    private var exportSection: some View {
        Section {
            Button {
                Task { await prepareExports() }
            } label: {
                HStack {
                    Label(exportJSONURL == nil ? "Prepare Library Export" : "Refresh Export", systemImage: "shippingbox")
                    if exporting {
                        Spacer()
                        ProgressView().controlSize(.small)
                    }
                }
            }
            .disabled(exporting || resyncing || model.repository == nil)

            if let exportSummary {
                Text(exportSummary).font(.caption).foregroundStyle(.secondary)
            }
            if let url = exportJSONURL {
                ShareLink(item: url) {
                    Label("Share JSON (\(fileSize(url)))", systemImage: "curlybraces")
                }
            }
            if let url = exportMarkdownURL {
                ShareLink(item: url) {
                    Label("Share Markdown (\(fileSize(url)))", systemImage: "doc.richtext")
                }
            }
        } header: {
            Text("Export your library")
        } footer: {
            Text("Export your local library as one Markdown document or as JSON for recipe import with the CookYourBooks CLI.")
        }
    }

    private func fileSize(_ url: URL) -> String {
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
        return SettingsFormat.bytes(size)
    }

    private func prepareExports() async {
        guard let repo = model.repository, !exporting, !resyncing else { return }
        exporting = true
        error = nil
        defer { exporting = false }
        let ownerId = model.currentOwnerId
        do {
            let worker = Task.detached(priority: .userInitiated) {
                try LibraryExport.write(repository: repo, ownerId: ownerId)
            }
            let result = try await withTaskCancellationHandler {
                try await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard model.currentOwnerId == ownerId, model.repository === repo, !Task.isCancelled else {
                try? FileManager.default.removeItem(at: result.json.deletingLastPathComponent())
                return
            }
            exportJSONURL = result.json
            exportMarkdownURL = result.markdown
            exportSummary = "\(result.collections) collections · \(result.recipes) recipes"
        } catch is CancellationError {
            return
        } catch {
            self.error = "Export failed: \(supabaseUserMessage(error))"
        }
    }

    // MARK: - Maintenance

    @ViewBuilder
    private var maintenanceSection: some View {
        Section {
            LabeledContent("Pending uploads", value: "\(model.pendingOutboxCount)")
            Button {
                confirmResync = true
            } label: {
                Label("Force Full Resync", systemImage: "arrow.clockwise.icloud")
            }
            .disabled(isOffline || model.isSyncing || resyncing || exporting || model.repository == nil)
            Button {
                checkpoint()
            } label: {
                Label("Checkpoint Database (WAL)", systemImage: "externaldrive.badge.checkmark")
            }
            .disabled(model.database == nil || model.isSyncing || resyncing)
            Button {
                Task { await clearImageCache() }
            } label: {
                LabeledContent {
                    if clearingImageCache {
                        ProgressView().controlSize(.small)
                    } else if let imageCacheBytes {
                        Text(SettingsFormat.bytes(imageCacheBytes))
                    }
                } label: {
                    Label("Clear Cover Image Cache", systemImage: "photo.on.rectangle.angled")
                }
            }
            .disabled(clearingImageCache)
            if let maintenanceMessage {
                Text(maintenanceMessage).font(.caption).foregroundStyle(.secondary)
            }
        } header: {
            Text("Sync & storage maintenance")
        }
    }

    private func checkpoint() {
        do {
            try model.database?.checkpoint()
            maintenanceMessage = "WAL checkpoint complete."
        } catch {
            maintenanceMessage = "Checkpoint failed: \(error.localizedDescription)"
        }
    }

    /// Resets every own + household pull watermark so the next cycle starts from
    /// an empty keyset cursor — which routes through the `library-snapshot`
    /// full pull, exactly like a brand-new device.
    private func forceFullResync() async {
        guard let repo = model.repository, !isOffline, !resyncing, !exporting else { return }
        let ownerId = model.currentOwnerId
        resyncing = true
        defer { resyncing = false }
        do {
            try await model.waitForCurrentSync()
            guard model.currentOwnerId == ownerId else { return }
            for topic in SyncTopics.own(ownerId: ownerId) {
                try repo.saveSyncState(SyncStateRecord(topic: topic))
            }
            try repo.resetHouseholdWatermarks(ownerId: ownerId)
            maintenanceMessage = "Watermarks cleared — resyncing…"
            await model.syncNow()
            if let err = model.lastSyncError {
                maintenanceMessage = "Resync finished with an error: \(err)"
            } else if let r = model.lastSyncReport {
                let mode = r.usedSnapshot ? "Full snapshot" : "Full download by pages"
                maintenanceMessage = "\(mode) downloaded \(r.collectionsPulled) collections and \(r.recipesPulled) recipes (\(SettingsFormat.bytes(Int64(r.bytesPulled))))."
            }
        } catch {
            maintenanceMessage = "Resync failed: \(error.localizedDescription)"
        }
    }

    private func clearImageCache() async {
        clearingImageCache = true
        defer { clearingImageCache = false }
        await ImageCache.shared.removeAll()
        imageCacheBytes = await ImageCache.shared.diskUsageBytes()
        maintenanceMessage = "Cover image cache cleared. Covers re-download as you browse."
    }

    // MARK: - OCR uploaded images

    /// Port of web `OcrStorageSection`: wipes the `imports` bucket objects for
    /// every import item while keeping the account, the drafts' text, and any
    /// recipes already promoted into the library.
    @ViewBuilder
    private var ocrStorageSection: some View {
        Section {
            Button(role: .destructive) {
                ocrDeleteResult = nil
                ocrDeleteError = nil
                confirmOcrDelete = true
            } label: {
                if deletingOcrImages {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text("Deleting uploaded images…")
                    }
                } else {
                    Label("Delete Uploaded OCR Page Images…", systemImage: "photo.badge.minus")
                }
            }
            .disabled(deletingOcrImages || exporting || resyncing)
            if let ocrDeleteResult {
                SettingsMessage(text: ocrDeleteResult, kind: .success)
            }
            if let ocrDeleteError {
                SettingsMessage(text: ocrDeleteError)
            }
        } header: {
            Text("OCR uploaded images")
        } footer: {
            Text("Delete every source image you've uploaded for OCR import — recipes already in your library stay, only the source pictures go away.")
        }
    }

    private func deleteOcrImages() async {
        guard !isOffline, !deletingOcrImages else { return }
        deletingOcrImages = true
        ocrDeleteResult = nil
        ocrDeleteError = nil
        defer { deletingOcrImages = false }
        do {
            let removed = try await model.supabaseClient.clearAllMyImportStorage()
            await model.syncNow()
            ocrDeleteResult = "Removed \(removed) bucket \(removed == 1 ? "object" : "objects")."
        } catch {
            ocrDeleteError = supabaseUserMessage(error)
        }
    }

    // MARK: - Privacy

    @ViewBuilder
    private var privacySection: some View {
        Section {
            if signalsLoaded {
                Toggle(isOn: Binding(
                    get: { shareSignals },
                    set: { newValue in Task { await saveSignals(newValue) } }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Help improve search & suggestions")
                        Text("Shares which search results you open and which nutrition or tag suggestions you accept or correct. The service retains this data for 180 days.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .disabled(signalsLoading || signalsSaving)
            } else if signalsLoading {
                ProgressView()
            } else {
                Button("Load Preference") { Task { await loadSignals() } }
            }
        } header: {
            Text("Product improvement")
        } footer: {
            Text("This is an account-level setting — turning it off here applies on every device.")
        }
    }

    private func loadSignals() async {
        guard !isOffline, !signalsLoading, !signalsSaving else { return }
        signalsLoading = true
        defer { signalsLoading = false }
        do {
            guard let value = try await model.supabaseClient.fetchShareInteractionSignals() else {
                throw SupabaseError.invalidResponse("Your product improvement preference is unavailable.")
            }
            shareSignals = value
            signalsLoaded = true
            error = nil
        } catch {
            self.error = supabaseUserMessage(error)
        }
    }

    private func saveSignals(_ enabled: Bool) async {
        guard signalsLoaded, !signalsSaving, !signalsLoading, !isOffline else { return }
        let previous = shareSignals
        shareSignals = enabled
        signalsSaving = true
        error = nil
        defer { signalsSaving = false }
        do {
            try await model.supabaseClient.setShareInteractionSignals(enabled)
        } catch {
            shareSignals = previous
            self.error = supabaseUserMessage(error)
        }
    }

    // MARK: - Delete account

    @ViewBuilder
    private var deleteSection: some View {
        Section {
            Button(role: .destructive) {
                showDeleteSheet = true
            } label: {
                Label("Delete Account…", systemImage: "trash")
            }
            .disabled(exporting || resyncing)
        } header: {
            Text("Danger zone")
        } footer: {
            Text("Permanently deletes your account, library, household membership, and sync data. The audit log retains entries with the account link removed. Household owners with other active members must transfer ownership first.")
        }
    }
}

// MARK: - Delete account sheet

private struct DeleteAccountSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var typed = ""
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text("This permanently deletes your CookYourBooks account, library, cooking history, household membership, and usage records. Other members keep recipes they already forked.")
                        .font(.callout)
                }
                Section {
                    TextField("Type DELETE", text: $typed)
                        .settingsPlainInput()
                } header: {
                    Text("Type DELETE to confirm")
                }
                if let error { Section { SettingsMessage(text: error) } }
                Section {
                    Button(role: .destructive) {
                        Task { await deleteAccount() }
                    } label: {
                        HStack {
                            Spacer()
                            if busy { ProgressView().controlSize(.small) }
                            Text(busy ? "Deleting…" : "Delete My Account Forever")
                            Spacer()
                        }
                    }
                    .disabled(typed != "DELETE" || busy)
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Delete Account")
            .settingsInlineTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(busy)
                }
            }
        }
        .interactiveDismissDisabled(busy)
        #if os(macOS)
        .frame(minWidth: 440, minHeight: 360)
        #endif
    }

    private func deleteAccount() async {
        guard typed == "DELETE", !busy, let session = model.session, !session.accessToken.isEmpty else { return }
        let ownerId = session.userId
        let database = model.database
        busy = true
        error = nil
        defer { busy = false }
        do {
            try await model.supabaseClient.deleteMyAccount()
        } catch {
            self.error = supabaseUserMessage(error)
            return
        }
        // The server-side deletion has committed. Drain any in-flight sync
        // before closing SQLite and removing this account's files.
        try? await model.waitForCurrentSync()
        if model.session?.userId == ownerId {
            model.selectedShoppingRecipeIds = []
            model.pendingHouseholdInviteToken = nil
            await model.signOut()
        }
        do {
            try LocalAccountFiles.remove(ownerId: ownerId, database: database)
        } catch {
            model.lastSyncError = "Account deleted, but this device couldn't remove every local file: \(error.localizedDescription)"
        }
        dismiss()
    }
}

private enum LocalAccountFiles {
    static func exportDirectory(ownerId: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("CookYourBooksExports", isDirectory: true)
            .appendingPathComponent(accountFileComponent(ownerId), isDirectory: true)
    }

    static func remove(ownerId: String, database: CookYourBooksDatabase?) throws {
        let files = FileManager.default
        // Match AppModel.activateSession and CookYourBooksDatabase.open(directory:accountId:).
        let base = files.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? files.temporaryDirectory
        let defaultPath = base.appendingPathComponent("CookYourBooks/Databases", isDirectory: true)
            .appendingPathComponent("cyb_\(accountFileComponent(ownerId)).sqlite").path
        let path = database?.path ?? defaultPath
        var failure: Error?
        do {
            try database?.writer.close()
        } catch {
            failure = error
        }
        let targets = ["", "-wal", "-shm"].map { URL(fileURLWithPath: path + $0) } + [exportDirectory(ownerId: ownerId)]
        for target in targets {
            do {
                try files.removeItem(at: target)
            } catch let error as CocoaError where error.code == .fileNoSuchFile {
                continue
            } catch {
                if failure == nil { failure = error }
            }
        }
        if let failure { throw failure }
    }

    private static func accountFileComponent(_ ownerId: String) -> String {
        ownerId.lowercased().replacingOccurrences(of: #"[^a-z0-9_-]"#, with: "_", options: .regularExpression)
    }
}

// MARK: - Sync topics

/// Own-library pull topics used by SyncEngine.
enum SyncTopics {
    static func own(ownerId: String) -> [String] {
        [
            "collections:\(ownerId)",
            "recipes:\(ownerId)",
            "recipe_tags:\(ownerId)",
            "cooking_events:\(ownerId)",
            "collection_notes:\(ownerId)",
            "conversion_rules:\(ownerId)",
            "recipe_embeddings:\(ownerId)",
            "reconcile:\(ownerId)",
        ]
    }
}

// MARK: - Library export

enum LibraryExport {
    struct Result: Sendable {
        let json: URL
        let markdown: URL
        let collections: Int
        let recipes: Int
    }

    static func write(repository: LibraryRepository, ownerId: String) throws -> Result {
        let stamp = supabaseTimestampString(Date())
        let dir = LocalAccountFiles.exportDirectory(ownerId: ownerId)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let files = FileManager.default
        try files.createDirectory(at: dir, withIntermediateDirectories: true)
        let day = String(stamp.prefix(10))
        let jsonURL = dir.appendingPathComponent("cookyourbooks-library-\(day).json")
        let mdURL = dir.appendingPathComponent("cookyourbooks-library-\(day).md")
        do {
            return try writeFiles(
                repository: repository, ownerId: ownerId, stamp: stamp,
                jsonURL: jsonURL, mdURL: mdURL
            )
        } catch {
            try? files.removeItem(at: dir)
            throw error
        }
    }

    private static func writeFiles(
        repository: LibraryRepository, ownerId: String, stamp: String,
        jsonURL: URL, mdURL: URL
    ) throws -> Result {
        let privateFile: [FileAttributeKey: Any] = [.posixPermissions: 0o600]
        guard FileManager.default.createFile(atPath: jsonURL.path, contents: nil, attributes: privateFile),
              FileManager.default.createFile(atPath: mdURL.path, contents: nil, attributes: privateFile) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let json = try FileHandle(forWritingTo: jsonURL)
        defer { try? json.close() }
        let markdown = try FileHandle(forWritingTo: mdURL)
        defer { try? markdown.close() }
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let metadata = try JSONSerialization.data(withJSONObject: ["exported_at": stamp, "owner_id": ownerId], options: [.sortedKeys])
        try json.write(contentsOf: metadata.dropLast())
        try json.write(contentsOf: Data(",\n\"collections\":[".utf8))
        try markdown.write(contentsOf: Data("# CookYourBooks library\n\n_Exported \(stamp)_\n".utf8))

        // Use one WAL read snapshot and stream each row to disk. A concurrent
        // sync can keep writing while both files describe the same library.
        let (collectionCount, recipeCount) = try repository.database.writer.read { db in
            var collectionCount = 0
            var recipeCount = 0
            let collections = try CollectionRecord.fetchCursor(
                db, sql: """
                    SELECT * FROM recipe_collections
                    WHERE owner_id = ? AND deleted = 0
                    ORDER BY title COLLATE NOCASE, id
                    """,
                arguments: [ownerId]
            )
            while let record = try collections.next() {
                try Task.checkCancellation()
                var collection = try jsonObject(record.toDomain(), encoder: encoder)
                collection.removeValue(forKey: "recipes")
                if collectionCount > 0 { try json.write(contentsOf: Data(",".utf8)) }
                collectionCount += 1
                let fields = try JSONSerialization.data(withJSONObject: collection, options: [.sortedKeys])
                try json.write(contentsOf: fields.dropLast())
                try json.write(contentsOf: Data(",\n\"recipes\":[".utf8))
                let heading = record.title.split(whereSeparator: \.isNewline).joined(separator: " ")
                try markdown.write(contentsOf: Data("\n## \(heading)\n\n".utf8))

                var firstRecipe = true
                let recipes = try RecipeRecord.fetchCursor(
                    db, sql: """
                        SELECT * FROM recipes
                        WHERE collection_id = ? AND deleted = 0
                        ORDER BY sort_order, title COLLATE NOCASE, id
                        """,
                    arguments: [record.id]
                )
                while let recipe = try recipes.next() {
                    try Task.checkCancellation()
                    if recipe.hasContent && !recipe.isBodyLoaded {
                        throw SupabaseError.invalidResponse("Some recipe bodies haven't downloaded. Sync your library and try again.")
                    }
                    let domain = recipe.toDomain()
                    if !firstRecipe { try json.write(contentsOf: Data(",".utf8)) }
                    firstRecipe = false
                    recipeCount += 1
                    let fields = try cliRecipe(domain, record: recipe, encoder: encoder)
                    try json.write(contentsOf: Data("\n".utf8))
                    try json.write(contentsOf: JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]))
                    let body = MarkdownExporter.export(domain)
                        .split(separator: "\n", omittingEmptySubsequences: false)
                        .enumerated()
                        .map { index, line in
                            if index == 0 || line == "## Ingredients" || line == "## Instructions" {
                                return "##" + line
                            }
                            return String(line)
                        }
                        .joined(separator: "\n")
                    try markdown.write(contentsOf: Data("\(body)\n\n---\n\n".utf8))
                }
                try json.write(contentsOf: Data("]}".utf8))
            }
            return (collectionCount, recipeCount)
        }
        try json.write(contentsOf: Data("\n]}\n".utf8))
        try json.synchronize()
        try markdown.synchronize()
        return Result(json: jsonURL, markdown: mdURL, collections: collectionCount, recipes: recipeCount)
    }

    /// Adds the flattened fields understood by cli_import_recipe, alongside
    /// the richer recipe metadata from the native library.
    private static func cliRecipe(_ recipe: Recipe, record: RecipeRecord, encoder: JSONEncoder) throws -> [String: Any] {
        var fields = try jsonObject(recipe, encoder: encoder)
        fields["servings_amount"] = record.servingsAmount
        fields["servings_description"] = record.servingsDescription
        fields["sort_order"] = record.sortOrder
        fields["ingredients"] = try recipe.ingredients.map { ingredient in
            var values = try jsonObject(ingredient, encoder: encoder)
            if let quantity = values["quantity"] as? [String: Any] {
                for (key, value) in quantity { values["quantity_\(key)"] = value }
            }
            return values
        }
        fields["instructions"] = try recipe.instructions.map { step in
            var values = try jsonObject(step, encoder: encoder)
            values["ingredient_ref_details"] = values["ingredient_refs"]
            values["ingredient_refs"] = step.ingredientRefs.map(\.ingredientId)
            return values
        }
        return fields
    }

    private static func jsonObject<T: Encodable>(_ value: T, encoder: JSONEncoder) throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: encoder.encode(value)) as? [String: Any] else {
            throw CocoaError(.fileWriteInapplicableStringEncoding)
        }
        return object
    }
}
