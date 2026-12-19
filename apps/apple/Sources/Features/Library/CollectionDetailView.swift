import CookYourBooksData
import CookYourBooksDomain
import CookYourBooksSync
import SwiftUI

/// Cover / List / Index browse modes (web `CollectionRecipeBrowser`).
enum CollectionViewMode: String, CaseIterable, Identifiable {
    case covers, list, index
    var id: String { rawValue }

    var label: String {
        switch self {
        case .covers: "Covers"
        case .list: "List"
        case .index: "Index"
        }
    }

    var systemImage: String {
        switch self {
        case .covers: "square.grid.2x2"
        case .list: "list.bullet"
        case .index: "list.number"
        }
    }
}

enum CollectionRecipeSort: String, CaseIterable, Identifiable {
    case manual, title, pageNumber, recentlyMade, starredFirst
    var id: String { rawValue }

    var label: String {
        switch self {
        case .manual: "Manual Order"
        case .title: "Title A–Z"
        case .pageNumber: "Page Number"
        case .recentlyMade: "Recently Made"
        case .starredFirst: "Starred First"
        }
    }

    /// `lastMade` is recipe id → latest COOKED `YYYY-MM-DD` (only `.recentlyMade` reads it).
    func sorted(_ cards: [RecipeCard], lastMade: [String: String] = [:]) -> [RecipeCard] {
        let byTitle: (RecipeCard, RecipeCard) -> Bool = { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        switch self {
        case .manual:
            return cards
        case .title:
            return cards.sorted(by: byTitle)
        case .pageNumber:
            return cards.sorted { a, b in
                switch (a.parsedPageNumbers.min(), b.parsedPageNumbers.min()) {
                case let (pa?, pb?): return pa != pb ? pa < pb : byTitle(a, b)
                case (.some, .none): return true
                case (.none, .some): return false
                case (.none, .none): return byTitle(a, b)
                }
            }
        case .recentlyMade:
            return RecentlyMadeOrder.sorted(cards, lastMade: lastMade, id: \.id, title: \.title)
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

    /// Defaults to `.full` when the collection has at least one full recipe
    /// (hiding TOC-only placeholders), and `.all` when it only contains TOC entries.
    static func defaultFilter(for cards: [RecipeCard]) -> CollectionRecipeFilter {
        cards.contains(where: \.hasContent) ? .full : .all
    }
}

/// Read-only household-sharing status for an owned collection (web
/// `CollectionShareSection`): sharing is library-wide, so this only reflects
/// the membership flag.
enum HouseholdShareStatus: Equatable {
    case shared(householdName: String)
    case notSharing
    case noHousehold
}

/// "p. 12, 14" (web `formatPages`).
func formattedPages(_ card: RecipeCard) -> String? {
    let pages = card.parsedPageNumbers
    return pages.isEmpty ? nil : "p. \(pages.map(String.init).joined(separator: ", "))"
}

struct CollectionDetailView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif
    let collectionId: String

    @State private var collection: RecipeCollection?
    @State private var cards: [RecipeCard] = []
    @State private var notes: [CollectionNote] = []
    @State private var lastMade: [String: String] = [:]
    @State private var filterText = ""
    /// Ids matching `filterText` by title OR ingredient name; nil = no active query.
    @State private var matchingIds: Set<String>?
    @State private var filter: CollectionRecipeFilter = .all
    @State private var initializedFilterCollectionId: String?
    @State private var userSelectedFilter = false
    @AppStorage("cookyourbooks.sort.collection.v1") private var sortRaw = CollectionRecipeSort.manual.rawValue
    @State private var viewMode: CollectionViewMode = .covers
    @State private var openRecipeId: String?
    @State private var showingRecipeEditor = false
    @State private var showingScanPages = false
    @State private var showingEditCollection = false
    @State private var showingCleanTitles = false
    @State private var confirmingDelete = false
    @State private var editingNote: CollectionNote?
    @State private var addingNote = false
    @State private var recipePendingDelete: RecipeCard?
    @State private var movingRecipe: RecipeCard?
    @State private var errorMessage: String?
    @State private var statusMessage: String?
    @State private var householdStatus: HouseholdShareStatus?
    @State private var isQueuingCovers = false
    /// Non-nil while a cover job is being followed. Drives a view-owned
    /// `.task(id:)` (cancelled on disappear/account switch, cleared on finish).
    @State private var coverFollow: CoverFollowJob?
    @State private var didLoad = false

    private var sort: CollectionRecipeSort { CollectionRecipeSort(rawValue: sortRaw) ?? .manual }

    /// A co-member's household-shared collection is read-only.
    private var isReadOnly: Bool {
        collection?.ownerId != model.currentOwnerId || collection?.sharedWithHouseholdId != nil
    }

    private var trimmedQuery: String { filterText.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var visibleCards: [RecipeCard] {
        let query = trimmedQuery
        let matched = cards.filter { card in
            guard filter.includes(card) else { return false }
            if query.isEmpty { return true }
            return matchingIds?.contains(card.id) ?? card.title.localizedCaseInsensitiveContains(query)
        }
        let sorted = sort.sorted(matched, lastMade: lastMade)
        guard viewMode == .covers else { return sorted }
        // Covers lead (stable partition over the chosen sort), like the web gallery.
        return sorted.filter { !($0.coverImagePath ?? "").isEmpty } + sorted.filter { ($0.coverImagePath ?? "").isEmpty }
    }

    /// Drag-to-reorder only makes sense on the unfiltered manual order in List view.
    private var canReorder: Bool {
        let unfiltered = filter == .all || (filter == .full && cards.allSatisfy(\.hasContent))
        return !isReadOnly && viewMode == .list && sort == .manual && unfiltered && trimmedQuery.isEmpty
    }

    private var moveTargets: [CollectionSummary] {
        model.collectionSummaries.filter { $0.id != collectionId && $0.ownerId == model.currentOwnerId && !$0.isHouseholdShared }
    }

    private var isOnline: Bool { model.isOnlineSession }

    private var publicURL: URL? {
        guard let collection, collection.isPublic, collection.moderationState != .takenDown else { return nil }
        return RecipeShareLinks.canonicalOrigin.appending(path: "collections/\(collection.id)")
    }

    private var coverColumns: Int {
        #if os(iOS)
        horizontalSizeClass == .regular ? 4 : 2
        #else
        3
        #endif
    }

    private var indexColumns: Int {
        #if os(iOS)
        horizontalSizeClass == .regular ? 2 : 1
        #else
        2
        #endif
    }

    var body: some View {
        List {
            if let collection {
                CollectionHeader(
                    collection: collection,
                    cards: cards,
                    householdStatus: isReadOnly ? nil : householdStatus
                )
            }

            if let statusMessage {
                Section {
                    HStack(alignment: .top) {
                        Label(statusMessage, systemImage: "sparkles")
                            .font(.callout)
                        Spacer()
                        Button {
                            self.statusMessage = nil
                        } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Dismiss")
                    }
                }
            }

            notesSection

            recipesSection
        }
        .navigationTitle(collection?.title ?? "Collection")
        .searchable(text: $filterText, prompt: "Filter by recipe or ingredient")
        .refreshable {
            await model.syncNow()
            load()
        }
        .toolbar { toolbarContent }
        .navigationDestination(item: $openRecipeId) { id in
            RecipeDetailView(recipeId: id)
        }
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
        .sheet(isPresented: $showingCleanTitles, onDismiss: load) {
            CleanRecipeTitlesSheet(
                collectionId: collectionId,
                collectionTitle: collection?.title ?? "Collection",
                cards: cards
            ) { renamedCount in
                if renamedCount > 0 {
                    statusMessage = "Updated \(renamedCount) recipe \(renamedCount == 1 ? "title" : "titles")."
                }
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
        .onChange(of: filterText) { _, _ in refreshSearch() }
        .onLibraryChanges(model, onError: { errorMessage = $0 }) { _ in load() }
        .task(id: HouseholdStatusKey(online: isOnline, householdId: model.session?.householdId, owned: !isReadOnly && collection != nil)) {
            await loadHouseholdStatus()
        }
        .task(id: CoverFollowKey(job: coverFollow, ownerId: model.currentOwnerId)) {
            guard let job = coverFollow else { return }
            switch job.kind {
            case .recipeCovers: await model.followCoverJobs()
            case .collectionCover: await model.followCollectionCoverJob()
            }
            if coverFollow == job { coverFollow = nil }
        }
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
        let visible = visibleCards
        return Section {
            browseControls
                .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
                .listRowBackground(Color.clear)

            if sort == .recentlyMade && !cards.contains(where: { lastMade[$0.id] != nil }) {
                Text("Nothing made yet — log a cook with “I Made This” from a recipe page to see your most recent dishes first.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if visible.isEmpty {
                Text(emptyMessage)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            switch viewMode {
            case .list:
                ForEach(visible) { card in
                    recipeRow(card)
                        .moveDisabled(!canReorder)
                }
                .onMove { source, destination in
                    guard canReorder else { return }
                    move(from: source, to: destination)
                }
            case .covers:
                ForEach(CardRow.chunk(visible, size: coverColumns)) { row in
                    HStack(alignment: .top, spacing: 12) {
                        ForEach(row.cards) { card in coverCell(card) }
                        ForEach(0..<(coverColumns - row.cards.count), id: \.self) { _ in
                            Color.clear.frame(maxWidth: .infinity, maxHeight: 1)
                        }
                    }
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12))
                }
            case .index:
                ForEach(CardRow.chunk(visible, size: indexColumns)) { row in
                    HStack(alignment: .firstTextBaseline, spacing: 24) {
                        ForEach(row.cards) { card in indexCell(card) }
                        ForEach(0..<(indexColumns - row.cards.count), id: \.self) { _ in
                            Color.clear.frame(maxWidth: .infinity, maxHeight: 1)
                        }
                    }
                    .listRowInsets(EdgeInsets(top: 3, leading: 16, bottom: 3, trailing: 16))
                }
            }
        } header: {
            Text(visible.count == cards.count
                 ? "Recipes (\(cards.count))"
                 : "Recipes (\(visible.count) of \(cards.count))")
        } footer: {
            if viewMode == .list && !isReadOnly && cards.count > 1 && !canReorder {
                Text("Drag-to-reorder is available in Manual Order with no active filter.")
            }
        }
    }

    private var emptyMessage: String {
        if cards.isEmpty { return "No recipes in this collection yet." }
        if filter == .favorites && trimmedQuery.isEmpty { return "No favorites yet — tap the ♡ on a recipe to add one." }
        if !trimmedQuery.isEmpty { return "No recipes match “\(trimmedQuery)”." }
        return "No recipes match this filter."
    }

    private var browseControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("View", selection: $viewMode) {
                ForEach(CollectionViewMode.allCases) { mode in
                    Label(mode.label, systemImage: mode.systemImage).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal)
            .accessibilityLabel("View")

            filterChips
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

    /// One 3:2 cover card (web `RecipeGalleryGrid` cell): cover art, title,
    /// page badge, and a heart toggle on the cover corner.
    private func coverCell(_ card: RecipeCard) -> some View {
        Button {
            openRecipeId = card.id
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Color.clear
                    .aspectRatio(3 / 2, contentMode: .fit)
                    .overlay { RecipeCoverArt(card: card, width: 480) }
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                Text(card.title)
                    .font(.subheadline.weight(card.isPlaceholder ? .regular : .medium))
                    .foregroundStyle(card.isPlaceholder ? Color.secondary : Color.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                if let pages = formattedPages(card) {
                    Text(pages).font(.caption2).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .overlay(alignment: .topTrailing) {
            FavoriteHeart(starred: card.starred, title: card.title, editable: !isReadOnly) {
                toggleStar(card)
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .contextMenu { recipeContextMenu(card) }
        .accessibilityElement(children: .contain)
    }

    /// Dense title + page entry (web `RecipeIndex`).
    private func indexCell(_ card: RecipeCard) -> some View {
        Button {
            openRecipeId = card.id
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if card.starred {
                    Image(systemName: "heart.fill")
                        .font(.caption2)
                        .foregroundStyle(.pink)
                        .accessibilityLabel("Favorite")
                }
                Text(card.title)
                    .font(card.isPlaceholder ? Font.callout : Font.callout.weight(.medium))
                    .foregroundStyle(card.isPlaceholder ? Color.secondary : Color.primary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                if let pages = formattedPages(card) {
                    Text(pages)
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu { recipeContextMenu(card) }
    }

    private var filterChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(CollectionRecipeFilter.allCases) { option in
                    let count = cards.filter(option.includes).count
                    Button {
                        userSelectedFilter = true
                        initializedFilterCollectionId = collectionId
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
                Picker("Sort", selection: $sortRaw) {
                    ForEach(CollectionRecipeSort.allCases) { Text($0.label).tag($0.rawValue) }
                }
                .pickerStyle(.inline)
                Picker("View", selection: $viewMode) {
                    ForEach(CollectionViewMode.allCases) { Label($0.label, systemImage: $0.systemImage).tag($0) }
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
                Button("Clean Up Recipe Titles…", systemImage: "textformat.abc") { showingCleanTitles = true }
                    .disabled(cards.isEmpty)
                if let publicURL {
                    Button("Copy Public Link", systemImage: "link") { copyPublicLink(publicURL) }
                    ShareLink(item: publicURL) {
                        Label("Share Public Link", systemImage: "square.and.arrow.up")
                    }
                }
                Divider()
                Section("AI Covers") {
                    Button("Generate AI Collection Cover", systemImage: "sparkles") { generateCollectionCover() }
                        .disabled(!isOnline || isQueuingCovers)
                    Button("Generate Missing Recipe Covers", systemImage: "photo.stack") { generateRecipeCovers() }
                        .disabled(!isOnline || isQueuingCovers || AppModel.recipesMissingCovers(cards).isEmpty)
                }
                Divider()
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

    // MARK: Loading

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
            lastMade = try repo.lastMadeByRecipe(ownerId: model.currentOwnerId, householdId: model.session?.householdId)
            if !cards.isEmpty, !userSelectedFilter, initializedFilterCollectionId != collectionId {
                filter = CollectionRecipeFilter.defaultFilter(for: cards)
                initializedFilterCollectionId = collectionId
            }
            refreshSearch()
            didLoad = true
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Title OR ingredient-name match, resolved by SQLite over the
    /// lowercased `ingredients_text` column (web `recipeMatches`).
    private func refreshSearch() {
        let query = trimmedQuery
        guard !query.isEmpty, let repo = model.repository else {
            matchingIds = nil
            return
        }
        matchingIds = try? repo.searchCollectionRecipeIds(collectionId: collectionId, query: query)
    }

    private struct HouseholdStatusKey: Hashable {
        let online: Bool
        let householdId: String?
        let owned: Bool
    }

    private func loadHouseholdStatus() async {
        guard isOnline, !isReadOnly, collection != nil else {
            householdStatus = nil
            return
        }
        do {
            let mine = try await model.supabaseClient.fetchMyHousehold()
            guard !Task.isCancelled else { return }
            if let mine {
                householdStatus = mine.libraryShared ? .shared(householdName: mine.household.name) : .notSharing
            } else {
                householdStatus = .noHousehold
            }
        } catch {
            // Status is decorative; leave it unknown rather than alerting.
            if !Task.isCancelled { householdStatus = nil }
        }
    }

    // MARK: Actions

    private func canEdit(_ note: CollectionNote) -> Bool {
        !isReadOnly && note.ownerId == model.currentOwnerId && note.sharedWithHouseholdId == nil
    }

    private func perform(_ action: () throws -> Void) {
        guard !isReadOnly else { return }
        do {
            try action()
            model.scheduleLibraryPush()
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
            model.scheduleLibraryPush()
            if model.selectedSidebarItem == .collection(collectionId) {
                model.selectedSidebarItem = .library
            }
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func copyPublicLink(_ url: URL) {
        SettingsPasteboard.copy(url.absoluteString)
        statusMessage = "Public link copied: \(url.absoluteString)"
    }

    private func generateCollectionCover() {
        runCoverJob(follow: .collectionCover) {
            try await model.generateCollectionCover(collectionId: collectionId)
        }
    }

    private func generateRecipeCovers() {
        runCoverJob(follow: .recipeCovers) {
            try await model.generateMissingRecipeCovers(cards: cards)
        }
    }

    enum CoverFollow: Hashable { case collectionCover, recipeCovers }
    struct CoverFollowJob: Hashable {
        let kind: CoverFollow
        let token = UUID()
    }
    private struct CoverFollowKey: Hashable {
        let job: CoverFollowJob?
        let ownerId: String
    }

    private func runCoverJob(follow: CoverFollow, _ work: @escaping @MainActor () async throws -> CoverGenerationOutcome) {
        guard isOnline, !isReadOnly, !isQueuingCovers else { return }
        isQueuingCovers = true
        statusMessage = nil
        let ownerId = model.currentOwnerId
        Task {
            defer { isQueuingCovers = false }
            do {
                let outcome = try await work()
                // Account switched mid-enqueue: don't start polling for it.
                guard model.currentOwnerId == ownerId else { return }
                statusMessage = outcome.message
                switch (follow, outcome) {
                case (.recipeCovers, .recipeCoversQueued(let n)) where n > 0:
                    coverFollow = CoverFollowJob(kind: .recipeCovers)
                case (.collectionCover, _):
                    coverFollow = CoverFollowJob(kind: .collectionCover)
                default:
                    break
                }
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}

// MARK: - Shared cover pieces

/// A recipe's cover, or a warm placeholder for cover-less recipes.
struct RecipeCoverArt: View {
    let card: RecipeCard
    let width: Int

    var body: some View {
        if let path = card.coverImagePath, !path.isEmpty {
            RemoteCoverImage(path: path, width: width) { placeholder }
        } else {
            placeholder
        }
    }

    private var placeholder: some View {
        LinearGradient(
            colors: [Color.orange.opacity(0.22), Color.orange.opacity(0.08)],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
        .overlay {
            Image(systemName: card.isPlaceholder ? "book.pages" : "fork.knife")
                .font(.title2)
                .foregroundStyle(Color.orange.opacity(0.55))
        }
    }
}

/// Heart toggle overlaid on a cover corner (read-only cards only show a filled heart).
struct FavoriteHeart: View {
    let starred: Bool
    let title: String
    let editable: Bool
    let toggle: () -> Void

    var body: some View {
        if editable {
            Button(action: toggle) {
                heart
            }
            .buttonStyle(.plain)
            .accessibilityLabel(starred ? "Remove \(title) from favorites" : "Favorite \(title)")
        } else if starred {
            heart.accessibilityLabel("Favorite")
        }
    }

    private var heart: some View {
        Image(systemName: starred ? "heart.fill" : "heart")
            .font(.body.weight(.semibold))
            .foregroundStyle(starred ? Color.pink : Color.white)
            .padding(7)
            .background(Color.black.opacity(0.3), in: Circle())
            .padding(6)
    }
}

/// A row of grid cells for the List-backed cover / index grids (each row is
/// its own lazily-built List row).
struct CardRow: Identifiable {
    let id: String
    let cards: [RecipeCard]

    static func chunk(_ cards: [RecipeCard], size: Int) -> [CardRow] {
        let size = max(1, size)
        return stride(from: 0, to: cards.count, by: size).map { start in
            let slice = Array(cards[start..<min(start + size, cards.count)])
            return CardRow(id: slice.map(\.id).joined(separator: "|"), cards: slice)
        }
    }
}

extension AppModel {
    /// Collection covers land via the normal collection pull; there is no
    /// client-readable progress table, so pull a few times while the worker runs.
    func followCollectionCoverJob() async {
        for delay in [20, 30, 45, 60] {
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard !Task.isCancelled, isOnlineSession else { return }
            do { try await waitForCurrentSync() } catch { return }
            guard !Task.isCancelled, isOnlineSession else { return }
            await syncNow()
        }
    }
}

// MARK: - Header

private struct CollectionHeader: View {
    let collection: RecipeCollection
    let cards: [RecipeCard]
    let householdStatus: HouseholdShareStatus?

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

                if collection.moderationState == .takenDown {
                    Label("Taken down by a moderator\(collection.moderationReason.map { ": \($0)" } ?? "")", systemImage: "exclamationmark.shield")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }

                switch householdStatus {
                case .shared(let name):
                    Label("Shared with \(name)", systemImage: "person.2.fill")
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.green.opacity(0.14), in: Capsule())
                        .foregroundStyle(Color.green)
                        .accessibilityHint("Your whole library is shared with your household. Manage it in Household settings.")
                case .notSharing:
                    Label("Library sharing is off", systemImage: "person.2.slash")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                case .noHousehold, .none:
                    EmptyView()
                }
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
            model.scheduleLibraryPush()
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
