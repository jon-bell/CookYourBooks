import CookYourBooksData
import CookYourBooksDomain
import CookYourBooksSync
import Foundation
import SwiftUI

// Native twins of web `TocReviewPanel` and `NotesReviewPanel`, rendered as
// `Form` sections inside `ImportItemReviewView` for `kind == TOC / NOTES`.

// MARK: - Table of Contents

/// Review-and-approve for a Table-of-Contents page. The worker extracts ToC
/// lines into `import_toc_entries`; here the user edits titles / pages, drops
/// bad lines, and approves — minting one placeholder recipe per kept line in
/// the target cookbook (Scan Pages + `TocMatcher` fill them in later), then
/// marking the page REVIEWED.
///
/// Edits are ephemeral (as on web): the entry rows are the immutable OCR
/// result; only the approved placeholder recipes are persisted.
struct TocReviewSections: View {
    @Environment(AppModel.self) private var model

    let item: ImportItem
    let batch: ImportBatch?
    let onApproved: @MainActor (_ created: Int) -> Void

    struct Row: Identifiable, Equatable {
        let id: String
        var title: String
        var pageNumber: String
        var include: Bool
        var existingTitle: String?
    }

    @State private var entries: [ImportTocEntry] = []
    @State private var rows: [Row] = []
    @State private var loaded = false
    @State private var collectionSelection = ""
    @State private var isWorking = false
    @State private var errorMessage: String?

    private var includedCount: Int {
        rows.filter { $0.include && !$0.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.count
    }

    var body: some View {
        Group {
            if item.status.isInFlight || item.status == .awaitingGrouping {
                Section {
                    Text("Reading the table of contents… entries will appear here once OCR finishes.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } else if !loaded {
                Section { HStack { ProgressView().controlSize(.small); Text("Loading entries…") } }
            } else if entries.isEmpty {
                Section {
                    Text("No table-of-contents entries were extracted from this page. Try Re-OCR, or re-tag the page as a recipe on the Organize screen.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } else {
                Section("Target cookbook") {
                    ImportCollectionPicker(selection: $collectionSelection)
                }
                Section {
                    HStack {
                        Button("Select All") { setAll(true) }.buttonStyle(.borderless)
                        Button("Select None") { setAll(false) }.buttonStyle(.borderless)
                        Spacer()
                        Text("\(includedCount) of \(rows.count) selected")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    ForEach($rows) { $row in
                        HStack(spacing: 8) {
                            Button {
                                row.include.toggle()
                            } label: {
                                Image(systemName: row.include ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(row.include ? Color.accentColor : Color.secondary)
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel(row.include ? "Exclude \(row.title)" : "Include \(row.title)")
                            TextField("Title", text: $row.title)
                            TextField("p.", text: $row.pageNumber)
                                .frame(width: 52)
                                .multilineTextAlignment(.trailing)
                                #if os(iOS)
                                .keyboardType(.numberPad)
                                #endif
                            if let existing = row.existingTitle {
                                Text("exists")
                                    .font(.caption2.weight(.medium))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.secondary.opacity(0.18), in: Capsule())
                                    .help("Already in cookbook as “\(existing)”")
                            }
                        }
                    }
                } header: {
                    Text("Review table of contents (\(entries.count))")
                } footer: {
                    Text("Approve to create a placeholder recipe for each entry in the target cookbook. Lines already in the cookbook start unticked. Scan Pages fills the placeholders in as you photograph each recipe.")
                }
                Section {
                    Button(action: approve) {
                        HStack {
                            if isWorking { ProgressView().controlSize(.small) }
                            Label(isWorking ? "Creating…" : "Approve & Create \(includedCount) Placeholder\(includedCount == 1 ? "" : "s")",
                                  systemImage: "checkmark.circle.fill")
                        }
                    }
                    .disabled(isWorking || includedCount == 0 || collectionSelection.isEmpty)
                    if item.status != .reviewed {
                        Button("Mark Reviewed Without Creating") { markReviewed(created: 0) }
                            .disabled(isWorking)
                    }
                    if collectionSelection.isEmpty {
                        Text("Pick a target cookbook before creating placeholders.")
                            .font(.footnote)
                            .foregroundStyle(Color.orange)
                    }
                    if let errorMessage {
                        Label(errorMessage, systemImage: "exclamationmark.triangle")
                            .font(.footnote)
                            .foregroundStyle(Color.red)
                    }
                }
            }
        }
        .task(id: "\(item.id)#\(item.updatedAt ?? "")") { await load() }
        .onChange(of: collectionSelection) { _, _ in deriveRows() }
    }

    private func load() async {
        if collectionSelection.isEmpty {
            collectionSelection = ImportSaver.destination(for: item, batch: batch, model: model) ?? ""
        }
        guard !item.status.isInFlight, model.canUseCloudImport else { return }
        do {
            let fetched = try await model.supabaseClient.listImportTocEntries(batchId: item.batchId, itemId: item.id)
            guard !Task.isCancelled else { return }
            entries = fetched
            loaded = true
            deriveRows()
        } catch {
            if !Task.isCancelled {
                errorMessage = importErrorMessage(error)
                loaded = true
            }
        }
    }

    /// (Re)derive the editable table from the entries + the selected cookbook;
    /// lines already present default to excluded (web parity).
    private func deriveRows() {
        let candidates = (try? model.repository?.listRecipeCards(collectionId: collectionSelection))?
            .map { TocMatchCandidate(id: $0.id, title: $0.title, hasContent: $0.hasContent) } ?? []
        rows = entries.map { e in
            let existing = collectionSelection.isEmpty ? nil : TocMatcher.existingMatch(for: e.title, in: candidates)
            return Row(
                id: e.id, title: e.title, pageNumber: e.pageNumber.map(String.init) ?? "",
                include: existing == nil, existingTitle: existing?.title
            )
        }
    }

    private func setAll(_ include: Bool) {
        for i in rows.indices { rows[i].include = include }
    }

    private func approve() {
        let collectionId = collectionSelection
        guard !collectionId.isEmpty, !isWorking else { return }
        let bookTitle = model.collectionSummaries.first { $0.id == collectionId }?.title
        isWorking = true
        errorMessage = nil
        var created = 0
        do {
            for row in rows {
                let title = row.title.trimmingCharacters(in: .whitespacesAndNewlines)
                guard row.include, !title.isEmpty else { continue }
                // Stable per (entry, cookbook) so a retried approve can't double up.
                let recipe = Recipe(
                    id: ImportSaver.stableUUID("toc|\(row.id)|\(collectionId)"),
                    title: title,
                    bookTitle: bookTitle,
                    pageNumbers: TocMatcher.parsePage(row.pageNumber).map { [$0] },
                    // Placeholders are never favorites.
                    starred: false
                )
                try ImportSaver.save(recipe, model: model, collectionId: collectionId)
                created += 1
            }
        } catch {
            isWorking = false
            errorMessage = "Couldn't create placeholders: \(importErrorMessage(error))"
            return
        }
        ImportSaver.syncSoon(model: model)
        isWorking = false
        markReviewed(created: created)
    }

    private func markReviewed(created: Int) {
        let collectionId = collectionSelection.isEmpty ? nil : collectionSelection
        let itemId = item.id
        isWorking = true
        errorMessage = nil
        Task {
            defer { isWorking = false }
            do {
                try await model.supabaseClient.markImportItemReviewed(itemId: itemId, assignedCollectionId: collectionId)
                onApproved(created)
            } catch {
                errorMessage = created > 0
                    ? "Created \(created) placeholder\(created == 1 ? "" : "s"), but couldn't mark the page reviewed: \(importErrorMessage(error))"
                    : importErrorMessage(error)
            }
        }
    }
}

// MARK: - Notes

/// Review for a NOTES (prose) page. The worker auto-files the OCR'd text as a
/// `collection_notes` row keyed by `import_item_id`; here the user can edit the
/// title / body / page numbers, file it under a cookbook (it may be unfiled
/// when the batch had no target), save it locally (outbox → upsert by id) and
/// mark the page REVIEWED.
struct NotesReviewSections: View {
    @Environment(AppModel.self) private var model

    let item: ImportItem
    let batch: ImportBatch?
    let onSaved: @MainActor () -> Void

    @State private var note: CollectionNote?
    @State private var loaded = false
    @State private var title = ""
    @State private var bodyText = ""
    @State private var pagesText = ""
    @State private var collectionSelection = ""
    @State private var isWorking = false
    @State private var errorMessage: String?
    @State private var infoMessage: String?

    var body: some View {
        Group {
            if item.status.isInFlight || item.status == .awaitingGrouping {
                Section {
                    Text("This page is marked as a notes page. Once OCR finishes, its text is filed under the cookbook's Notes.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } else if !loaded {
                Section { HStack { ProgressView().controlSize(.small); Text("Loading note…") } }
            } else {
                Section("File under") {
                    ImportCollectionPicker(selection: $collectionSelection)
                }
                Section {
                    TextField("Title", text: $title)
                    TextEditor(text: $bodyText)
                        .frame(minHeight: 180)
                        .font(.callout)
                    TextField("Page numbers (e.g. 12, 13)", text: $pagesText)
                        #if os(iOS)
                        .keyboardType(.numbersAndPunctuation)
                        #endif
                } header: {
                    Text(note == nil ? "Note (none extracted yet)" : "Extracted note")
                } footer: {
                    if note == nil {
                        Text("No note was filed for this page. Type it in, or Re-OCR the page.")
                    }
                }
                Section {
                    Button(action: save) {
                        HStack {
                            if isWorking { ProgressView().controlSize(.small) }
                            Label("Save Note & Mark Reviewed", systemImage: "note.text.badge.plus")
                        }
                    }
                    .disabled(isWorking || collectionSelection.isEmpty
                              || bodyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if collectionSelection.isEmpty {
                        Text("Pick a cookbook to file this note.").font(.footnote).foregroundStyle(Color.orange)
                    }
                    if let infoMessage {
                        Label(infoMessage, systemImage: "checkmark.circle").foregroundStyle(Color.green)
                    }
                    if let errorMessage {
                        Label(errorMessage, systemImage: "exclamationmark.triangle")
                            .font(.footnote)
                            .foregroundStyle(Color.red)
                    }
                }
            }
        }
        .task(id: "\(item.id)#\(item.updatedAt ?? "")") { await load() }
    }

    private func load() async {
        guard !item.status.isInFlight, model.canUseCloudImport else { return }
        do {
            var fetched = try await model.supabaseClient.fetchImportNote(itemId: item.id)
            guard !Task.isCancelled else { return }
            // Prefer an unpushed local edit of the same row.
            if let server = fetched, let collectionId = server.collectionId,
               let local = (try? model.repository?.listCollectionNotes(collectionId: collectionId))?.first(where: { $0.id == server.id }) {
                fetched = local
            }
            note = fetched
            title = fetched?.title ?? ""
            bodyText = fetched?.body ?? ""
            pagesText = (fetched?.pageNumbers ?? item.assignedPageNumber.map { [$0] } ?? []).map(String.init).joined(separator: ", ")
            collectionSelection = [fetched?.collectionId, ImportSaver.destination(for: item, batch: batch, model: model)]
                .compactMap { $0 }
                .first { id in model.collectionSummaries.contains { $0.id == id && $0.ownerId == model.currentOwnerId } } ?? ""
            loaded = true
        } catch {
            if !Task.isCancelled {
                errorMessage = importErrorMessage(error)
                loaded = true
            }
        }
    }

    static func parsePages(_ text: String) -> [Int]? {
        let tokens = text.split { $0 == "," || $0 == " " || $0 == ";" }.map(String.init)
        var out: [Int] = []
        for token in tokens {
            guard let n = Int(token), n > 0 else { return nil }
            out.append(n)
        }
        return out
    }

    private func save() {
        guard let repo = model.repository else {
            errorMessage = ImportSaveError.noLibrary.localizedDescription
            return
        }
        guard let pages = Self.parsePages(pagesText) else {
            errorMessage = "Enter page numbers separated by commas or spaces."
            return
        }
        let collectionId = collectionSelection
        let owner = model.currentOwnerId
        let sortOrder = note?.sortOrder
            ?? ((try? repo.listCollectionNotes(collectionId: collectionId))?.map(\.sortOrder).max().map { $0 + 1 } ?? 0)
        let updated = CollectionNote(
            id: note?.id ?? UUID().uuidString.lowercased(),
            collectionId: collectionId,
            ownerId: owner,
            importItemId: item.id,
            title: title,
            body: bodyText,
            pageNumbers: pages.isEmpty ? nil : pages,
            sourceImageText: note?.sourceImageText,
            sortOrder: sortOrder
        )
        do {
            guard let collection = try repo.fetchCollectionRecord(id: collectionId), !collection.deleted,
                  collection.ownerId == owner else { throw ImportSaveError.collectionNotWritable }
            try repo.saveCollectionNote(updated, ownerId: owner)
            model.refreshOutboxCount()
        } catch {
            errorMessage = importErrorMessage(error)
            return
        }
        note = updated
        ImportSaver.syncSoon(model: model)
        let itemId = item.id
        isWorking = true
        errorMessage = nil
        Task {
            defer { isWorking = false }
            do {
                try await model.supabaseClient.markImportItemReviewed(itemId: itemId, assignedCollectionId: collectionId)
                infoMessage = "Saved to the cookbook's notes."
                onSaved()
            } catch {
                errorMessage = "The note is saved, but the page couldn't be marked reviewed: \(importErrorMessage(error))"
            }
        }
    }
}
