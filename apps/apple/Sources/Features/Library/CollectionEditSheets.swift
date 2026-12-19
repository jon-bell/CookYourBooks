import CookYourBooksData
import CookYourBooksDomain
import CookYourBooksSync
import SwiftUI

// MARK: - Edit collection

struct EditCollectionSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let collection: RecipeCollection

    @State private var title = ""
    @State private var author = ""
    @State private var isbn = ""
    @State private var publisher = ""
    @State private var publicationYear = ""
    @State private var description = ""
    @State private var sourceUrl = ""
    @State private var isPublic = false
    @State private var stagedCover: PreparedCover?
    @State private var removeCover = false
    @State private var isPreparingCover = false
    @State private var savedCoverPath: String?

    @State private var isSaving = false
    @State private var errorMessage: String?
    @State private var pendingGate: PublishGate?
    @State private var acceptedGate: PublishGate?
    @State private var didSeed = false
    @State private var lastSavedFields: RecipeCollection?

    enum PublishGate: Identifiable {
        case terms
        case attestation
        var id: Self { self }
    }

    static let attestationText =
        "I have the rights to publish this collection, and I understand it will be visible to everyone — not just my household."

    private var isOnline: Bool { !(model.session?.accessToken.isEmpty ?? true) }
    private var trimmedTitle: String { title.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Hard rule mirrored at the DB layer (web `CollectionPage.isbnBlocksPublic`):
    /// a published book with an ISBN contains copyrighted material and can
    /// never be made public. Reads the live field so typing an ISBN blocks it too.
    private var isbnBlocksPublic: Bool {
        collection.sourceType == .publishedBook && !isbn.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Details") {
                    TextField("Title", text: $title)
                    switch collection.sourceType {
                    case .publishedBook:
                        TextField("Author", text: $author)
                        TextField("ISBN", text: $isbn)
                        TextField("Publisher", text: $publisher)
                        TextField("Year", text: $publicationYear)
                            #if os(iOS)
                            .keyboardType(.numberPad)
                            #endif
                    case .personal:
                        TextField("Description", text: $description, axis: .vertical)
                            .lineLimit(2...6)
                    case .website:
                        TextField("Source URL", text: $sourceUrl)
                            .autocorrectionDisabled()
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            .keyboardType(.URL)
                            #endif
                    }
                }

                Section("Cover") {
                    CoverImagePickerRow(
                        existingPath: savedCoverPath,
                        staged: $stagedCover,
                        removeExisting: $removeCover,
                        isLoading: $isPreparingCover
                    )
                }

                Section {
                    Toggle("Public on Discover", isOn: $isPublic)
                        // With an ISBN the toggle may only be turned *off* (never on).
                        .disabled(!isOnline || collection.moderationState == .takenDown || (isbnBlocksPublic && !isPublic))
                } header: {
                    Text("Sharing")
                } footer: {
                    if collection.moderationState == .takenDown {
                        Text("This collection was unpublished by a moderator\(collection.moderationReason.map { ": \($0)" } ?? ".")")
                    } else if isbnBlocksPublic && isPublic {
                        Text("A public cookbook can't have an ISBN. Turn off Public on Discover to save the ISBN, or remove the ISBN to stay public.")
                            .foregroundStyle(.red)
                    } else if isbnBlocksPublic {
                        Text("Cookbooks with an ISBN can't be made public — those recipes belong to the publisher. Remove the ISBN to publish a personal adaptation.")
                    } else if !isOnline {
                        Text("Sign in to publish collections.")
                    } else {
                        Text("Public collections can be browsed and forked by anyone. Recipe titles are visible to signed-out visitors too.")
                    }
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage).foregroundStyle(.red).font(.footnote)
                    }
                }
            }
            .formStyle(.grouped)
            .disabled(isSaving)
            .navigationTitle("Edit Collection")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isSaving {
                        ProgressView()
                    } else {
                        Button("Save") { save() }
                            .disabled(trimmedTitle.isEmpty || isPreparingCover || (isbnBlocksPublic && isPublic) || (isPublic != collection.isPublic && model.isSyncing))
                    }
                }
            }
            .sheet(item: $pendingGate, onDismiss: submitGate) { gate in
                NavigationStack {
                    List {
                        if gate == .terms {
                            NavigationLink("Terms of Service") { LegalDocView(doc: LegalContent.doc(.terms)) }
                            NavigationLink("Acceptable Use Policy") { LegalDocView(doc: LegalContent.doc(.aup)) }
                        } else {
                            Text(Self.attestationText)
                        }
                    }
                    .navigationTitle(gate == .terms ? "Review Publishing Terms" : "Publish to Discover")
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Cancel") { pendingGate = nil }
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button(gate == .terms ? "Accept & Publish" : "I Agree") {
                                acceptedGate = gate
                                pendingGate = nil
                            }
                        }
                    }
                }
                #if os(macOS)
                .frame(minWidth: 440, minHeight: 260)
                #endif
            }
        }
        .interactiveDismissDisabled(isSaving)
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 480)
        #endif
        .onAppear(perform: seed)
        .onChange(of: isbn) { _, _ in
            // Only auto-clear a toggle the user turned on in this sheet; an
            // already-public cookbook must be unpublished explicitly (Save is
            // blocked until then) rather than silently.
            if isbnBlocksPublic && !collection.isPublic { isPublic = false }
        }
    }

    private func seed() {
        guard !didSeed else { return }
        didSeed = true
        title = collection.title
        author = collection.author ?? ""
        isbn = collection.isbn ?? ""
        publisher = collection.publisher ?? ""
        publicationYear = collection.publicationYear.map(String.init) ?? ""
        description = collection.description ?? ""
        sourceUrl = collection.sourceUrl ?? ""
        isPublic = collection.isPublic
        savedCoverPath = collection.coverImagePath
    }

    private func edited(_ current: RecipeCollection, coverPath: String?) -> RecipeCollection {
        let original = lastSavedFields ?? collection
        let isBook = current.sourceType == .publishedBook
        let changedISBN = isBook && isbn != (original.isbn ?? "")
        let changedYear = isBook && publicationYear != (original.publicationYear.map(String.init) ?? "")
        return RecipeCollection(
            id: current.id,
            ownerId: current.ownerId,
            title: title == original.title ? current.title : trimmedTitle,
            sourceType: current.sourceType,
            coverImagePath: coverPath,
            isPublic: current.isPublic,
            forkedFrom: current.forkedFrom,
            moderationState: current.moderationState,
            moderationReason: current.moderationReason,
            sharedWithHouseholdId: current.sharedWithHouseholdId,
            author: isBook && author != (original.author ?? "") ? author.nilIfEmpty : current.author,
            isbn: changedISBN ? isbn.nilIfEmpty.map { SupabaseClient.normalizeIsbn($0) ?? $0 } : current.isbn,
            publisher: isBook && publisher != (original.publisher ?? "") ? publisher.nilIfEmpty : current.publisher,
            publicationYear: changedYear
                ? Int(publicationYear.trimmingCharacters(in: .whitespaces)).flatMap { $0 > 0 ? $0 : nil }
                : current.publicationYear,
            description: current.sourceType == .personal && description != (original.description ?? "")
                ? description.nilIfEmpty : current.description,
            notes: current.notes,
            sourceUrl: current.sourceType == .website && sourceUrl != (original.sourceUrl ?? "")
                ? sourceUrl.nilIfEmpty : current.sourceUrl,
            dateAccessed: current.dateAccessed,
            siteName: current.siteName
        )
    }

    private func save() {
        guard let repo = model.repository, !trimmedTitle.isEmpty, !isSaving, !isPreparingCover else { return }
        let owner = model.currentOwnerId
        let requestedVisibility = isPublic == collection.isPublic ? nil : isPublic
        // DB rule (no_public_isbn): a public cookbook can never carry an ISBN.
        // Queuing one would be rejected server-side and wedge the FIFO outbox.
        guard !(isbnBlocksPublic && isPublic) else {
            errorMessage = "A public cookbook can't have an ISBN. Turn off Public on Discover first, or remove the ISBN."
            return
        }
        isSaving = true
        errorMessage = nil
        Task {
            defer { isSaving = false }
            do {
                // Unpublishing goes FIRST and must be verified before any field
                // edit (e.g. a newly added ISBN) is queued — otherwise the
                // outbox would push a public+ISBN row the server rejects.
                if requestedVisibility == false {
                    let before = try currentCollection(in: repo, owner: owner)
                    if before.isPublic {
                        try await applyVisibility(false, in: repo, owner: owner, flush: true)
                        guard !(try currentCollection(in: repo, owner: owner)).isPublic else {
                            throw SupabaseError.invalidResponse("Couldn't unpublish this collection. Your changes weren't saved — try again.")
                        }
                    }
                }
                let initial = try currentCollection(in: repo, owner: owner)
                let cover = try await model.resolveCoverPath(
                    ownerId: owner,
                    entityId: collection.id,
                    existing: initial.coverImagePath,
                    staged: stagedCover,
                    removeExisting: removeCover
                )
                let current = try currentCollection(in: repo, owner: owner)
                let newCover = stagedCover == nil && !removeCover ? current.coverImagePath : cover
                let update = edited(current, coverPath: newCover)
                if update.isPublic, update.sourceType == .publishedBook,
                   !(update.isbn ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    throw SupabaseError.invalidResponse("A public cookbook can't have an ISBN. Turn off Public on Discover first, or remove the ISBN.")
                }
                if update != current {
                    try repo.saveCollection(update, ownerId: owner)
                    model.scheduleLibraryPush()
                }
                lastSavedFields = update
                savedCoverPath = newCover
                stagedCover = nil
                removeCover = false

                if requestedVisibility == true, !current.isPublic {
                    try await applyVisibility(requestedVisibility, in: repo, owner: owner, flush: true)
                } else if isOnline, current.coverImagePath != newCover, !model.isSyncing {
                    await model.syncNow()
                }
                await removeOldCover(current.coverImagePath, replacement: newCover, in: repo, owner: owner)
                if pendingGate == nil { dismiss() }
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func currentCollection(in repo: LibraryRepository, owner: String) throws -> RecipeCollection {
        guard model.repository === repo, model.currentOwnerId == owner,
              let record = try repo.fetchCollectionRecord(id: collection.id), !record.deleted else {
            throw LibraryParityError.collectionNotFound
        }
        guard record.ownerId == owner, record.sharedWithHouseholdId == nil else {
            throw LibraryParityError.collectionNotWritable
        }
        return record.toDomain()
    }

    /// Flush older collection writes before applying the online visibility edit.
    private func applyVisibility(_ requested: Bool, in repo: LibraryRepository, owner: String, flush: Bool) async throws {
        if flush, try repo.hasPendingCollectionWrite(id: collection.id) { await model.syncNow() }
        _ = try currentCollection(in: repo, owner: owner)
        guard !model.isSyncing, try !repo.hasPendingCollectionWrite(id: collection.id) else {
            throw SupabaseError.invalidResponse(model.lastSyncError ?? "The collection still has changes to sync. Try again after sync finishes.")
        }

        model.isSyncing = true
        defer { model.isSyncing = false }
        let updatedAt: Int64
        do {
            updatedAt = try await model.supabaseClient.setCollectionPublic(collectionId: collection.id, isPublic: requested)
        } catch let error where SupabaseClient.isTosNotAcceptedError(error) {
            pendingGate = .terms
            return
        } catch let error where SupabaseClient.isPublicAttestationRequiredError(error) {
            pendingGate = .attestation
            return
        }
        _ = try currentCollection(in: repo, owner: owner)
        try repo.mirrorCollectionVisibility(id: collection.id, ownerId: owner, isPublic: requested, updatedAt: updatedAt)
    }

    private func submitGate() {
        guard let gate = acceptedGate, let repo = model.repository else {
            isPublic = collection.isPublic
            return
        }
        acceptedGate = nil
        let owner = model.currentOwnerId
        isSaving = true
        errorMessage = nil
        Task {
            defer { isSaving = false }
            do {
                _ = try currentCollection(in: repo, owner: owner)
                switch gate {
                case .terms:
                    try await model.supabaseClient.acceptCurrentTos(version: LegalContent.currentTosVersion)
                case .attestation:
                    try await model.supabaseClient.attestPublicShare(collectionId: collection.id, attestation: Self.attestationText)
                }
                try await applyVisibility(true, in: repo, owner: owner, flush: false)
                if pendingGate == nil { dismiss() }
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func removeOldCover(_ oldPath: String?, replacement: String?, in repo: LibraryRepository, owner: String) async {
        guard let oldPath, oldPath != replacement,
              oldPath.hasPrefix("\(owner)/collections/\(collection.id)-"),
              isOnline, model.repository === repo, model.currentOwnerId == owner,
              (try? repo.hasPendingCollectionWrite(id: collection.id)) == false,
              (try? await model.supabaseClient.collectionHasCoverPath(collectionId: collection.id, path: replacement)) == true,
              model.repository === repo, model.currentOwnerId == owner else { return }
        try? await model.supabaseClient.removeCoverObjects(paths: [oldPath, SupabaseClient.thumbPath(for: oldPath)])
    }
}

// MARK: - Collection note editor

struct CollectionNoteEditor: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let collectionId: String
    let existing: CollectionNote?
    let nextSortOrder: Int
    let readOnly: Bool

    @State private var title = ""
    @State private var bodyText = ""
    @State private var pagesText = ""
    @State private var errorMessage: String?
    @State private var confirmingDelete = false
    @State private var didSeed = false

    private var pageTokens: [Substring] {
        pagesText.split(whereSeparator: { $0 == "," || $0.isWhitespace })
    }

    private var parsedPages: [Int] { pageTokens.compactMap { Int($0) } }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Title", text: $title)
                    TextField("Page numbers (e.g. 12, 14)", text: $pagesText)
                        #if os(iOS)
                        .keyboardType(.numbersAndPunctuation)
                        #endif
                }
                Section("Note") {
                    TextEditor(text: $bodyText)
                        .frame(minHeight: 180)
                }
                if let errorMessage {
                    Section {
                        Text(errorMessage).foregroundStyle(.red).font(.footnote)
                    }
                }
                if existing != nil && !readOnly {
                    Section {
                        Button("Delete Note", role: .destructive) { confirmingDelete = true }
                    }
                }
            }
            .formStyle(.grouped)
            .disabled(readOnly)
            .navigationTitle(existing == nil ? "New Note" : (readOnly ? "Note" : "Edit Note"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(readOnly ? "Done" : "Cancel") { dismiss() }
                }
                if !readOnly {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save") { save() }
                            .disabled(bodyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
            .confirmationDialog("Delete this note?", isPresented: $confirmingDelete, titleVisibility: .visible) {
                Button("Delete", role: .destructive) { delete() }
            }
        }
        #if os(macOS)
        .frame(minWidth: 400, minHeight: 420)
        #endif
        .onAppear {
            guard !didSeed else { return }
            didSeed = true
            title = existing?.title ?? ""
            bodyText = existing?.body ?? ""
            pagesText = existing?.pageNumbers?.map(String.init).joined(separator: ", ") ?? ""
        }
    }

    private func save() {
        guard !readOnly, let repo = model.repository else { return }
        let pages = parsedPages
        // Preserve signed page values already stored in older imports.
        guard pages.count == pageTokens.count else {
            errorMessage = "Enter page numbers separated by spaces or commas."
            return
        }
        let owner = model.currentOwnerId
        let note = CollectionNote(
            id: existing?.id ?? UUID().uuidString.lowercased(),
            collectionId: collectionId,
            ownerId: owner,
            importItemId: existing?.importItemId,
            title: title,
            body: bodyText,
            pageNumbers: pages.isEmpty ? nil : pages,
            sourceImageText: existing?.sourceImageText,
            sortOrder: existing?.sortOrder ?? nextSortOrder
        )
        do {
            try verifyWritableCollection(repo, owner: owner)
            try repo.saveCollectionNote(note, ownerId: owner)
            model.scheduleLibraryPush()
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func delete() {
        guard !readOnly, let repo = model.repository, let existing else { return }
        do {
            try verifyWritableCollection(repo, owner: model.currentOwnerId)
            try repo.deleteCollectionNote(id: existing.id)
            model.scheduleLibraryPush()
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func verifyWritableCollection(_ repo: LibraryRepository, owner: String) throws {
        guard let collection = try repo.fetchCollectionRecord(id: collectionId), !collection.deleted else {
            throw LibraryParityError.collectionNotFound
        }
        guard collection.ownerId == owner, collection.sharedWithHouseholdId == nil,
              existing.map({ $0.ownerId == owner && $0.sharedWithHouseholdId == nil }) != false else {
            throw LibraryParityError.collectionNotWritable
        }
    }

}
