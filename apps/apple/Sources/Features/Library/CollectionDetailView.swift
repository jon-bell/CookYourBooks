import CookYourBooksData
import CookYourBooksDomain
import SwiftUI

enum CollectionRecipeSort: String, CaseIterable, Identifiable {
    case manual, title, pageNumber, starredFirst
    var id: String { rawValue }

    var label: String {
        switch self {
        case .manual: "Manual Order"
        case .title: "Title A–Z"
        case .pageNumber: "Page Number"
        case .starredFirst: "Starred First"
        }
    }

    func sorted(_ cards: [RecipeCard]) -> [RecipeCard] {
        let byTitle: (RecipeCard, RecipeCard) -> Bool = { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        switch self {
        case .manual:
            return cards
        case .title:
            return cards.sorted(by: byTitle)
        case .pageNumber:
            return cards.sorted { a, b in
                switch (a.parsedPageNumbers.first, b.parsedPageNumbers.first) {
                case let (pa?, pb?): return pa != pb ? pa < pb : byTitle(a, b)
                case (.some, .none): return true
                case (.none, .some): return false
                case (.none, .none): return a.sortOrder < b.sortOrder
                }
            }
        case .starredFirst:
            return cards.sorted { a, b in
                a.starred != b.starred ? a.starred : a.sortOrder < b.sortOrder
            }
        }
    }
}

enum CollectionRecipeFilter: String, CaseIterable, Identifiable {
    case all, full, placeholders, favorites
    var id: String { rawValue }

    var label: String {
        switch self {
        case .all: "All"
        case .full: "Full Recipes"
        case .placeholders: "TOC Placeholders"
        case .favorites: "Favorites"
        }
    }

    func includes(_ card: RecipeCard) -> Bool {
        switch self {
        case .all: true
        case .full: card.hasContent
        case .placeholders: card.isPlaceholder
        case .favorites: card.starred
        }
    }
}

struct CollectionDetailView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let collectionId: String

    @State private var collection: RecipeCollection?
    @State private var cards: [RecipeCard] = []
    @State private var notes: [CollectionNote] = []
    @State private var filterText = ""
    @State private var filter: CollectionRecipeFilter = .all
    @State private var sort: CollectionRecipeSort = .manual
    @State private var showingRecipeEditor = false
    @State private var showingScanPages = false
    @State private var showingEditCollection = false
    @State private var confirmingDelete = false
    @State private var editingNote: CollectionNote?
    @State private var addingNote = false
    @State private var recipePendingDelete: RecipeCard?
    @State private var movingRecipe: RecipeCard?
    @State private var errorMessage: String?
    @State private var didLoad = false

    /// A co-member's household-shared collection is read-only.
    private var isReadOnly: Bool {
        collection?.ownerId != model.currentOwnerId || collection?.sharedWithHouseholdId != nil
    }

    private var visibleCards: [RecipeCard] {
        let matched = cards.filter { card in
            guard filter.includes(card) else { return false }
            if filterText.isEmpty { return true }
            return card.title.localizedCaseInsensitiveContains(filterText)
        }
        return sort.sorted(matched)
    }

    /// Drag-to-reorder only makes sense on the unfiltered manual order.
    private var canReorder: Bool {
        !isReadOnly && sort == .manual && filter == .all && filterText.isEmpty
    }

    private var moveTargets: [CollectionSummary] {
        model.collectionSummaries.filter { $0.id != collectionId && $0.ownerId == model.currentOwnerId && !$0.isHouseholdShared }
    }

    var body: some View {
        List {
            if let collection {
                CollectionHeader(collection: collection, cards: cards)
            }

            notesSection

            recipesSection
        }
        .navigationTitle(collection?.title ?? "Collection")
        .searchable(text: $filterText, prompt: "Filter recipes")
        .refreshable {
            await model.syncNow()
            load()
        }
        .toolbar { toolbarContent }
        .sheet(isPresented: $showingRecipeEditor, onDismiss: load) {
            RecipeEditorView(collectionId: collectionId, existing: nil)
        }
        .navigationDestination(isPresented: $showingScanPages) {
            ScanPagesView(
                suggestedName: collection?.title ?? "",
                initialCollectionId: collectionId
            )
        }
        .sheet(isPresented: $showingEditCollection, onDismiss: load) {
            if let collection {
                EditCollectionSheet(collection: collection)
            }
        }
        .sheet(isPresented: $addingNote, onDismiss: load) {
            CollectionNoteEditor(collectionId: collectionId, existing: nil, nextSortOrder: (notes.map(\.sortOrder).max() ?? -1) + 1, readOnly: false)
        }
        .sheet(item: $editingNote, onDismiss: load) { note in
            CollectionNoteEditor(
                collectionId: collectionId, existing: note, nextSortOrder: note.sortOrder,
                readOnly: isReadOnly || note.ownerId != model.currentOwnerId || note.sharedWithHouseholdId != nil
            )
        }
        .confirmationDialog(
            "Delete \"\(collection?.title ?? "this collection")\"?",
            isPresented: $confirmingDelete,
            titleVisibility: .visible
        ) {
            Button("Delete Collection and \(cards.count) \(cards.count == 1 ? "Recipe" : "Recipes")", role: .destructive) {
                deleteCollection()
            }
        } message: {
            Text("This removes the collection and every recipe in it from all your devices.")
        }
        .confirmationDialog(
            "Delete Recipe?",
            isPresented: Binding(get: { recipePendingDelete != nil }, set: { if !$0 { recipePendingDelete = nil } }),
            titleVisibility: .visible,
            presenting: recipePendingDelete
        ) { card in
            Button("Delete Recipe", role: .destructive) { deleteRecipe(card) }
        } message: { card in
            Text("Delete \"\(card.title)\" from this collection?")
        }
        .sheet(item: $movingRecipe, onDismiss: load) { card in
            MoveRecipeSheet(card: card, targets: moveTargets)
        }
        .alert("Something went wrong", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
        .overlay {
            if didLoad && collection == nil {
                ContentUnavailableView("Collection Not Found", systemImage: "questionmark.folder", description: Text("It may have been deleted on another device."))
            }
        }
        .onLibraryChanges(model, onError: { errorMessage = $0 }) { _ in load() }
        .id(collectionId)
    }

    // MARK: Sections

    @ViewBuilder
    private var notesSection: some View {
        if !notes.isEmpty || !isReadOnly {
            Section {
                ForEach(notes) { note in
                    Button {
                        editingNote = note
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(note.title).font(.subheadline.weight(.semibold))
                                if let pages = note.pageNumbers, !pages.isEmpty {
                                    Text("p. \(pages.map(String.init).joined(separator: ", "))")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Text(note.body).font(.caption).foregroundStyle(.secondary).lineLimit(3)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .swipeActions(edge: .trailing) {
                        if canEdit(note) {
                            Button(role: .destructive) {
                                deleteNote(note)
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                        }
                    }
                    .contextMenu {
                        if canEdit(note) {
                            Button("Edit Note", systemImage: "pencil") { editingNote = note }
                            Button("Delete Note", systemImage: "trash", role: .destructive) { deleteNote(note) }
                        }
                    }
                }
                if !isReadOnly {
                    Button {
                        addingNote = true
                    } label: {
                        Label("Add Note", systemImage: "note.text.badge.plus")
                    }
                }
            } header: {
                Text("Collection Notes")
            }
        }
    }

    private var recipesSection: some View {
        Section {
            filterChips
                .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
                .listRowBackground(Color.clear)

            if visibleCards.isEmpty {
                Text(cards.isEmpty ? "No recipes in this collection yet." : "No recipes match this filter.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            ForEach(visibleCards) { card in
                recipeRow(card)
                    .moveDisabled(!canReorder)
            }
            .onMove { source, destination in
                guard canReorder else { return }
                move(from: source, to: destination)
            }
        } header: {
            Text("Recipes (\(visibleCards.count))")
        }
    }

    @ViewBuilder
    private func recipeRow(_ card: RecipeCard) -> some View {
        NavigationLink {
            RecipeDetailView(recipeId: card.id)
        } label: {
            RecipeCardRow(card: card)
        }
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            if !isReadOnly {
                Button {
                    toggleStar(card)
                } label: {
                    Label(card.starred ? "Unstar" : "Star", systemImage: card.starred ? "heart.slash" : "heart")
                }
                .tint(.pink)
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if !isReadOnly {
                Button(role: .destructive) {
                    recipePendingDelete = card
                } label: {
                    Label("Delete", systemImage: "trash")
                }
                if !moveTargets.isEmpty {
                    Button {
                        movingRecipe = card
                    } label: {
                        Label("Move", systemImage: "folder")
                    }
                    .tint(.indigo)
                }
            }
        }
        .contextMenu { recipeContextMenu(card) }
    }

    private var filterChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(CollectionRecipeFilter.allCases) { option in
                    let count = cards.filter(option.includes).count
                    Button {
                        filter = option
                    } label: {
                        Text("\(option.label) \(count)")
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(filter == option ? Color.orange : Color.secondary.opacity(0.12), in: Capsule())
                            .foregroundStyle(filter == option ? Color.white : Color.primary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal)
        }
    }

    @ViewBuilder
    private func recipeContextMenu(_ card: RecipeCard) -> some View {
        if !isReadOnly {
            Button(card.starred ? "Unstar" : "Star", systemImage: card.starred ? "heart.slash" : "heart") { toggleStar(card) }
            if !moveTargets.isEmpty {
                Button("Move to…", systemImage: "folder") { movingRecipe = card }
            }
            Divider()
            Button("Delete Recipe", systemImage: "trash", role: .destructive) { recipePendingDelete = card }
        }
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .automatic) {
            Menu {
                Picker("Sort", selection: $sort) {
                    ForEach(CollectionRecipeSort.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.inline)
            } label: {
                Label("Sort", systemImage: "arrow.up.arrow.down")
            }
        }
        ToolbarItem(placement: .primaryAction) {
            Menu {
                Button("Add Recipe", systemImage: "plus") { showingRecipeEditor = true }
                Button("Scan Pages", systemImage: "camera.viewfinder") { showingScanPages = true }
                Button("Add Note", systemImage: "note.text.badge.plus") { addingNote = true }
                Divider()
                Button("Edit Collection", systemImage: "pencil") { showingEditCollection = true }
                Button("Delete Collection", systemImage: "trash", role: .destructive) { confirmingDelete = true }
                    .disabled(model.isSyncing)
            } label: {
                Label("Actions", systemImage: "ellipsis.circle")
            }
            .disabled(isReadOnly)
        }
        #if os(iOS)
        if canReorder && cards.count > 1 {
            ToolbarItem(placement: .automatic) { EditButton() }
        }
        #endif
    }

    // MARK: Actions

    private func load() {
        guard let repo = model.repository else { return }
        do {
            let record = try repo.fetchCollectionRecord(id: collectionId)
            let visible = record.flatMap { row -> CollectionRecord? in
                guard !row.deleted, row.ownerId == model.currentOwnerId
                    || (row.sharedWithHouseholdId != nil && row.sharedWithHouseholdId == model.session?.householdId)
                else { return nil }
                return row
            }
            collection = visible?.toDomain()
            cards = try visible.map { _ in try repo.listRecipeCards(collectionId: collectionId) } ?? []
            notes = try visible.map { _ in
                try repo.listCollectionNotes(collectionId: collectionId).filter { note in
                    note.ownerId == model.currentOwnerId || (note.sharedWithHouseholdId != nil
                        && note.sharedWithHouseholdId == model.session?.householdId)
                }
            } ?? []
            didLoad = true
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func canEdit(_ note: CollectionNote) -> Bool {
        !isReadOnly && note.ownerId == model.currentOwnerId && note.sharedWithHouseholdId == nil
    }

    private func perform(_ action: () throws -> Void) {
        guard !isReadOnly else { return }
        do {
            try action()
            model.refreshOutboxCount()
        } catch {
            errorMessage = error.localizedDescription
        }
        load()
    }

    private func move(from source: IndexSet, to destination: Int) {
        var ids = cards.map(\.id)
        ids.move(fromOffsets: source, toOffset: destination)
        perform { try model.repository?.reorderRecipes(collectionId: collectionId, orderedRecipeIds: ids) }
    }

    private func toggleStar(_ card: RecipeCard) {
        perform { _ = try model.repository?.toggleStarred(recipeId: card.id) }
    }

    private func deleteRecipe(_ card: RecipeCard) {
        guard !model.isSyncing else {
            errorMessage = "Try deleting the recipe again after sync finishes."
            return
        }
        perform { try model.repository?.deleteRecipe(id: card.id, ownerId: model.currentOwnerId) }
    }

    private func deleteNote(_ note: CollectionNote) {
        guard canEdit(note) else { return }
        perform { try model.repository?.deleteCollectionNote(id: note.id) }
    }

    private func deleteCollection() {
        guard !isReadOnly, let repo = model.repository else { return }
        guard !model.isSyncing else {
            errorMessage = "Try deleting the collection again after sync finishes."
            return
        }
        do {
            try repo.deleteCollection(id: collectionId, ownerId: model.currentOwnerId)
            model.refreshOutboxCount()
            if model.selectedSidebarItem == .collection(collectionId) {
                model.selectedSidebarItem = .library
            }
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

// MARK: - Header

private struct CollectionHeader: View {
    let collection: RecipeCollection
    let cards: [RecipeCard]

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            if let cover = collection.coverImagePath, !cover.isEmpty {
                RemoteCoverImage(path: cover, width: 240) {
                    Color.orange.opacity(0.12)
                }
                .frame(width: 72, height: 96)
                .clipShape(RoundedRectangle(cornerRadius: 8))
            }
            VStack(alignment: .leading, spacing: 4) {
                if let author = collection.author, !author.isEmpty {
                    Text(author).font(.subheadline)
                }
                if let description = collection.description, !description.isEmpty {
                    Text(description).font(.caption).foregroundStyle(.secondary).lineLimit(4)
                }
                if let url = collection.sourceUrl, let link = URL(string: url),
                   let scheme = link.scheme?.lowercased(), ["http", "https"].contains(scheme), link.host != nil {
                    Link(url, destination: link).font(.caption).lineLimit(1)
                }
                HStack(spacing: 10) {
                    let filled = cards.filter(\.hasContent).count
                    Text("\(filled)/\(cards.count) filled in")
                    if collection.isPublic { Label("Public", systemImage: "globe") }
                    if collection.isHouseholdShared { Label("Household · read-only", systemImage: "person.2.fill") }
                    if collection.forkedFrom != nil { Label("Forked", systemImage: "arrow.triangle.branch") }
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }
}

// MARK: - Move

private struct MoveRecipeSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let card: RecipeCard
    let targets: [CollectionSummary]
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            List {
                if let errorMessage {
                    Text(errorMessage).foregroundStyle(.red).font(.footnote)
                }
                ForEach(targets) { target in
                    Button {
                        move(to: target)
                    } label: {
                        HStack {
                            Text(target.title)
                            Spacer()
                            Text("\(target.recipeCount)").foregroundStyle(.secondary).font(.caption)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(model.isSyncing)
                }
                if model.isSyncing {
                    Text("Wait for the current sync to finish before moving the recipe.")
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Move \"\(card.title)\"")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 340, minHeight: 360)
        #endif
    }

    private func move(to target: CollectionSummary) {
        guard !model.isSyncing, let repo = model.repository else { return }
        do {
            try repo.moveRecipe(recipeId: card.id, toCollectionId: target.id, ownerId: model.currentOwnerId)
            model.refreshOutboxCount()
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
