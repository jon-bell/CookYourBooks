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

    @State private var isSaving = false
    @State private var errorMessage: String?
    @State private var pendingGate: PublishGate?
    @State private var didSeed = false

    enum PublishGate: Identifiable {
        case terms
        case attestation
        var id: Self { self }
    }

    static let attestationText =
        "I have the rights to publish this collection, and I understand it will be visible to everyone — not just my household."

    private var isOnline: Bool { !(model.session?.accessToken.isEmpty ?? true) }
    private var trimmedTitle: String { title.trimmingCharacters(in: .whitespacesAndNewlines) }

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
                        existingPath: collection.coverImagePath,
                        staged: $stagedCover,
                        removeExisting: $removeCover
                    )
                }

                Section {
                    Toggle("Public on Discover", isOn: $isPublic)
                        .disabled(!isOnline || collection.moderationState == .takenDown)
                } header: {
                    Text("Sharing")
                } footer: {
                    if collection.moderationState == .takenDown {
                        Text("This collection was unpublished by a moderator\(collection.moderationReason.map { ": \($0)" } ?? ".")")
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
            .navigationTitle("Edit Collection")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isSaving {
                        ProgressView()
                    } else {
                        Button("Save") { save() }
                            .disabled(trimmedTitle.isEmpty)
                    }
                }
            }
            .alert(
                pendingGate == .attestation ? "Publish a household-shared collection?" : "Accept the Terms of Service",
                isPresented: Binding(get: { pendingGate != nil }, set: { if !$0 { pendingGate = nil } }),
                presenting: pendingGate
            ) { gate in
                switch gate {
                case .terms:
                    Button("Accept & Publish") { acceptTermsAndRetry() }
                case .attestation:
                    Button("I Agree") { attestAndRetry() }
                }
                Button("Cancel", role: .cancel) { isPublic = collection.isPublic }
            } message: { gate in
                switch gate {
                case .terms:
                    Text("Publishing requires accepting the current CookYourBooks Terms of Service and Acceptable Use Policy.")
                case .attestation:
                    Text(Self.attestationText)
                }
            }
        }
        .frame(minWidth: 420, minHeight: 480)
        .onAppear(perform: seed)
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
    }

    private func edited(coverPath: String?, isPublic: Bool) -> RecipeCollection {
        let isBook = collection.sourceType == .publishedBook
        return RecipeCollection(
            id: collection.id,
            ownerId: collection.ownerId,
            title: trimmedTitle,
            sourceType: collection.sourceType,
            coverImagePath: coverPath,
            isPublic: isPublic,
            forkedFrom: collection.forkedFrom,
            moderationState: collection.moderationState,
            moderationReason: collection.moderationReason,
            sharedWithHouseholdId: collection.sharedWithHouseholdId,
            author: isBook ? author.nilIfEmpty : collection.author,
            isbn: isBook ? isbn.nilIfEmpty.map { SupabaseClient.normalizeIsbn($0) ?? $0 } : collection.isbn,
            publisher: isBook ? publisher.nilIfEmpty : collection.publisher,
            publicationYear: isBook
                ? Int(publicationYear.trimmingCharacters(in: .whitespaces)).flatMap { $0 > 0 ? $0 : nil }
                : collection.publicationYear,
            description: collection.sourceType == .personal ? description.nilIfEmpty : collection.description,
            notes: collection.notes,
            sourceUrl: collection.sourceType == .website ? sourceUrl.nilIfEmpty : collection.sourceUrl,
            dateAccessed: collection.dateAccessed,
            siteName: collection.siteName
        )
    }

    private func save() {
        guard let repo = model.repository, !trimmedTitle.isEmpty else { return }
        isSaving = true
        errorMessage = nil
        Task {
            defer { isSaving = false }
            do {
                let cover = try await model.resolveCoverPath(
                    entityId: collection.id,
                    existing: collection.coverImagePath,
                    staged: stagedCover,
                    removeExisting: removeCover
                )
                // Persist field edits with the *current* visibility; a visibility
                // change is applied server-first below so ToS / attestation
                // rejections surface here instead of wedging the outbox.
                try repo.saveCollection(edited(coverPath: cover, isPublic: collection.isPublic), ownerId: model.currentOwnerId)
                model.refreshOutboxCount()
                stagedCover = nil
                removeCover = false

                if isPublic != collection.isPublic {
                    try await applyVisibility()
                } else {
                    dismiss()
                }
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    /// Push pending edits so the row exists server-side, flip `is_public` there,
    /// then mirror it locally.
    private func applyVisibility() async throws {
        await model.syncNow()
        do {
            try await model.supabaseClient.setCollectionPublic(collectionId: collection.id, isPublic: isPublic)
        } catch let error where SupabaseClient.isTosNotAcceptedError(error) {
            pendingGate = .terms
            return
        } catch let error where SupabaseClient.isPublicAttestationRequiredError(error) {
            pendingGate = .attestation
            return
        }
        guard let repo = model.repository, let current = try repo.fetchCollection(id: collection.id) else {
            dismiss()
            return
        }
        try repo.saveCollection(
            RecipeCollection(
                id: current.id,
                ownerId: current.ownerId,
                title: current.title,
                sourceType: current.sourceType,
                coverImagePath: current.coverImagePath,
                isPublic: isPublic,
                forkedFrom: current.forkedFrom,
                moderationState: current.moderationState,
                moderationReason: current.moderationReason,
                sharedWithHouseholdId: current.sharedWithHouseholdId,
                author: current.author,
                isbn: current.isbn,
                publisher: current.publisher,
                publicationYear: current.publicationYear,
                description: current.description,
                notes: current.notes,
                sourceUrl: current.sourceUrl,
                dateAccessed: current.dateAccessed,
                siteName: current.siteName
            ),
            ownerId: model.currentOwnerId
        )
        model.refreshOutboxCount()
        dismiss()
    }

    private func retryVisibility(after step: @escaping @Sendable @MainActor () async throws -> Void) {
        isSaving = true
        errorMessage = nil
        Task {
            defer { isSaving = false }
            do {
                try await step()
                try await applyVisibility()
            } catch {
                isPublic = collection.isPublic
                errorMessage = error.localizedDescription
            }
        }
    }

    private func acceptTermsAndRetry() {
        let client = model.supabaseClient
        retryVisibility { try await client.acceptCurrentTos() }
    }

    private func attestAndRetry() {
        let client = model.supabaseClient
        let id = collection.id
        retryVisibility { try await client.attestPublicShare(collectionId: id, attestation: Self.attestationText) }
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

    private var parsedPages: [Int]? {
        let pages = pagesText
            .split(whereSeparator: { $0 == "," || $0 == " " })
            .compactMap { Int($0) }
            .filter { $0 > 0 }
        return pages.isEmpty ? nil : pages
    }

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
        .frame(minWidth: 400, minHeight: 420)
        .onAppear {
            guard !didSeed else { return }
            didSeed = true
            title = existing?.title ?? ""
            bodyText = existing?.body ?? ""
            pagesText = existing?.pageNumbers?.map(String.init).joined(separator: ", ") ?? ""
        }
    }

    private func save() {
        guard let repo = model.repository else { return }
        let owner = model.currentOwnerId
        let note = CollectionNote(
            id: existing?.id ?? UUID().uuidString.lowercased(),
            collectionId: collectionId,
            ownerId: owner,
            importItemId: existing?.importItemId,
            title: title,
            body: bodyText,
            pageNumbers: parsedPages,
            sourceImageText: existing?.sourceImageText,
            sortOrder: existing?.sortOrder ?? nextSortOrder
        )
        do {
            try repo.saveCollectionNote(note, ownerId: owner)
            model.refreshOutboxCount()
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func delete() {
        guard let repo = model.repository, let existing else { return }
        do {
            try repo.deleteCollectionNote(id: existing.id)
            model.refreshOutboxCount()
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
