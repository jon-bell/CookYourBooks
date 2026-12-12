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

    // Privacy
    @State private var shareSignals = true
    @State private var signalsLoaded = false
    @State private var signalsSaving = false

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
                privacySection
                deleteSection
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Data & Privacy")
        .settingsInlineTitle()
        .task { await loadSignals() }
        .confirmationDialog("Force a full resync?", isPresented: $confirmResync, titleVisibility: .visible) {
            Button("Resync Everything") { Task { await forceFullResync() } }
        } message: {
            Text("Clears this device's sync watermarks and re-downloads your whole library (and household content) from the server. Pending local changes are uploaded first and are not lost.")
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
            .disabled(exporting || model.repository == nil)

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
            Text("A full copy of every collection and recipe you own, as structured JSON (re-importable) or one combined Markdown document.")
        }
    }

    private func fileSize(_ url: URL) -> String {
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
        return SettingsFormat.bytes(size)
    }

    private func prepareExports() async {
        guard let repo = model.repository else { return }
        exporting = true
        error = nil
        defer { exporting = false }
        let ownerId = model.currentOwnerId
        let ids = model.collectionSummaries.filter { $0.ownerId == ownerId }.map(\.id)
        do {
            let result = try await Task.detached(priority: .userInitiated) {
                try LibraryExport.write(repository: repo, collectionIds: ids)
            }.value
            exportJSONURL = result.json
            exportMarkdownURL = result.markdown
            exportSummary = "\(result.collections) collections · \(result.recipes) recipes"
        } catch {
            self.error = "Export failed: \(error.localizedDescription)"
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
            .disabled(isOffline || model.isSyncing)
            Button {
                checkpoint()
            } label: {
                Label("Checkpoint Database (WAL)", systemImage: "externaldrive.badge.checkmark")
            }
            .disabled(model.database == nil)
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
        guard let repo = model.repository else { return }
        let ownerId = model.currentOwnerId
        do {
            for topic in SyncTopics.own(ownerId: ownerId) {
                try repo.saveSyncState(SyncStateRecord(topic: topic))
            }
            try repo.resetHouseholdWatermarks(ownerId: ownerId)
            maintenanceMessage = "Watermarks cleared — resyncing…"
            await model.syncNow()
            if let err = model.lastSyncError {
                maintenanceMessage = "Resync finished with an error: \(err)"
            } else if let r = model.lastSyncReport {
                maintenanceMessage = "Resynced \(r.collectionsPulled) collections and \(r.recipesPulled) recipes (\(SettingsFormat.bytes(Int64(r.bytesPulled))))."
            }
        } catch {
            maintenanceMessage = "Resync failed: \(error.localizedDescription)"
        }
    }

    // MARK: - Privacy

    @ViewBuilder
    private var privacySection: some View {
        Section {
            Toggle(isOn: Binding(
                get: { shareSignals },
                set: { newValue in Task { await saveSignals(newValue) } }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Help improve search & suggestions")
                    Text("Shares which search results you open and which nutrition/tag suggestions you accept or correct. Kept 180 days, never shared with your household.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .disabled(!signalsLoaded || signalsSaving)
        } header: {
            Text("Product improvement")
        } footer: {
            Text("This is an account-level setting — turning it off here applies on every device.")
        }
    }

    private func loadSignals() async {
        guard !isOffline else { return }
        if let value = try? await model.supabaseClient.fetchShareInteractionSignals() {
            shareSignals = value
        }
        signalsLoaded = true
    }

    /// Optimistic with rollback, like the web toggle.
    private func saveSignals(_ enabled: Bool) async {
        let previous = shareSignals
        shareSignals = enabled
        signalsSaving = true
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
        } header: {
            Text("Danger zone")
        } footer: {
            Text("Permanently deletes your account, every collection and recipe you own, your household membership, and all sync data. This cannot be undone.")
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
                    Text("This permanently deletes your CookYourBooks account and all of your data: collections, recipes, photos, cooking history, household membership, OCR keys and usage history. Shared copies other people forked are theirs and are not affected.")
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
        busy = true
        error = nil
        do {
            try await model.supabaseClient.deleteMyAccount()
        } catch {
            busy = false
            self.error = supabaseUserMessage(error)
            return
        }
        // The account is gone server-side; drop the session and this account's
        // local SQLite cache so nothing of it lingers on the device.
        let dbPath = model.database?.path
        await model.signOut()
        if let dbPath {
            for suffix in ["", "-wal", "-shm"] {
                try? FileManager.default.removeItem(atPath: dbPath + suffix)
            }
        }
        busy = false
        dismiss()
    }
}

// MARK: - Sync topics

/// Own-library pull topics used by `SyncEngine` (household topics are reset via
/// `resetHouseholdWatermarks`). Keep in sync with `SyncEngine.swift`.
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

    private struct Envelope: Encodable {
        let format = "cookyourbooks-library"
        let version = 1
        let exportedAt: String
        let collections: [RecipeCollection]
    }

    static func write(repository: LibraryRepository, collectionIds: [String]) throws -> Result {
        let collections = try collectionIds.compactMap { try repository.fetchCollection(id: $0) }
            .sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
        let stamp = supabaseTimestampString(Date())

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let jsonData = try encoder.encode(Envelope(exportedAt: stamp, collections: collections))

        var md: [String] = ["# CookYourBooks library", "", "_Exported \(stamp)_", ""]
        var recipeCount = 0
        for collection in collections {
            md.append("# \(collection.title)")
            md.append("")
            for recipe in collection.recipes {
                recipeCount += 1
                // Demote recipe headings one level under the collection heading.
                let body = MarkdownExporter.export(recipe)
                    .split(separator: "\n", omittingEmptySubsequences: false)
                    .map { $0.hasPrefix("#") ? "#" + $0 : String($0) }
                    .joined(separator: "\n")
                md.append(body)
                md.append("")
                md.append("---")
                md.append("")
            }
        }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("CookYourBooksExport", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let day = String(stamp.prefix(10))
        let jsonURL = dir.appendingPathComponent("cookyourbooks-library-\(day).json")
        let mdURL = dir.appendingPathComponent("cookyourbooks-library-\(day).md")
        try jsonData.write(to: jsonURL, options: .atomic)
        try Data(md.joined(separator: "\n").utf8).write(to: mdURL, options: .atomic)
        return Result(json: jsonURL, markdown: mdURL, collections: collections.count, recipes: recipeCount)
    }
}
