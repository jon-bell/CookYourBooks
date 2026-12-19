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
    @State private var publicRequest: Request?
    @State private var catalogRequest: Request?
    @State private var publicError: String?
    @State private var catalogError: String?
    @State private var blockError: String?
    @State private var loadingPublic = false
    @State private var loadingCatalog = false
    @State private var hasMorePublic = false
    @State private var hasMoreCatalog = false
    @State private var publicOffset = 0
    @State private var catalogOffset = 0
    @State private var reload = UUID()
    @State private var isBlocking = false
    @State private var blocking: PublicCollectionSummary?
    @State private var showingBlocked = false
    @State private var reporting: PublicCollectionSummary?
    @State private var moreTask: Task<Void, Never>?

    private struct Request: Equatable {
        let query: String
        let source: String
        let viewer: String
        let reload: UUID
    }

    private let pageSize = 50
    private var isSignedIn: Bool { !(model.session?.accessToken.isEmpty ?? true) }
    private var request: Request {
        Request(query: query.trimmingCharacters(in: .whitespacesAndNewlines),
                source: sourceType, viewer: model.currentOwnerId, reload: reload)
    }

    var body: some View {
        list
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
                    if isSignedIn {
                        Divider()
                        Button("Blocked Authors…", systemImage: "hand.raised") { showingBlocked = true }
                    }
                } label: {
                    Label("Filter", systemImage: "line.3.horizontal.decrease.circle")
                }
            }
        }
        .task(id: request) { await loadPublic(request, append: false) }
        .task(id: request) {
            if showCatalog {
                await loadCatalog(request, append: false)
            } else {
                loadingCatalog = false
            }
        }
        .onChange(of: request) { _, _ in
            moreTask?.cancel()
            blockError = nil
        }
        .onDisappear { moreTask?.cancel() }
        .confirmationDialog(
            "Block Author?",
            isPresented: Binding(get: { blocking != nil }, set: { if !$0 { blocking = nil } }),
            titleVisibility: .visible,
            presenting: blocking
        ) { item in
            Button("Block Author", role: .destructive) { block(item) }
        } message: { item in
            Text("Collections by the author of \"\(item.title)\" will be hidden from your Discover page. Moderators are notified.")
        }
        .sheet(isPresented: $showingBlocked, onDismiss: { reload = UUID() }) {
            BlockedAuthorsSheet()
        }
        .sheet(item: $reporting) { item in
            ReportCollectionSheet(collectionId: item.id, collectionTitle: item.title)
        }
    }

    private var showCatalog: Bool { sourceType.isEmpty || sourceType == SourceType.publishedBook.rawValue }

    private var list: some View {
        List {
            if let blockError {
                Text(blockError).foregroundStyle(.red).font(.footnote)
            }

            if showCatalog {
                Section("Cookbook Catalog") {
                    if catalogRequest != request || loadingCatalog {
                        ProgressView()
                    }
                    if catalogRequest == request {
                        if let catalogError {
                            Text(catalogError).foregroundStyle(.red).font(.footnote)
                            Button("Retry Catalog") { reload = UUID() }
                        }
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
                        if hasMoreCatalog {
                            Button("More Cookbooks") { loadMore(catalog: true) }
                                .disabled(loadingCatalog || loadingPublic)
                        }
                    }
                }
            }

            Section("Public Collections") {
                if publicRequest != request || loadingPublic {
                    ProgressView()
                }
                if publicRequest == request {
                    if let publicError {
                        Text(publicError).foregroundStyle(.red).font(.footnote)
                        Button("Retry Collections") { reload = UUID() }
                    } else if collections.isEmpty && !loadingPublic {
                        Text("No public collections match that filter.").foregroundStyle(.secondary)
                    }
                    ForEach(collections) { item in
                        NavigationLink {
                            PublicCollectionDetailView(summary: item) { reload = UUID() }
                        } label: {
                            DiscoverRow(
                                title: item.title,
                                subtitle: Self.kindLabel(item),
                                detail: "\(item.recipeCount) \(item.recipeCount == 1 ? "recipe" : "recipes")" + (item.ownerName.map { " · by \($0)" } ?? ""),
                                coverPath: item.coverImagePath
                            )
                        }
                        .swipeActions(edge: .trailing) {
                            if isSignedIn {
                                Button("Block Author", systemImage: "hand.raised") { blocking = item }
                                    .tint(.red)
                                    .disabled(isBlocking)
                                Button("Report", systemImage: "flag") { reporting = item }
                                    .tint(.orange)
                            }
                        }
                        .contextMenu {
                            if isSignedIn {
                                Button("Report…", systemImage: "flag") { reporting = item }
                                Button("Block Author…", systemImage: "hand.raised", role: .destructive) { blocking = item }
                                    .disabled(isBlocking)
                            }
                        }
                    }
                    if hasMorePublic {
                        Button("More Public Collections") { loadMore(catalog: false) }
                            .disabled(loadingCatalog || loadingPublic)
                    }
                }
            }
        }
        .refreshable { reload = UUID() }
    }

    static func kindLabel(_ item: PublicCollectionSummary) -> String {
        switch SourceType(rawValue: item.sourceType) {
        case .publishedBook: item.author.map { "Cookbook · \($0)" } ?? "Cookbook"
        case .personal: "Personal collection"
        case .website: "Web collection"
        case nil: item.sourceType.replacingOccurrences(of: "_", with: " ").lowercased()
        }
    }

    private func loadMore(catalog: Bool) {
        let input = request
        guard !loadingCatalog, !loadingPublic else { return }
        moreTask?.cancel()
        moreTask = Task {
            if catalog {
                await loadCatalog(input, append: true)
            } else {
                await loadPublic(input, append: true)
            }
        }
    }

    private func loadPublic(_ input: Request, append: Bool) async {
        guard input == request, !Task.isCancelled else { return }
        if !append {
            collections = []
            publicOffset = 0
            hasMorePublic = false
        }
        publicRequest = input
        publicError = nil
        loadingPublic = true
        defer { if input == request { loadingPublic = false } }
        do {
            if !append { try await Task.sleep(for: .milliseconds(250)) }
            let page = try await model.supabaseClient.listPublicCollections(
                search: input.query, sourceType: input.source.isEmpty ? nil : input.source,
                limit: pageSize, offset: publicOffset
            )
            guard !Task.isCancelled, input == request else { return }
            let existing = Set(collections.map(\.id))
            collections += page.filter { !existing.contains($0.id) }
            publicOffset += page.count
            hasMorePublic = page.count == pageSize
        } catch {
            if !Task.isCancelled, input == request { publicError = error.localizedDescription }
        }
    }

    private func loadCatalog(_ input: Request, append: Bool) async {
        guard input == request, !Task.isCancelled else { return }
        if !append {
            catalog = []
            catalogOffset = 0
            hasMoreCatalog = false
        }
        catalogRequest = input
        catalogError = nil
        loadingCatalog = true
        defer { if input == request { loadingCatalog = false } }
        do {
            if !append { try await Task.sleep(for: .milliseconds(250)) }
            let page = try await model.supabaseClient.lookupGlobalCookbooks(
                query: input.query, limit: pageSize, offset: catalogOffset
            )
            guard !Task.isCancelled, input == request else { return }
            let existing = Set(catalog.map(\.id))
            catalog += page.filter { !existing.contains($0.id) }
            catalogOffset += page.count
            hasMoreCatalog = page.count == pageSize
        } catch {
            if !Task.isCancelled, input == request { catalogError = error.localizedDescription }
        }
    }

    private func block(_ item: PublicCollectionSummary) {
        guard isSignedIn, !isBlocking else { return }
        let owner = model.currentOwnerId
        isBlocking = true
        blockError = nil
        Task {
            defer { isBlocking = false }
            do {
                try await model.supabaseClient.blockCollectionOwner(collectionId: item.id)
                if owner == model.currentOwnerId { reload = UUID() }
            } catch {
                if owner == model.currentOwnerId { blockError = error.localizedDescription }
            }
        }
    }

}

// MARK: - Row

private struct DiscoverRow: View {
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
    let path: String?

    var body: some View {
        RoundedRectangle(cornerRadius: 6)
            .fill(.orange.opacity(0.12))
            .overlay {
                if let path, !path.isEmpty {
                    RemoteCoverImage(path: path, width: 200) {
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
    var onBlocked: () -> Void = {}

    @State private var recipes: [PublicRecipePreview] = []
    @State private var isLoading = true
    @State private var isForking = false
    @State private var errorMessage: String?
    @State private var forkedCollectionId: String?
    @State private var pendingForkId: String?
    @State private var previewError: String?
    @State private var previewRetry = 0
    @State private var isBlocking = false
    @State private var confirmingBlock = false
    @State private var showingReport = false
    /// Set when `fork_collection` answered `TOS_NOT_ACCEPTED:`; accepting
    /// in the inline gate retries the fork for this account automatically.
    @State private var tosGateOwner: String?
    /// The fork the ToS gate promised to retry, pinned to the account,
    /// client, and collection that hit `TOS_NOT_ACCEPTED:`. Armed once the
    /// terms are accepted; `.task(id:)` then waits out any in-flight sync
    /// (which would make `fork()` bail) and fires the fork exactly once.
    /// Cleared only when that fork starts, or when the user cancels the gate.
    @State private var pendingForkRetry: PendingForkRetry?

    private struct PendingForkRetry: Hashable {
        let ownerId: String
        let collectionId: String
        let client: ObjectIdentifier
        var accepted = false
    }

    private var isSignedIn: Bool { model.session?.accessToken.isEmpty == false }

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
                                Label(pendingForkId == nil ? "Fork to My Library" : "Open Fork", systemImage: "arrow.triangle.branch")
                                    .frame(maxWidth: .infinity)
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.orange)
                        .disabled(isForking || isBlocking || model.isSyncing || !isSignedIn)
                        if !isSignedIn {
                            Text("Sign in to fork this collection.").font(.caption).foregroundStyle(.secondary)
                        }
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
                } else if let previewError {
                    Text(previewError).font(.footnote).foregroundStyle(.red)
                    Button("Retry Preview") { previewRetry += 1 }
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
            if isSignedIn {
                ToolbarItem(placement: .automatic) {
                    Menu {
                        Button("Report Collection…", systemImage: "flag") { showingReport = true }
                        Button("Block Author…", systemImage: "hand.raised", role: .destructive) { confirmingBlock = true }
                            .disabled(isBlocking || isForking)
                    } label: {
                        Label("More", systemImage: "ellipsis.circle")
                    }
                }
            }
        }
        .sheet(isPresented: $showingReport) {
            ReportCollectionSheet(collectionId: summary.id, collectionTitle: summary.title)
        }
        .sheet(isPresented: Binding(
            get: { tosGateOwner != nil },
            set: {
                guard !$0 else { return }
                tosGateOwner = nil
                // Dismissed without accepting: the user cancelled the retry.
                if pendingForkRetry?.accepted != true { pendingForkRetry = nil }
            }
        )) {
            AcceptTosSheet {
                let client = model.supabaseClient
                guard let owner = tosGateOwner, owner == model.currentOwnerId, isSignedIn else {
                    throw SupabaseError.unauthenticated
                }
                try await client.acceptCurrentTos(version: LegalContent.currentTosVersion)
                tosGateOwner = nil
                errorMessage = nil
                guard owner == model.currentOwnerId, client === model.supabaseClient,
                      var retry = pendingForkRetry, retry.ownerId == owner,
                      retry.client == ObjectIdentifier(client) else {
                    pendingForkRetry = nil
                    return
                }
                retry.accepted = true
                pendingForkRetry = retry
            }
        }
        .task(id: pendingForkRetry) {
            await runPendingForkRetry()
        }
        .confirmationDialog("Block this author?", isPresented: $confirmingBlock, titleVisibility: .visible) {
            Button("Block Author", role: .destructive) { block() }
        } message: {
            Text("You won't see anything they publish on Discover. Moderators are notified.")
        }
        .navigationDestination(item: $forkedCollectionId) { id in
            CollectionDetailView(collectionId: id)
        }
        .task(id: previewRetry) {
            isLoading = true
            recipes = []
            defer { if !Task.isCancelled { isLoading = false } }
            previewError = nil
            do {
                let page = try await model.supabaseClient.listPublicRecipes(collectionId: summary.id)
                if !Task.isCancelled { recipes = page }
            } catch {
                if !Task.isCancelled { previewError = error.localizedDescription }
            }
        }
    }

    /// Executes an accepted ToS-gate fork retry once the view is idle.
    private func runPendingForkRetry() async {
        guard let retry = pendingForkRetry, retry.accepted else { return }
        // A realtime/reachability sync that started while the acceptance
        // request was in flight would make `fork()` return immediately.
        while model.isSyncing || isForking || isBlocking {
            try? await Task.sleep(for: .milliseconds(200))
            if Task.isCancelled { return }
        }
        guard !Task.isCancelled, pendingForkRetry == retry else { return }
        guard isSignedIn, retry.ownerId == model.currentOwnerId,
              retry.client == ObjectIdentifier(model.supabaseClient),
              retry.collectionId == summary.id else {
            // The session changed underneath us — never fork for another account.
            pendingForkRetry = nil
            return
        }
        let started = fork()
        pendingForkRetry = nil
        if !started {
            errorMessage = "Terms accepted. Tap Fork to My Library to try again."
        }
    }

    @discardableResult
    private func fork() -> Bool {
        guard isSignedIn, !isForking, !isBlocking, !model.isSyncing else { return false }
        let owner = model.currentOwnerId
        let client = model.supabaseClient
        isForking = true
        errorMessage = nil
        Task {
            defer { isForking = false }
            do {
                let id: String
                if let pendingForkId {
                    id = pendingForkId
                } else {
                    id = try await client.forkCollection(collectionId: summary.id)
                    pendingForkId = id
                }
                await model.syncNow()
                guard owner == model.currentOwnerId, let record = try model.repository?.fetchCollectionRecord(id: id),
                      !record.deleted, record.ownerId == owner else {
                    throw SupabaseError.invalidResponse("The fork was created. Try opening it again after library sync finishes.")
                }
                forkedCollectionId = id
            } catch {
                guard owner == model.currentOwnerId else { return }
                if SupabaseClient.isTosNotAcceptedError(error) {
                    // Open the gate inline; accepting retries the fork.
                    errorMessage = "Forking requires accepting the current Terms of Service."
                    pendingForkRetry = PendingForkRetry(
                        ownerId: owner, collectionId: summary.id, client: ObjectIdentifier(client)
                    )
                    tosGateOwner = owner
                } else {
                    errorMessage = error.localizedDescription
                }
            }
        }
        return true
    }

    private func block() {
        guard isSignedIn, !isBlocking, !isForking else { return }
        isBlocking = true
        Task {
            defer { isBlocking = false }
            do {
                try await model.supabaseClient.blockCollectionOwner(collectionId: summary.id)
                onBlocked()
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

}

// MARK: - Report content (web `ReportDialog`)

/// Files a `reports` row for a public collection. The server rate-limits
/// reporters (20 / 24h) and that message is shown verbatim.
struct ReportCollectionSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let collectionId: String
    let collectionTitle: String

    @State private var reason: ContentReportReason = .spam
    @State private var details = ""
    @State private var isSubmitting = false
    @State private var sent = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text("\u{201C}\(collectionTitle)\u{201D}")
                        .font(.headline)
                }
                if sent {
                    Section {
                        Label("Thanks — an admin will review this report shortly.", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    }
                } else {
                    Section("Reason") {
                        Picker("Reason", selection: $reason) {
                            ForEach(ContentReportReason.allCases) { reason in
                                Text(reason.label).tag(reason)
                            }
                        }
                        .pickerStyle(.inline)
                        .labelsHidden()
                    }
                    Section {
                        TextField("Anything an admin should know?", text: $details, axis: .vertical)
                            .lineLimit(3...8)
                            .onChange(of: details) { _, value in
                                if value.count > SupabaseClient.reportMessageMaxLength {
                                    details = String(value.prefix(SupabaseClient.reportMessageMaxLength))
                                }
                            }
                    } header: {
                        Text("Details (optional)")
                    } footer: {
                        Text("Reports go to the CookYourBooks moderators. The author isn't told who reported them.")
                    }
                    if let errorMessage {
                        Section {
                            Text(errorMessage).foregroundStyle(.red).font(.footnote)
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Report Collection")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                if sent {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                    }
                } else {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { dismiss() }.disabled(isSubmitting)
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        if isSubmitting {
                            ProgressView()
                        } else {
                            Button("Submit") { submit() }
                        }
                    }
                }
            }
        }
        .interactiveDismissDisabled(isSubmitting)
        #if os(macOS)
        .frame(minWidth: 380, minHeight: 440)
        #endif
    }

    private func submit() {
        guard !isSubmitting, !sent else { return }
        isSubmitting = true
        errorMessage = nil
        let owner = model.currentOwnerId
        let reason = reason
        let message = details
        Task {
            defer { isSubmitting = false }
            do {
                try await model.supabaseClient.reportPublicCollection(
                    collectionId: collectionId, reason: reason, details: message
                )
                if owner == model.currentOwnerId { sent = true }
            } catch {
                if owner == model.currentOwnerId { errorMessage = supabaseUserMessage(error) }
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
    @State private var tocError: String?
    @State private var tocRetry = 0
    @State private var errorMessage: String?
    @State private var addedCollectionId: String?
    @State private var createdCollectionId: String?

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
                            Label(createdCollectionId == nil ? "Add to My Library" : "Open in My Library", systemImage: "plus")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.orange)
                        .disabled(isLoading || tocError != nil || model.repository == nil)
                    }
                }
            } footer: {
                if !isLoading && tocError == nil {
                    Text("Creates your own cookbook with \(entries.count) placeholder \(entries.count == 1 ? "recipe" : "recipes") from the table of contents.")
                }
            }

            if let errorMessage {
                Section { Text(errorMessage).foregroundStyle(.red).font(.footnote) }
            }

            Section("Table of Contents") {
                if isLoading {
                    ProgressView()
                } else if let tocError {
                    Text(tocError).font(.footnote).foregroundStyle(.red)
                    Button("Retry Table of Contents") { tocRetry += 1 }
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
        .task(id: tocRetry) {
            isLoading = true
            tocError = nil
            defer { if !Task.isCancelled { isLoading = false } }
            do {
                let result = try await model.supabaseClient.listGlobalTocEntries(cookbookId: book.id)
                if !Task.isCancelled { entries = result }
            } catch {
                if !Task.isCancelled { tocError = error.localizedDescription }
            }
        }
    }

    private func addToLibrary() {
        if let createdCollectionId {
            addedCollectionId = createdCollectionId
            return
        }
        guard !isLoading, tocError == nil, let repo = model.repository else { return }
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
            try repo.createCollectionWithToc(collection, ownerId: owner, entries: entries.map { ($0.title, $0.pageNumber) })
            model.refreshOutboxCount()
            createdCollectionId = collection.id
            addedCollectionId = collection.id
        } catch {
            errorMessage = error.localizedDescription
        }
    }

}

// MARK: - Blocked authors (web `BlockedUsersSection`)

struct BlockedAuthorsSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var blocked: [BlockedUser] = []
    @State private var isUnblocking = false
    @State private var isLoading = true
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if isLoading {
                        ProgressView()
                    } else if blocked.isEmpty && errorMessage == nil {
                        Text("You haven't blocked anyone.").foregroundStyle(.secondary).italic()
                    }
                    ForEach(blocked) { user in
                        HStack {
                            Text(user.displayName?.nilIfEmpty ?? "Unnamed user")
                            Spacer()
                            Button("Unblock") { unblock(user) }
                                .buttonStyle(.bordered)
                                .disabled(isUnblocking)
                                .accessibilityLabel("Unblock \(user.displayName?.nilIfEmpty ?? "unnamed user")")
                        }
                    }
                } footer: {
                    Text("Collections published by these people are hidden from your Discover page.")
                }
                if let errorMessage {
                    Section {
                        Text(errorMessage).foregroundStyle(.red).font(.footnote)
                        Button("Retry") { Task { await load() } }.disabled(isLoading || isUnblocking)
                    }
                }
            }
            .navigationTitle("Blocked Authors")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.disabled(isUnblocking)
                }
            }
            .task { await load() }
        }
        .interactiveDismissDisabled(isUnblocking)
        #if os(macOS)
        .frame(minWidth: 360, minHeight: 360)
        #endif
    }

    private func load() async {
        isLoading = true
        defer { isLoading = false }
        do {
            let users = try await model.supabaseClient.listBlockedUsers()
            if !Task.isCancelled {
                blocked = users
                errorMessage = nil
            }
        } catch {
            if !Task.isCancelled { errorMessage = error.localizedDescription }
        }
    }

    private func unblock(_ user: BlockedUser) {
        guard !isUnblocking else { return }
        isUnblocking = true
        errorMessage = nil
        Task {
            defer { isUnblocking = false }
            do {
                try await model.supabaseClient.unblockUser(userId: user.blockedId)
                blocked.removeAll { $0.id == user.id }
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
