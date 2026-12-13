import CookYourBooksData
import CookYourBooksDomain
import CookYourBooksSync
import SwiftUI

enum LibrarySort: String, CaseIterable, Identifiable {
    case titleAscending
    case recentlyUpdated
    case mostRecipes

    var id: String { rawValue }

    var label: String {
        switch self {
        case .titleAscending: "Title A–Z"
        case .recentlyUpdated: "Recently Updated"
        case .mostRecipes: "Most Recipes"
        }
    }

    var systemImage: String {
        switch self {
        case .titleAscending: "textformat.abc"
        case .recentlyUpdated: "clock.arrow.circlepath"
        case .mostRecipes: "number"
        }
    }

    func sorted(_ items: [CollectionSummary]) -> [CollectionSummary] {
        switch self {
        case .titleAscending:
            items.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        case .recentlyUpdated:
            items.sorted { $0.updatedAt != $1.updatedAt ? $0.updatedAt > $1.updatedAt : $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        case .mostRecipes:
            items.sorted { $0.recipeCount != $1.recipeCount ? $0.recipeCount > $1.recipeCount : $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        }
    }
}

struct LibraryView: View {
    @Environment(AppModel.self) private var model
    @State private var filterText = ""
    @State private var selectedSourceType: SourceType?
    @State private var showingNewCollection = false
    @AppStorage("cookyourbooks.library.sort") private var sortRaw = LibrarySort.titleAscending.rawValue

    private var sort: LibrarySort { LibrarySort(rawValue: sortRaw) ?? .titleAscending }

    private var filtered: [CollectionSummary] {
        let matches = model.collectionSummaries.filter { item in
            guard item.ownerId == model.currentOwnerId || (item.sharedWithHouseholdId != nil
                && item.sharedWithHouseholdId == model.session?.householdId) else { return false }
            if let type = selectedSourceType, item.typedSourceType != type { return false }
            if filterText.isEmpty { return true }
            return item.title.localizedCaseInsensitiveContains(filterText)
                || (item.author?.localizedCaseInsensitiveContains(filterText) ?? false)
        }
        return sort.sorted(matches)
    }

    private let columns = [GridItem(.adaptive(minimum: 160, maximum: 240), spacing: 16)]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let err = model.lastSyncError {
                    Label(err, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                        .padding(.horizontal)
                }

                QuickAccessStrip()

                Picker("Type", selection: $selectedSourceType) {
                    Text("All").tag(Optional<SourceType>.none)
                    Text("Cookbooks").tag(Optional(SourceType.publishedBook))
                    Text("Personal").tag(Optional(SourceType.personal))
                    Text("Web").tag(Optional(SourceType.website))
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)

                if filtered.isEmpty {
                    if model.collectionSummaries.isEmpty {
                        ContentUnavailableView {
                            Label("No Collections Yet", systemImage: "books.vertical")
                        } description: {
                            Text("Add a cookbook or personal collection to start building your library, or fork one from Discover.")
                        } actions: {
                            Button("New Collection") { showingNewCollection = true }
                                .buttonStyle(.borderedProminent)
                                .tint(.orange)
                        }
                        .padding(.top, 32)
                    } else {
                        ContentUnavailableView.search(text: filterText)
                            .padding(.top, 32)
                    }
                } else {
                    LazyVGrid(columns: columns, spacing: 16) {
                        ForEach(filtered) { summary in
                            NavigationLink {
                                CollectionDetailView(collectionId: summary.id)
                            } label: {
                                CollectionCardView(summary: summary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal)
                }
            }
            .padding(.vertical)
        }
        .navigationTitle("Library")
        .searchable(text: $filterText, prompt: "Filter collections")
        .refreshable { await model.syncNow() }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    showingNewCollection = true
                } label: {
                    Label("New Collection", systemImage: "plus")
                }
            }
            ToolbarItem(placement: .automatic) {
                Menu {
                    Picker("Sort", selection: $sortRaw) {
                        ForEach(LibrarySort.allCases) { option in
                            Label(option.label, systemImage: option.systemImage).tag(option.rawValue)
                        }
                    }
                    .pickerStyle(.inline)
                } label: {
                    Label("Sort", systemImage: "arrow.up.arrow.down")
                }
            }
            ToolbarItem(placement: .automatic) {
                Button {
                    Task { await model.syncNow() }
                } label: {
                    if model.isSyncing {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("Sync", systemImage: "arrow.triangle.2.circlepath")
                    }
                }
            }
        }
        .sheet(isPresented: $showingNewCollection) {
            NewCollectionSheet()
        }
    }
}

// MARK: - Quick access

private struct QuickAccessStrip: View {
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                tile("All Recipes", "fork.knife", .orange) { AllRecipesView(starredOnly: false) }
                tile("Favorites", "heart.fill", .pink) { AllRecipesView(starredOnly: true) }
                tile("Recently Viewed", "clock", .blue) { RecentlyViewedView() }
                tile("Tags", "tag", .purple) { TagBrowseView() }
                tile("Shopping List", "cart", .green) { ShoppingListView() }
                tile("Discover", "globe", .teal) { DiscoverView() }
            }
            .padding(.horizontal)
        }
    }

    private func tile<Destination: View>(
        _ title: String,
        _ systemImage: String,
        _ tint: Color,
        @ViewBuilder destination: @escaping () -> Destination
    ) -> some View {
        NavigationLink {
            destination()
        } label: {
            VStack(spacing: 6) {
                Image(systemName: systemImage)
                    .font(.title3)
                    .foregroundStyle(tint)
                    .frame(width: 40, height: 40)
                    .background(tint.opacity(0.14), in: Circle())
                Text(title)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }
            .frame(minWidth: 84)
            .padding(.vertical, 10)
            .padding(.horizontal, 6)
            .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
    }
}

// MARK: - Collection card

private struct CollectionCardView: View {
    let summary: CollectionSummary

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack(alignment: .topTrailing) {
                RoundedRectangle(cornerRadius: 12)
                    .fill(.orange.opacity(0.12))
                    .aspectRatio(4 / 3, contentMode: .fit)
                    .overlay {
                        if let cover = summary.coverImagePath, !cover.isEmpty {
                            RemoteCoverImage(path: cover, width: 400) {
                                Image(systemName: "book.closed.fill")
                                    .font(.largeTitle)
                                    .foregroundStyle(.orange.opacity(0.6))
                            }
                            .clipped()
                        } else {
                            Image(systemName: iconName)
                                .font(.largeTitle)
                                .foregroundStyle(.orange.opacity(0.65))
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 12))

                HStack(spacing: 4) {
                    if summary.isPublic {
                        Image(systemName: "globe")
                    }
                    if summary.isHouseholdShared {
                        Image(systemName: "person.2.fill")
                    }
                }
                .font(.caption2)
                .padding(summary.isPublic || summary.isHouseholdShared ? 6 : 0)
                .background {
                    if summary.isPublic || summary.isHouseholdShared {
                        Capsule().fill(.ultraThinMaterial)
                    }
                }
                .padding(8)
            }

            Text(summary.title)
                .font(.headline)
                .lineLimit(2)

            if let author = summary.author, !author.isEmpty {
                Text(author)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            HStack(spacing: 8) {
                Text("\(summary.recipeCount) \(summary.recipeCount == 1 ? "recipe" : "recipes")")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                if summary.starredCount > 0 {
                    Label("\(summary.starredCount)", systemImage: "heart.fill")
                        .font(.caption2)
                        .foregroundStyle(.pink)
                }
            }
        }
        .padding(10)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 14))
    }

    private var iconName: String {
        switch summary.typedSourceType {
        case .publishedBook: "book.closed.fill"
        case .personal: "folder.fill"
        case .website: "globe"
        }
    }
}

// MARK: - New collection

struct NewCollectionSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    @State private var collectionId = UUID().uuidString.lowercased()
    @State private var title = ""
    @State private var sourceType: SourceType = .publishedBook
    @State private var author = ""
    @State private var isbn = ""
    @State private var publisher = ""
    @State private var publicationYear = ""
    @State private var description = ""
    @State private var sourceUrl = ""

    @State private var stagedCover: PreparedCover?
    @State private var removeCover = false
    @State private var isPreparingCover = false
    @State private var catalogCoverPath: String?

    @State private var catalogQuery = ""
    @State private var catalogResults: [GlobalCookbookSummary] = []
    @State private var isSearchingCatalog = false
    @State private var catalogTask: Task<Void, Never>?
    @State private var hasMoreCatalogResults = false
    @State private var catalogMessage: String?
    @State private var selectedCatalogBook: GlobalCookbookSummary?
    @State private var tocEntries: [GlobalTocEntry] = []
    @State private var loadedTocId: String?
    @State private var tocError: String?
    @State private var tocAttempt = 0
    @State private var seedToc = true

    @State private var isSaving = false
    @State private var errorMessage: String?

    private var trimmedTitle: String { title.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var isLoadingToc: Bool {
        sourceType == .publishedBook && seedToc && tocError == nil
            && selectedCatalogBook.map { $0.id != loadedTocId } == true
    }
    private var canCreate: Bool {
        !trimmedTitle.isEmpty && !isSaving && !isPreparingCover && !isLoadingToc
            && !(sourceType == .publishedBook && seedToc && tocError != nil)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Kind", selection: $sourceType) {
                        Text("Cookbook").tag(SourceType.publishedBook)
                        Text("Personal").tag(SourceType.personal)
                        Text("Website").tag(SourceType.website)
                    }
                }

                if sourceType == .publishedBook {
                    catalogSection
                }

                Section("Details") {
                    TextField("Title", text: $title)
                    switch sourceType {
                    case .publishedBook:
                        TextField("Author", text: $author)
                        HStack {
                            TextField("ISBN", text: $isbn)
                                #if os(iOS)
                                .keyboardType(.numbersAndPunctuation)
                                #endif
                            if SupabaseClient.normalizeIsbn(isbn) != nil {
                                Button("Look Up") { lookUpIsbn() }
                                    .buttonStyle(.borderless)
                                    .disabled(isSearchingCatalog)
                            }
                        }
                        TextField("Publisher", text: $publisher)
                        TextField("Year", text: $publicationYear)
                            #if os(iOS)
                            .keyboardType(.numberPad)
                            #endif
                    case .personal:
                        TextField("Description", text: $description, axis: .vertical)
                            .lineLimit(2...5)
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
                        existingPath: sourceType == .publishedBook ? catalogCoverPath : nil,
                        staged: $stagedCover,
                        removeExisting: $removeCover,
                        isLoading: $isPreparingCover
                    )
                }

                if sourceType == .publishedBook, selectedCatalogBook != nil {
                    Section("Table of Contents") {
                        Toggle("Seed placeholder recipes", isOn: $seedToc)
                        if isLoadingToc {
                            ProgressView("Loading table of contents")
                        } else if let tocError, seedToc {
                            Text(tocError).font(.footnote).foregroundStyle(.red)
                            Button("Retry") {
                                self.tocError = nil
                                tocAttempt += 1
                            }
                        } else if seedToc {
                            Text("\(tocEntries.count) entries").foregroundStyle(.secondary)
                        }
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
            .navigationTitle("New Collection")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isSaving {
                        ProgressView()
                    } else {
                        Button("Create") { createCollection() }
                            .disabled(!canCreate)
                    }
                }
            }
        }
        .interactiveDismissDisabled(isSaving)
        .onDisappear { catalogTask?.cancel() }
        .onChange(of: catalogQuery) { _, _ in clearCatalogResults() }
        .onChange(of: sourceType) { _, _ in clearCatalogResults() }
        .onChange(of: isbn) { _, newValue in
            if let book = selectedCatalogBook, SupabaseClient.normalizeIsbn(newValue) != book.isbn {
                selectedCatalogBook = nil
                catalogCoverPath = nil
                tocEntries = []
                loadedTocId = nil
                tocError = nil
            }
        }
        .task(id: [selectedCatalogBook?.id ?? "", String(tocAttempt)]) { await loadToc() }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 520)
        #endif
    }

    private var catalogSection: some View {
        Section {
            HStack {
                TextField("Search title, author, or ISBN", text: $catalogQuery)
                    .autocorrectionDisabled()
                    .onSubmit { searchCatalog() }
                if isSearchingCatalog {
                    ProgressView().controlSize(.small)
                } else {
                    Button("Search") { searchCatalog() }
                        .buttonStyle(.borderless)
                        .disabled(catalogQuery.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            if let catalogMessage {
                Text(catalogMessage).font(.caption).foregroundStyle(.secondary)
            }
            ForEach(catalogResults) { book in
                Button {
                    apply(book)
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(book.title).font(.subheadline.weight(.medium))
                            Text([book.author, book.publicationYear.map(String.init), book.isbn].compactMap { $0 }.joined(separator: " · "))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if selectedCatalogBook?.id == book.id {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(.orange)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isSearchingCatalog)
            }
            if hasMoreCatalogResults {
                Button("More Catalog Matches") { searchCatalog(append: true) }
                    .disabled(isSearchingCatalog)
            }
        } header: {
            Text("Find in Cookbook Catalog")
        } footer: {
            Text("Pick a known cookbook to fill in its details and seed its table of contents.")
        }
    }

    private func clearCatalogResults() {
        catalogTask?.cancel()
        isSearchingCatalog = false
        catalogResults = []
        catalogMessage = nil
        hasMoreCatalogResults = false
    }

    private func searchCatalog(append: Bool = false) {
        let query = catalogQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, !isSearchingCatalog else { return }
        let offset = append ? catalogResults.count : 0
        isSearchingCatalog = true
        catalogMessage = nil
        catalogTask = Task {
            defer { if !Task.isCancelled { isSearchingCatalog = false } }
            do {
                let page = try await model.supabaseClient.lookupGlobalCookbooks(query: query, offset: offset)
                guard !Task.isCancelled else { return }
                catalogResults = append ? catalogResults + page : page
                hasMoreCatalogResults = page.count == 50
                if catalogResults.isEmpty { catalogMessage = "No catalog matches." }
            } catch {
                if !Task.isCancelled { catalogMessage = error.localizedDescription }
            }
        }
    }

    private func lookUpIsbn() {
        let raw = isbn
        guard !isSearchingCatalog else { return }
        clearCatalogResults()
        isSearchingCatalog = true
        catalogTask = Task {
            defer { if !Task.isCancelled { isSearchingCatalog = false } }
            do {
                let book = try await model.supabaseClient.findGlobalCookbook(isbn: raw)
                guard !Task.isCancelled, isbn == raw else { return }
                if let book {
                    catalogResults = [book]
                    apply(book)
                } else {
                    catalogMessage = "That ISBN isn't in the catalog yet."
                }
            } catch {
                if !Task.isCancelled { catalogMessage = error.localizedDescription }
            }
        }
    }

    private func apply(_ book: GlobalCookbookSummary) {
        if selectedCatalogBook?.id != book.id {
            tocEntries = []
            tocError = nil
            loadedTocId = nil
            selectedCatalogBook = book
        }
        title = book.title
        author = book.author ?? ""
        isbn = book.isbn ?? ""
        publisher = book.publisher ?? ""
        publicationYear = book.publicationYear.map(String.init) ?? ""
        catalogCoverPath = book.coverImagePath
        if stagedCover == nil { removeCover = false }
    }

    private func loadToc() async {
        guard let book = selectedCatalogBook else { return }
        do {
            let entries = try await model.supabaseClient.listGlobalTocEntries(cookbookId: book.id)
            guard !Task.isCancelled, selectedCatalogBook?.id == book.id else { return }
            tocEntries = entries
            loadedTocId = book.id
            tocError = nil
        } catch {
            if !Task.isCancelled, selectedCatalogBook?.id == book.id { tocError = error.localizedDescription }
        }
    }

    private func createCollection() {
        guard let repo = model.repository, canCreate else { return }
        let owner = model.currentOwnerId
        let entries = sourceType == .publishedBook && seedToc ? tocEntries : []
        isSaving = true
        errorMessage = nil
        Task {
            defer { isSaving = false }
            do {
                let cover = try await model.resolveCoverPath(
                    ownerId: owner,
                    entityId: collectionId,
                    existing: sourceType == .publishedBook ? catalogCoverPath : nil,
                    staged: stagedCover,
                    removeExisting: removeCover
                )
                guard model.repository === repo, model.currentOwnerId == owner else { return }
                let col: RecipeCollection
                switch sourceType {
                case .publishedBook:
                    let normalizedIsbn = isbn.nilIfEmpty.map { SupabaseClient.normalizeIsbn($0) ?? $0 }
                    col = .cookbook(
                        id: collectionId,
                        ownerId: owner,
                        title: trimmedTitle,
                        author: author.nilIfEmpty,
                        isbn: normalizedIsbn,
                        publisher: publisher.nilIfEmpty,
                        publicationYear: Int(publicationYear.trimmingCharacters(in: .whitespaces)).flatMap { $0 > 0 ? $0 : nil },
                        coverImagePath: cover
                    )
                case .personal:
                    col = .personal(id: collectionId, ownerId: owner, title: trimmedTitle, description: description.nilIfEmpty, coverImagePath: cover)
                case .website:
                    col = .web(id: collectionId, ownerId: owner, title: trimmedTitle, sourceUrl: sourceUrl.nilIfEmpty, coverImagePath: cover)
                }
                try repo.createCollectionWithToc(
                    col, ownerId: owner, entries: entries.map { ($0.title, $0.pageNumber) }
                )
                model.refreshOutboxCount()
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}

// MARK: - Recipe lists

struct AllRecipesView: View {
    @Environment(AppModel.self) private var model
    let starredOnly: Bool
    @State private var cards: [RecipeCard] = []
    @State private var filterText = ""
    @State private var loadError: String?

    private var visible: [RecipeCard] {
        filterText.isEmpty ? cards : cards.filter { $0.title.localizedCaseInsensitiveContains(filterText) }
    }

    var body: some View {
        List(visible) { card in
            NavigationLink {
                RecipeDetailView(recipeId: card.id)
            } label: {
                RecipeCardRow(card: card)
            }
        }
        .overlay {
            if let loadError {
                ContentUnavailableView("Couldn't Load Recipes", systemImage: "exclamationmark.triangle", description: Text(loadError))
            } else if cards.isEmpty {
                ContentUnavailableView(
                    starredOnly ? "No Favorites Yet" : "No Recipes Yet",
                    systemImage: starredOnly ? "heart" : "fork.knife",
                    description: Text(starredOnly ? "Tap the heart on any recipe to save it here." : "Recipes you add or import appear here.")
                )
            } else if visible.isEmpty {
                ContentUnavailableView.search(text: filterText)
            }
        }
        .navigationTitle(starredOnly ? "Favorites" : "All Recipes")
        .searchable(text: $filterText, prompt: "Filter recipes")
        .onLibraryChanges(model, onError: { loadError = $0 }) { repo in
            let visibleCollections = try repo.visibleCollectionIDs(ownerId: model.currentOwnerId, householdId: model.session?.householdId)
            cards = try repo.listAllRecipeCards(ownerId: model.currentOwnerId, starredOnly: starredOnly, limit: -1)
                .filter { visibleCollections.contains($0.collectionId) }
            loadError = nil
        }
    }
}

struct RecentlyViewedView: View {
    @Environment(AppModel.self) private var model
    @State private var cards: [RecipeCard] = []
    @State private var loadError: String?

    var body: some View {
        List(cards) { card in
            NavigationLink {
                RecipeDetailView(recipeId: card.id)
            } label: {
                RecipeCardRow(card: card)
            }
        }
        .overlay {
            if let loadError {
                ContentUnavailableView("Couldn't Load History", systemImage: "exclamationmark.triangle", description: Text(loadError))
            } else if cards.isEmpty {
                ContentUnavailableView("Nothing Viewed Yet", systemImage: "clock", description: Text("Recipes you open show up here."))
            }
        }
        .navigationTitle("Recently Viewed")
        .onLibraryChanges(model, onError: { loadError = $0 }) { repo in
            cards = try repo.listVisibleRecentlyViewed(ownerId: model.currentOwnerId, householdId: model.session?.householdId)
            loadError = nil
        }
    }
}

struct RecipeCardRow: View {
    let card: RecipeCard

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(card.title).font(.headline)
                    if card.isPlaceholder {
                        Text("TOC")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.secondary.opacity(0.15), in: Capsule())
                    }
                }
                HStack(spacing: 8) {
                    if let col = card.collectionTitle {
                        Text(col).font(.caption).foregroundStyle(.secondary)
                    }
                    if let time = card.timeEstimate, !time.isEmpty {
                        Label(time, systemImage: "clock").font(.caption).foregroundStyle(.secondary)
                    }
                    if !card.parsedPageNumbers.isEmpty {
                        Text("p. \(card.parsedPageNumbers.map(String.init).joined(separator: ", "))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            Spacer()
            if card.starred {
                Image(systemName: "heart.fill").foregroundStyle(.pink)
            }
        }
        .padding(.vertical, 2)
    }
}

extension String {
    var nilIfEmpty: String? {
        let t = trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }
}

private struct LibraryObservationKey: Hashable {
    let repository: ObjectIdentifier?
    let householdId: String?
}

extension View {
    @MainActor
    func onLibraryChanges(
        _ model: AppModel,
        onError: @escaping @MainActor (String) -> Void,
        perform: @escaping @MainActor (LibraryRepository) throws -> Void
    ) -> some View {
        task(id: LibraryObservationKey(repository: model.repository.map(ObjectIdentifier.init), householdId: model.session?.householdId)) {
            guard let repo = model.repository else { return }
            do {
                for try await _ in repo.observeLibraryChanges() {
                    guard !Task.isCancelled else { return }
                    do { try perform(repo) } catch { onError(error.localizedDescription) }
                }
            } catch {
                if !Task.isCancelled { onError(error.localizedDescription) }
            }
        }
    }
}
