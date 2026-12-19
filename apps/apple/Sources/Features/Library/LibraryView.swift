import CookYourBooksData
import CookYourBooksDomain
import CookYourBooksSync
import PhotosUI
import SwiftUI

enum LibrarySort: String, CaseIterable, Identifiable {
    case titleAscending
    case recentlyUpdated
    case recentlyMade
    case mostRecipes

    var id: String { rawValue }

    var label: String {
        switch self {
        case .titleAscending: "Title A–Z"
        case .recentlyUpdated: "Recently Updated"
        case .recentlyMade: "Recently Made"
        case .mostRecipes: "Most Recipes"
        }
    }

    var systemImage: String {
        switch self {
        case .titleAscending: "textformat.abc"
        case .recentlyUpdated: "clock.arrow.circlepath"
        case .recentlyMade: "frying.pan"
        case .mostRecipes: "number"
        }
    }

    /// `lastMade` is collection id → newest COOKED `YYYY-MM-DD` (web `lastMadeAt`).
    /// Empty collections (`recipeCount == 0`) are always grouped at the bottom
    /// while preserving the active sort order within each group.
    func sorted(_ items: [CollectionSummary], lastMade: [String: String] = [:]) -> [CollectionSummary] {
        let ordered: [CollectionSummary]
        switch self {
        case .titleAscending:
            ordered = items.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        case .recentlyUpdated:
            ordered = items.sorted { $0.updatedAt != $1.updatedAt ? $0.updatedAt > $1.updatedAt : $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        case .recentlyMade:
            ordered = RecentlyMadeOrder.sorted(items, lastMade: lastMade, id: \.id, title: \.title)
        case .mostRecipes:
            ordered = items.sorted { $0.recipeCount != $1.recipeCount ? $0.recipeCount > $1.recipeCount : $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        }
        return CollectionGrouping.emptyLast(ordered)
    }
}

struct LibraryView: View {
    @Environment(AppModel.self) private var model
    @State private var filterText = ""
    @State private var selectedSourceType: SourceType?
    @State private var showingNewCollection = false
    @State private var lastMade: [String: String] = [:]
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
        return sort.sorted(matches, lastMade: lastMade)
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

                if sort == .recentlyMade && lastMade.isEmpty && !model.collectionSummaries.isEmpty {
                    Text("Nothing made yet — log a cook with “I Made This” from a recipe page to see your most recent dishes first.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal)
                }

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
                    let grouped = CollectionGrouping.partitionEmptyLast(filtered)
                    if !grouped.nonEmpty.isEmpty && !grouped.empty.isEmpty {
                        collectionGrid(grouped.nonEmpty)
                        Text("No Recipes Yet (\(grouped.empty.count))")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal)
                            .padding(.top, 8)
                        collectionGrid(grouped.empty)
                    } else {
                        collectionGrid(filtered)
                    }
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
        .onLibraryChanges(model, onError: { _ in }) { repo in
            lastMade = try repo.lastMadeByCollection(ownerId: model.currentOwnerId, householdId: model.session?.householdId)
        }
    }

    private func collectionGrid(_ items: [CollectionSummary]) -> some View {
        LazyVGrid(columns: columns, spacing: 16) {
            ForEach(items) { summary in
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

    // ISBN lookup / scan (web `BookMetadataFields`)
    @State private var isbnScanItem: PhotosPickerItem?
    /// The in-flight barcode scan. Cancelled on manual ISBN edits, catalog
    /// picks, source-type changes and dismissal; its result only lands while
    /// `isbnInputRevision` still matches the value captured at scan start.
    @State private var isbnScanTask: Task<Void, Never>?
    @State private var isbnInputRevision = 0
    /// ISBN value most recently written by code (scan / catalog pick), so the
    /// `onChange(of: isbn)` handler can tell it apart from a manual edit.
    @State private var programmaticIsbn: String?
    /// ISBN lookup has its own task (separate from catalog search) keyed by
    /// normalized ISBN + source type; a new key cancels the previous lookup.
    @State private var isbnLookupTask: Task<Void, Never>?
    @State private var isbnLookupKey: IsbnLookupKey?
    @State private var isScanningIsbn = false
    @State private var isbnMessage: String?
    /// Last ISBN a lookup ran for, so the debounced auto-lookup fires once per ISBN.
    @State private var lookedUpIsbn: String?
    /// The Open Library cover staged automatically (cleared if the ISBN changes
    /// and the user hasn't replaced it).
    @State private var autoCover: PreparedCover?
    @State private var autoCoverIsbn: String?

    @State private var isSaving = false
    @State private var errorMessage: String?

    private var trimmedTitle: String { title.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var normalizedIsbn: String? { SupabaseClient.normalizeIsbn(isbn) }
    private var canUseServer: Bool { model.isOnlineSession }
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
                            TextField("ISBN-10 or ISBN-13 (optional)", text: $isbn)
                                #if os(iOS)
                                .keyboardType(.numbersAndPunctuation)
                                #endif
                            if normalizedIsbn != nil {
                                Button("Look Up") { lookUpIsbn() }
                                    .buttonStyle(.borderless)
                                    .disabled(isbnLookupKey != nil && isbnLookupKey == currentIsbnLookupKey)
                            }
                            if isScanningIsbn || isbnLookupKey != nil {
                                ProgressView().controlSize(.small)
                            } else {
                                PhotosPicker(selection: $isbnScanItem, matching: .images) {
                                    Label("Scan Barcode", systemImage: "barcode.viewfinder")
                                        .labelStyle(.iconOnly)
                                }
                                .buttonStyle(.borderless)
                                .disabled(!canUseServer || isSearchingCatalog)
                                .accessibilityLabel("Scan ISBN from a cover or barcode photo")
                            }
                        }
                        if let isbnMessage {
                            Text(isbnMessage).font(.caption).foregroundStyle(.secondary)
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
        .onDisappear {
            catalogTask?.cancel()
            cancelIsbnLookup()
            cancelIsbnScan()
        }
        .onChange(of: catalogQuery) { _, _ in clearCatalogResults() }
        .onChange(of: sourceType) { _, _ in
            clearCatalogResults()
            cancelIsbnLookup()
            cancelIsbnScan()
        }
        .onChange(of: isbn) { _, newValue in
            let normalized = SupabaseClient.normalizeIsbn(newValue)
            if let programmaticIsbn, programmaticIsbn == newValue {
                self.programmaticIsbn = nil
            } else {
                // A manual edit supersedes any scan still in flight.
                programmaticIsbn = nil
                cancelIsbnScan()
            }
            if let key = isbnLookupKey, key.isbn != normalized { cancelIsbnLookup() }
            if let book = selectedCatalogBook, normalized != book.isbn {
                selectedCatalogBook = nil
                catalogCoverPath = nil
                tocEntries = []
                loadedTocId = nil
                tocError = nil
            }
            if let autoCoverIsbn, normalized != autoCoverIsbn {
                if stagedCover == autoCover { stagedCover = nil }
                autoCover = nil
                self.autoCoverIsbn = nil
            }
        }
        // Debounced auto-lookup once a valid ISBN is typed (web `useBookMetadataLookup`).
        .task(id: currentIsbnLookupKey) {
            guard sourceType == .publishedBook, let isbnValue = normalizedIsbn,
                  isbnValue != lookedUpIsbn, selectedCatalogBook?.isbn != isbnValue else { return }
            do { try await Task.sleep(for: .milliseconds(600)) } catch { return }
            guard !Task.isCancelled, normalizedIsbn == isbnValue, sourceType == .publishedBook else { return }
            lookUpIsbn()
        }
        .onChange(of: isbnScanItem) { _, item in
            if let item { scanIsbn(from: item) }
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

    /// Catalog first, then Open Library (web `lookupBookMetadata`). Fills only
    /// empty fields so it never clobbers what the user typed, selects a catalog
    /// match for TOC seeding, and auto-stages an Open Library cover.
    private var currentIsbnLookupKey: IsbnLookupKey {
        IsbnLookupKey(isbn: normalizedIsbn, sourceType: sourceType)
    }

    private func cancelIsbnLookup() {
        isbnLookupTask?.cancel()
        isbnLookupTask = nil
        isbnLookupKey = nil
    }

    /// True while `key` is still the lookup the form wants.
    private func isbnLookupIsCurrent(_ key: IsbnLookupKey) -> Bool {
        !Task.isCancelled && isbnLookupKey == key && currentIsbnLookupKey == key
    }

    private func lookUpIsbn() {
        let raw = isbn
        guard sourceType == .publishedBook, let normalized = SupabaseClient.normalizeIsbn(raw) else { return }
        let key = IsbnLookupKey(isbn: normalized, sourceType: sourceType)
        cancelIsbnLookup()
        clearCatalogResults()
        isbnMessage = nil
        isbnLookupKey = key
        isbnLookupTask = Task {
            defer {
                if isbnLookupKey == key {
                    isbnLookupKey = nil
                    isbnLookupTask = nil
                }
            }
            var book: GlobalCookbookSummary?
            var catalogError: String?
            if canUseServer {
                do {
                    book = try await model.supabaseClient.findGlobalCookbook(isbn: raw)
                } catch {
                    catalogError = error.localizedDescription
                }
            }
            guard isbnLookupIsCurrent(key) else { return }
            if let book {
                lookedUpIsbn = normalized
                catalogResults = [book]
                apply(book, fillOnlyEmpty: true)
                isbnMessage = "Found “\(book.title)” in the cookbook catalog."
                if (book.coverImagePath ?? "").isEmpty { await stageOpenLibraryCover(isbn: normalized) }
                return
            }
            let metadata = await OpenLibrary.lookup(isbn: normalized)
            guard isbnLookupIsCurrent(key) else { return }
            // Record completion only once a result applies to the current ISBN.
            lookedUpIsbn = normalized
            if let metadata {
                if title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let t = metadata.title { title = t }
                if author.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let a = metadata.author { author = a }
                if publisher.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let p = metadata.publisher { publisher = p }
                if publicationYear.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let y = metadata.publicationYear {
                    publicationYear = String(y)
                }
                isbnMessage = "Not in the catalog yet — filled in from Open Library\(metadata.title.map { ": “\($0)”" } ?? ".")"
                await stageOpenLibraryCover(isbn: normalized)
            } else {
                isbnMessage = catalogError.map { "Lookup failed: \($0)" }
                    ?? "No match for \(normalized) in the catalog or on Open Library. Enter the details by hand."
            }
        }
    }

    /// Downloads the Open Library cover and stages it for upload to the
    /// `covers` bucket on create — only when signed in (the upload needs the
    /// server) and the user hasn't already picked or inherited a cover.
    private func stageOpenLibraryCover(isbn normalized: String) async {
        guard canUseServer, stagedCover == nil, (catalogCoverPath ?? "").isEmpty else { return }
        guard let data = await OpenLibrary.cover(isbn: normalized) else { return }
        let prepared = await Task.detached(priority: .userInitiated) { PreparedCover.prepare(from: data) }.value
        guard !Task.isCancelled, let prepared, SupabaseClient.normalizeIsbn(isbn) == normalized,
              stagedCover == nil, (catalogCoverPath ?? "").isEmpty else { return }
        stagedCover = prepared
        removeCover = false
        autoCover = prepared
        autoCoverIsbn = normalized
    }

    /// Reads the ISBN off a cover / barcode photo via the `isbn-scan` Edge
    /// Function, then runs the normal lookup (web `scanIsbnFromImage`).
    private func scanIsbn(from item: PhotosPickerItem) {
        guard canUseServer, !isScanningIsbn, sourceType == .publishedBook else { return }
        isbnInputRevision += 1
        let revision = isbnInputRevision
        isScanningIsbn = true
        isbnMessage = nil
        isbnScanTask = Task {
            defer {
                if isbnInputRevision == revision {
                    isScanningIsbn = false
                    isbnScanItem = nil
                    isbnScanTask = nil
                }
            }
            func isCurrent() -> Bool {
                !Task.isCancelled && isbnInputRevision == revision && sourceType == .publishedBook
            }
            do {
                guard let raw = try await item.loadTransferable(type: Data.self),
                      let prepared = await Task.detached(priority: .userInitiated, operation: { PreparedCover.prepare(from: raw) }).value
                else {
                    if isCurrent() { isbnMessage = "Couldn't read that photo." }
                    return
                }
                guard isCurrent() else { return }
                let result = try await model.supabaseClient.scanIsbn(imageBase64: prepared.full.base64EncodedString())
                // The user may have typed an ISBN or picked a cookbook meanwhile.
                guard isCurrent() else { return }
                guard let found = result.isbn else {
                    isbnMessage = "No ISBN found in that photo. Try the barcode on the back."
                    return
                }
                programmaticIsbn = found
                isbn = found
                lookedUpIsbn = nil
                lookUpIsbn()
            } catch let error as ImportFunctionError where error.code == "NO_GEMINI_KEY" {
                if isCurrent() { isbnMessage = "Scanning needs a Gemini API key — add one in Settings → AI / OCR." }
            } catch {
                if isCurrent() { isbnMessage = error.localizedDescription }
            }
        }
    }

    /// Cancels any in-flight scan and invalidates its result.
    private func cancelIsbnScan() {
        guard isbnScanTask != nil || isScanningIsbn else { return }
        isbnInputRevision += 1
        isbnScanTask?.cancel()
        isbnScanTask = nil
        isScanningIsbn = false
        isbnScanItem = nil
    }

    /// Explicit catalog picks overwrite the form; ISBN lookups (`fillOnlyEmpty`)
    /// only fill blanks, like the web `applyMatch`.
    private func apply(_ book: GlobalCookbookSummary, fillOnlyEmpty: Bool = false) {
        // An explicit catalog pick supersedes a scan still in flight.
        if !fillOnlyEmpty { cancelIsbnScan() }
        if selectedCatalogBook?.id != book.id {
            tocEntries = []
            tocError = nil
            loadedTocId = nil
            selectedCatalogBook = book
        }
        func fill(_ field: inout String, _ value: String?) {
            if !fillOnlyEmpty || field.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { field = value ?? "" }
        }
        fill(&title, book.title)
        fill(&author, book.author)
        if let bookIsbn = book.isbn {
            lookedUpIsbn = bookIsbn
            if !fillOnlyEmpty || isbn.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, isbn != bookIsbn {
                programmaticIsbn = bookIsbn
                isbn = bookIsbn
            }
        } else if !fillOnlyEmpty, !isbn.isEmpty {
            programmaticIsbn = ""
            isbn = ""
        }
        fill(&publisher, book.publisher)
        fill(&publicationYear, book.publicationYear.map(String.init))
        catalogCoverPath = book.coverImagePath
        if !(book.coverImagePath ?? "").isEmpty, stagedCover != nil, stagedCover == autoCover {
            // The catalog cover beats an auto-fetched Open Library one.
            stagedCover = nil
            autoCover = nil
            autoCoverIsbn = nil
        }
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
                model.scheduleLibraryPush()
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}

// MARK: - Recipe lists

/// Library-wide sort (web `GallerySortMode`); `.views` keeps the query's
/// native most-viewed order.
enum GallerySort: String, CaseIterable, Identifiable {
    case views, name, made
    var id: String { rawValue }

    var label: String {
        switch self {
        case .views: "Most Viewed"
        case .name: "Name (A–Z)"
        case .made: "Recently Made"
        }
    }

    var systemImage: String {
        switch self {
        case .views: "eye"
        case .name: "textformat.abc"
        case .made: "frying.pan"
        }
    }
}

enum GalleryViewMode: String, CaseIterable, Identifiable {
    case covers, list
    var id: String { rawValue }
    var label: String { self == .covers ? "Covers" : "List" }
    var systemImage: String { self == .covers ? "square.grid.2x2" : "list.bullet" }
}

/// Library-wide recipe gallery (web `AllRecipesPage`): every imported recipe
/// you can see (own + household-shared), default-sorted by how often / how
/// recently you've opened it on this device. Search matches the recipe title
/// OR its book (collection title / author). The Favorites tile opens it with
/// the favorites filter on.
struct AllRecipesView: View {
    @Environment(AppModel.self) private var model
    let starredOnly: Bool

    @State private var items: [GalleryRecipeCard] = []
    @State private var lastMade: [String: String] = [:]
    @State private var filterText = ""
    @State private var favoritesOnly: Bool
    @State private var loadError: String?
    @State private var actionError: String?
    @State private var didLoad = false
    @AppStorage("cookyourbooks.sort.recipes.v1") private var sortRaw = GallerySort.views.rawValue
    @AppStorage("cookyourbooks.recipes.viewMode") private var viewModeRaw = GalleryViewMode.covers.rawValue

    init(starredOnly: Bool) {
        self.starredOnly = starredOnly
        _favoritesOnly = State(initialValue: starredOnly)
    }

    private var sort: GallerySort { GallerySort(rawValue: sortRaw) ?? .views }
    private var viewMode: GalleryViewMode { GalleryViewMode(rawValue: viewModeRaw) ?? .covers }

    /// Co-members' collections are read-only, so their hearts aren't toggles.
    private var writableCollectionIds: Set<String> {
        Set(model.collectionSummaries.filter { $0.ownerId == model.currentOwnerId && !$0.isHouseholdShared }.map(\.id))
    }

    /// Imported recipes, plus starred TOC placeholders while filtering to favorites.
    private var baseItems: [GalleryRecipeCard] {
        items.filter { $0.card.hasContent || (favoritesOnly && $0.card.starred) }
    }

    private var trimmedQuery: String { filterText.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var visible: [GalleryRecipeCard] {
        let query = trimmedQuery
        var result = baseItems
        if !query.isEmpty {
            result = result.filter { item in
                item.card.title.localizedCaseInsensitiveContains(query)
                    || (item.card.collectionTitle?.localizedCaseInsensitiveContains(query) ?? false)
                    || (item.collectionAuthor?.localizedCaseInsensitiveContains(query) ?? false)
            }
        }
        if favoritesOnly { result = result.filter(\.card.starred) }
        switch sort {
        case .views:
            return result
        case .name:
            return result.sorted { $0.card.title.localizedStandardCompare($1.card.title) == .orderedAscending }
        case .made:
            return RecentlyMadeOrder.sorted(result, lastMade: lastMade, id: \.id, title: \.card.title)
        }
    }

    private let columns = [GridItem(.adaptive(minimum: 150, maximum: 260), spacing: 12, alignment: .top)]

    var body: some View {
        let shown = visible
        Group {
            switch viewMode {
            case .covers:
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        controls(shownCount: shown.count)
                        LazyVGrid(columns: columns, alignment: .leading, spacing: 16) {
                            ForEach(shown) { item in galleryCell(item) }
                        }
                    }
                    .padding()
                }
            case .list:
                List {
                    controls(shownCount: shown.count)
                        .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
                        .listRowBackground(Color.clear)
                    ForEach(shown) { item in
                        NavigationLink {
                            RecipeDetailView(recipeId: item.id)
                        } label: {
                            RecipeCardRow(card: item.card)
                        }
                        .swipeActions(edge: .leading, allowsFullSwipe: true) {
                            if writableCollectionIds.contains(item.card.collectionId) {
                                Button {
                                    toggleFavorite(item)
                                } label: {
                                    Label(item.card.starred ? "Unstar" : "Star", systemImage: item.card.starred ? "heart.slash" : "heart")
                                }
                                .tint(.pink)
                            }
                        }
                        .contextMenu { favoriteMenu(item) }
                    }
                }
            }
        }
        .overlay { emptyState(shownCount: shown.count) }
        .navigationTitle(starredOnly ? "Favorites" : "All Recipes")
        .searchable(text: $filterText, prompt: "Search recipes or cookbooks")
        .toolbar {
            ToolbarItem(placement: .automatic) {
                Menu {
                    Picker("Sort", selection: $sortRaw) {
                        ForEach(GallerySort.allCases) { option in
                            Label(option.label, systemImage: option.systemImage).tag(option.rawValue)
                        }
                    }
                    .pickerStyle(.inline)
                    Picker("View", selection: $viewModeRaw) {
                        ForEach(GalleryViewMode.allCases) { mode in
                            Label(mode.label, systemImage: mode.systemImage).tag(mode.rawValue)
                        }
                    }
                    .pickerStyle(.inline)
                } label: {
                    Label("Sort", systemImage: "arrow.up.arrow.down")
                }
            }
        }
        .alert("Couldn't Update Favorite", isPresented: Binding(get: { actionError != nil }, set: { if !$0 { actionError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(actionError ?? "")
        }
        .onLibraryChanges(model, onError: { loadError = $0 }) { repo in
            let householdId = model.session?.householdId
            items = try repo.listGalleryRecipes(
                ownerId: model.currentOwnerId, householdId: householdId, hasContentOnly: false
            )
            lastMade = try repo.lastMadeByRecipe(ownerId: model.currentOwnerId, householdId: householdId)
            loadError = nil
            didLoad = true
        }
    }

    private func controls(shownCount: Int) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Button {
                    favoritesOnly.toggle()
                } label: {
                    Label("Favorites", systemImage: favoritesOnly ? "heart.fill" : "heart")
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(favoritesOnly ? Color.pink : Color.secondary.opacity(0.12), in: Capsule())
                        .foregroundStyle(favoritesOnly ? Color.white : Color.primary)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(favoritesOnly ? .isSelected : [])

                Spacer()

                Picker("View", selection: $viewModeRaw) {
                    ForEach(GalleryViewMode.allCases) { mode in
                        Image(systemName: mode.systemImage).tag(mode.rawValue).accessibilityLabel(mode.label)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }
            let total = baseItems.count
            let countLabel = "\(total) \(total == 1 ? "recipe" : "recipes")"
            Text(trimmedQuery.isEmpty && !favoritesOnly ? countLabel : "\(shownCount) of \(countLabel)")
                .font(.caption)
                .foregroundStyle(.secondary)
            if sort == .made && lastMade.isEmpty && !items.isEmpty {
                Text("Nothing made yet — log a cook with “I Made This” from a recipe page to see your most recent dishes first.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, viewMode == .list ? 16 : 0)
    }

    private func galleryCell(_ item: GalleryRecipeCard) -> some View {
        NavigationLink {
            RecipeDetailView(recipeId: item.id)
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Color.clear
                    .aspectRatio(3 / 2, contentMode: .fit)
                    .overlay { RecipeCoverArt(card: item.card, width: 480) }
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                Text(item.card.title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Color.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                if let pages = formattedPages(item.card) {
                    Text(pages).font(.caption2).foregroundStyle(.secondary)
                }
                if let book = item.card.collectionTitle, !book.isEmpty {
                    Text(book).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .overlay(alignment: .topTrailing) {
            FavoriteHeart(
                starred: item.card.starred,
                title: item.card.title,
                editable: writableCollectionIds.contains(item.card.collectionId)
            ) {
                toggleFavorite(item)
            }
        }
        .contextMenu { favoriteMenu(item) }
    }

    @ViewBuilder
    private func favoriteMenu(_ item: GalleryRecipeCard) -> some View {
        if writableCollectionIds.contains(item.card.collectionId) {
            Button(item.card.starred ? "Remove Favorite" : "Favorite", systemImage: item.card.starred ? "heart.slash" : "heart") {
                toggleFavorite(item)
            }
        }
    }

    @ViewBuilder
    private func emptyState(shownCount: Int) -> some View {
        if let loadError {
            ContentUnavailableView("Couldn't Load Recipes", systemImage: "exclamationmark.triangle", description: Text(loadError))
        } else if didLoad && baseItems.isEmpty {
            ContentUnavailableView(
                favoritesOnly ? "No Favorites Yet" : "No Recipes Yet",
                systemImage: favoritesOnly ? "heart" : "fork.knife",
                description: Text(favoritesOnly ? "Tap the ♡ on any recipe to save it here." : "Scan a cookbook or import from a link to start your gallery.")
            )
        } else if didLoad && shownCount == 0 {
            if trimmedQuery.isEmpty {
                ContentUnavailableView("No Favorites Yet", systemImage: "heart", description: Text("Tap the ♡ on a recipe to add one."))
            } else {
                ContentUnavailableView.search(text: trimmedQuery)
            }
        }
    }

    private func toggleFavorite(_ item: GalleryRecipeCard) {
        guard let repo = model.repository, writableCollectionIds.contains(item.card.collectionId) else { return }
        do {
            _ = try repo.toggleStarred(recipeId: item.id)
            model.scheduleLibraryPush()
        } catch {
            actionError = error.localizedDescription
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

/// Identity of an ISBN metadata lookup: normalized ISBN + source type.
private struct IsbnLookupKey: Hashable {
    let isbn: String?
    let sourceType: SourceType
}
