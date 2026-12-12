import CookYourBooksData
import CookYourBooksDomain
import CookYourBooksSync
import SwiftUI

/// Online-only Discover surface (mirrors web `DiscoverPage`): the admin-curated
/// global cookbook catalog plus user-published public collections that can be
/// forked into the caller's library.
struct DiscoverView: View {
    @Environment(AppModel.self) private var model

    @State private var query = ""
    @State private var sourceType = ""
    @State private var collections: [PublicCollectionSummary] = []
    @State private var catalog: [GlobalCookbookSummary] = []
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var blocking: PublicCollectionSummary?
    @State private var showingBlocked = false
    @State private var loadTask: Task<Void, Never>?

    private var isOnline: Bool { !(model.session?.accessToken.isEmpty ?? true) }

    var body: some View {
        Group {
            if !isOnline {
                ContentUnavailableView(
                    "Sign In to Discover",
                    systemImage: "globe",
                    description: Text("Browsing and forking public collections needs a CookYourBooks account.")
                )
            } else {
                list
            }
        }
        .navigationTitle("Discover")
        .searchable(text: $query, prompt: "Search titles…")
        .toolbar {
            ToolbarItem(placement: .automatic) {
                Menu {
                    Picker("Type", selection: $sourceType) {
                        Text("All Types").tag("")
                        Text("Cookbooks").tag(SourceType.publishedBook.rawValue)
                        Text("Personal").tag(SourceType.personal.rawValue)
                        Text("Web").tag(SourceType.website.rawValue)
                    }
                    .pickerStyle(.inline)
                    Divider()
                    Button("Blocked Authors…", systemImage: "hand.raised") { showingBlocked = true }
                } label: {
                    Label("Filter", systemImage: "line.3.horizontal.decrease.circle")
                }
                .disabled(!isOnline)
            }
        }
        .onChange(of: query) { _, _ in scheduleLoad(debounce: true) }
        .onChange(of: sourceType) { _, _ in scheduleLoad(debounce: false) }
        .task { if isOnline && collections.isEmpty && catalog.isEmpty { scheduleLoad(debounce: false) } }
        .confirmationDialog(
            "Block the author of \"\(blocking?.title ?? "")\"?",
            isPresented: Binding(get: { blocking != nil }, set: { if !$0 { blocking = nil } }),
            titleVisibility: .visible
        ) {
            Button("Block Author", role: .destructive) {
                if let target = blocking { block(target) }
                blocking = nil
            }
        } message: {
            Text("You won't see anything they publish on Discover. Moderators are notified. You can unblock them later.")
        }
        .sheet(isPresented: $showingBlocked, onDismiss: { scheduleLoad(debounce: false) }) {
            BlockedAuthorsSheet()
        }
    }

    private var showCatalog: Bool { sourceType.isEmpty || sourceType == SourceType.publishedBook.rawValue }

    private var list: some View {
        List {
            if let errorMessage {
                Section {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .font(.footnote)
                    Button("Retry") { scheduleLoad(debounce: false) }
                }
            }

            if showCatalog && !catalog.isEmpty {
                Section {
                    ForEach(catalog) { book in
                        NavigationLink {
                            CatalogCookbookDetailView(book: book)
                        } label: {
                            DiscoverRow(
                                title: book.title,
                                subtitle: [book.author ?? "Unknown author", book.publicationYear.map(String.init)].compactMap { $0 }.joined(separator: " · "),
                                detail: book.isbn,
                                coverPath: book.coverImagePath
                            )
                        }
                    }
                } header: {
                    Text("Cookbook Catalog (\(catalog.count))")
                } footer: {
                    Text("An admin-curated index of known cookbooks. Add one to seed your own copy with its table of contents.")
                }
            }

            Section {
                if collections.isEmpty && !isLoading {
                    Text("No public collections match that filter.")
                        .foregroundStyle(.secondary)
                        .font(.callout)
                }
                ForEach(collections) { item in
                    NavigationLink {
                        PublicCollectionDetailView(summary: item)
                    } label: {
                        DiscoverRow(
                            title: item.title,
                            subtitle: Self.kindLabel(item),
                            detail: "\(item.recipeCount) \(item.recipeCount == 1 ? "recipe" : "recipes")" + (item.ownerName.map { " · by \($0)" } ?? ""),
                            coverPath: item.coverImagePath
                        )
                    }
                    .swipeActions(edge: .trailing) {
                        Button("Block Author", systemImage: "hand.raised") { blocking = item }
                            .tint(.red)
                    }
                    .contextMenu {
                        Button("Block Author…", systemImage: "hand.raised", role: .destructive) { blocking = item }
                    }
                }
            } header: {
                HStack {
                    Text("Public Collections")
                    if isLoading { ProgressView().controlSize(.small) }
                }
            }
        }
        .refreshable { await load() }
    }

    static func kindLabel(_ item: PublicCollectionSummary) -> String {
        switch SourceType(rawValue: item.sourceType) {
        case .publishedBook: item.author.map { "Cookbook · \($0)" } ?? "Cookbook"
        case .personal: "Personal collection"
        case .website: "Web collection"
        case nil: item.sourceType.replacingOccurrences(of: "_", with: " ").lowercased()
        }
    }

    private func scheduleLoad(debounce: Bool) {
        loadTask?.cancel()
        loadTask = Task {
            if debounce {
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled else { return }
            }
            await load()
        }
    }

    private func load() async {
        guard isOnline else { return }
        isLoading = true
        defer { isLoading = false }
        let client = model.supabaseClient
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let type = sourceType
        let wantCatalog = showCatalog
        do {
            async let publicTask = client.listPublicCollections(search: search, sourceType: type.isEmpty ? nil : type, limit: 50)
            async let catalogTask: [GlobalCookbookSummary] = wantCatalog
                ? ((try? await client.lookupGlobalCookbooks(query: search)) ?? [])
                : []
            let (pub, cat) = try await (publicTask, catalogTask)
            guard !Task.isCancelled else { return }
            collections = pub
            catalog = cat
            errorMessage = nil
        } catch {
            guard !Task.isCancelled else { return }
            errorMessage = error.localizedDescription
        }
    }

    private func block(_ item: PublicCollectionSummary) {
        Task {
            do {
                try await model.supabaseClient.blockCollectionOwner(collectionId: item.id)
                await load()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}

// MARK: - Row

private struct DiscoverRow: View {
    @Environment(AppModel.self) private var model
    let title: String
    let subtitle: String
    let detail: String?
    let coverPath: String?

    var body: some View {
        HStack(spacing: 12) {
            DiscoverCover(path: coverPath)
                .frame(width: 48, height: 64)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.headline).lineLimit(2)
                Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                if let detail, !detail.isEmpty {
                    Text(detail).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
            }
        }
        .padding(.vertical, 2)
    }
}

struct DiscoverCover: View {
    @Environment(AppModel.self) private var model
    let path: String?

    var body: some View {
        RoundedRectangle(cornerRadius: 6)
            .fill(.orange.opacity(0.12))
            .overlay {
                if let path, !path.isEmpty {
                    AsyncImage(url: model.supabaseClient.config.coverImageURL(path: path, width: 200)) { image in
                        image.resizable().scaledToFill()
                    } placeholder: {
                        Image(systemName: "book.closed").foregroundStyle(.orange.opacity(0.6))
                    }
                } else {
                    Image(systemName: "book.closed").foregroundStyle(.orange.opacity(0.6))
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 6))
    }
}

// MARK: - Public collection preview + fork

struct PublicCollectionDetailView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let summary: PublicCollectionSummary

    @State private var recipes: [PublicRecipePreview] = []
    @State private var isLoading = true
    @State private var isForking = false
    @State private var errorMessage: String?
    @State private var forkedCollectionId: String?
    @State private var confirmingBlock = false

    var body: some View {
        List {
            Section {
                HStack(alignment: .top, spacing: 14) {
                    DiscoverCover(path: summary.coverImagePath)
                        .frame(width: 84, height: 112)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(DiscoverView.kindLabel(summary)).font(.caption).foregroundStyle(.secondary)
                        if let owner = summary.ownerName {
                            Label("Published by \(owner)", systemImage: "person").font(.caption)
                        }
                        Text("\(summary.recipeCount) \(summary.recipeCount == 1 ? "recipe" : "recipes")")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Button {
                            fork()
                        } label: {
                            if isForking {
                                ProgressView().frame(maxWidth: .infinity)
                            } else {
                                Label("Fork to My Library", systemImage: "arrow.triangle.branch")
                                    .frame(maxWidth: .infinity)
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.orange)
                        .disabled(isForking)
                    }
                }
                .padding(.vertical, 4)
            } footer: {
                Text("Forking copies this collection and its recipes into your library. Your copy is private until you choose to publish it.")
            }

            if let errorMessage {
                Section {
                    Text(errorMessage).foregroundStyle(.red).font(.footnote)
                }
            }

            Section("Recipes") {
                if isLoading {
                    ProgressView()
                } else if recipes.isEmpty {
                    Text("No recipes yet.").foregroundStyle(.secondary)
                }
                ForEach(recipes) { recipe in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(recipe.title).font(.subheadline.weight(.medium))
                            if !recipe.hasContent {
                                Text("TOC")
                                    .font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(.secondary.opacity(0.15), in: Capsule())
                            }
                        }
                        HStack(spacing: 8) {
                            if let pages = recipe.pageNumbers, !pages.isEmpty {
                                Text("p. \(pages.map(String.init).joined(separator: ", "))")
                            }
                            if let time = recipe.timeEstimate, !time.isEmpty {
                                Label(time, systemImage: "clock")
                            }
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .navigationTitle(summary.title)
        .toolbar {
            ToolbarItem(placement: .automatic) {
                Menu {
                    Button("Block Author…", systemImage: "hand.raised", role: .destructive) { confirmingBlock = true }
                } label: {
                    Label("More", systemImage: "ellipsis.circle")
                }
            }
        }
        .confirmationDialog("Block this author?", isPresented: $confirmingBlock, titleVisibility: .visible) {
            Button("Block Author", role: .destructive) { block() }
        } message: {
            Text("You won't see anything they publish on Discover. Moderators are notified.")
        }
        .navigationDestination(item: $forkedCollectionId) { id in
            CollectionDetailView(collectionId: id)
        }
        .task {
            do {
                recipes = try await model.supabaseClient.listPublicRecipes(collectionId: summary.id)
            } catch {
                errorMessage = error.localizedDescription
            }
            isLoading = false
        }
    }

    private func fork() {
        isForking = true
        errorMessage = nil
        Task {
            defer { isForking = false }
            do {
                let newId = try await model.supabaseClient.forkCollection(collectionId: summary.id)
                // The fork happens server-side — pull it into the local cache first.
                await model.syncNow()
                forkedCollectionId = newId
            } catch {
                errorMessage = SupabaseClient.isTosNotAcceptedError(error)
                    ? "Please accept the current Terms of Service (Settings) before forking."
                    : error.localizedDescription
            }
        }
    }

    private func block() {
        Task {
            do {
                try await model.supabaseClient.blockCollectionOwner(collectionId: summary.id)
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}

// MARK: - Global catalog cookbook

struct CatalogCookbookDetailView: View {
    @Environment(AppModel.self) private var model
    let book: GlobalCookbookSummary

    @State private var entries: [GlobalTocEntry] = []
    @State private var isLoading = true
    @State private var isAdding = false
    @State private var errorMessage: String?
    @State private var addedCollectionId: String?

    var body: some View {
        List {
            Section {
                HStack(alignment: .top, spacing: 14) {
                    DiscoverCover(path: book.coverImagePath)
                        .frame(width: 84, height: 112)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(book.author ?? "Unknown author").font(.subheadline)
                        if let publisher = book.publisher {
                            Text([publisher, book.publicationYear.map(String.init)].compactMap { $0 }.joined(separator: " · "))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        if let isbn = book.isbn {
                            Text("ISBN \(isbn)").font(.caption.monospaced()).foregroundStyle(.secondary)
                        }
                        Button {
                            addToLibrary()
                        } label: {
                            if isAdding {
                                ProgressView().frame(maxWidth: .infinity)
                            } else {
                                Label("Add to My Library", systemImage: "plus")
                                    .frame(maxWidth: .infinity)
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.orange)
                        .disabled(isAdding || isLoading)
                    }
                }
            } footer: {
                Text("Creates your own cookbook with \(entries.count) placeholder \(entries.count == 1 ? "recipe" : "recipes") from the table of contents.")
            }

            if let errorMessage {
                Section { Text(errorMessage).foregroundStyle(.red).font(.footnote) }
            }

            Section("Table of Contents") {
                if isLoading {
                    ProgressView()
                } else if entries.isEmpty {
                    Text("No table of contents yet.").foregroundStyle(.secondary)
                }
                ForEach(Array(entries.enumerated()), id: \.offset) { _, entry in
                    HStack {
                        Text(entry.title)
                        Spacer()
                        if let page = entry.pageNumber {
                            Text("p. \(page)").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .navigationTitle(book.title)
        .navigationDestination(item: $addedCollectionId) { id in
            CollectionDetailView(collectionId: id)
        }
        .task {
            do {
                entries = try await model.supabaseClient.listGlobalTocEntries(cookbookId: book.id)
            } catch {
                errorMessage = error.localizedDescription
            }
            isLoading = false
        }
    }

    private func addToLibrary() {
        guard let repo = model.repository else { return }
        isAdding = true
        errorMessage = nil
        do {
            let owner = model.currentOwnerId
            let collection = RecipeCollection.cookbook(
                ownerId: owner,
                title: book.title,
                author: book.author,
                isbn: book.isbn,
                publisher: book.publisher,
                publicationYear: book.publicationYear,
                coverImagePath: book.coverImagePath
            )
            try repo.saveCollection(collection, ownerId: owner)
            try repo.seedPlaceholderRecipes(collectionId: collection.id, entries: entries.map { ($0.title, $0.pageNumber) })
            model.refreshOutboxCount()
            addedCollectionId = collection.id
        } catch {
            errorMessage = error.localizedDescription
        }
        isAdding = false
    }
}

// MARK: - Blocked authors (web `BlockedUsersSection`)

struct BlockedAuthorsSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var blocked: [BlockedUser] = []
    @State private var isLoading = true
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if isLoading {
                        ProgressView()
                    } else if blocked.isEmpty {
                        Text("You haven't blocked anyone.").foregroundStyle(.secondary).italic()
                    }
                    ForEach(blocked) { user in
                        HStack {
                            Text(user.displayName?.nilIfEmpty ?? "Unnamed user")
                            Spacer()
                            Button("Unblock") { unblock(user) }
                                .buttonStyle(.bordered)
                        }
                    }
                } footer: {
                    Text("Collections published by these people are hidden from your Discover page.")
                }
                if let errorMessage {
                    Section { Text(errorMessage).foregroundStyle(.red).font(.footnote) }
                }
            }
            .navigationTitle("Blocked Authors")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .task { await load() }
        }
        .frame(minWidth: 360, minHeight: 360)
    }

    private func load() async {
        do {
            blocked = try await model.supabaseClient.listBlockedUsers()
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }

    private func unblock(_ user: BlockedUser) {
        Task {
            do {
                try await model.supabaseClient.unblockUser(userId: user.blockedId)
                await load()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
