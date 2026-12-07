import CookYourBooksData
import CookYourBooksDomain
import SwiftUI

struct LibraryView: View {
    @Environment(AppModel.self) private var model
    @State private var filterText = ""
    @State private var selectedSourceType: SourceType?
    @State private var showingNewCollection = false

    private var filtered: [CollectionSummary] {
        model.collectionSummaries.filter { item in
            if let type = selectedSourceType, item.typedSourceType != type { return false }
            if filterText.isEmpty { return true }
            return item.title.localizedCaseInsensitiveContains(filterText)
                || (item.author?.localizedCaseInsensitiveContains(filterText) ?? false)
        }
    }

    private let columns = [GridItem(.adaptive(minimum: 180, maximum: 240), spacing: 16)]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let err = model.lastSyncError {
                    Label(err, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                        .padding(.horizontal)
                }

                Picker("Type", selection: $selectedSourceType) {
                    Text("All").tag(Optional<SourceType>.none)
                    Text("Cookbooks").tag(Optional(SourceType.publishedBook))
                    Text("Personal").tag(Optional(SourceType.personal))
                    Text("Web").tag(Optional(SourceType.website))
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)

                if filtered.isEmpty {
                    ContentUnavailableView(
                        "No Collections Yet",
                        systemImage: "books.vertical",
                        description: Text("Add a cookbook or personal collection to start building your library.")
                    )
                    .padding(.top, 48)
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
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    showingNewCollection = true
                } label: {
                    Label("New Collection", systemImage: "plus")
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

private struct CollectionCardView: View {
    @Environment(AppModel.self) private var model
    let summary: CollectionSummary

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack(alignment: .topTrailing) {
                RoundedRectangle(cornerRadius: 12)
                    .fill(.orange.opacity(0.12))
                    .aspectRatio(4 / 3, contentMode: .fit)
                    .overlay {
                        if let cover = summary.coverImagePath, !cover.isEmpty {
                            AsyncImage(url: model.supabaseClient.config.coverImageURL(path: cover, width: 400)) { image in
                                image.resizable().scaledToFill()
                            } placeholder: {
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

                if summary.isHouseholdShared {
                    Image(systemName: "person.2.fill")
                        .font(.caption2)
                        .padding(6)
                        .background(.ultraThinMaterial, in: Circle())
                        .padding(8)
                }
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
                Text("\(summary.recipeCount) recipes")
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

struct NewCollectionSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    @State private var title = ""
    @State private var sourceType: SourceType = .publishedBook
    @State private var author = ""
    @State private var isbn = ""
    @State private var description = ""
    @State private var sourceUrl = ""

    var body: some View {
        NavigationStack {
            Form {
                TextField("Title", text: $title)
                Picker("Kind", selection: $sourceType) {
                    Text("Cookbook").tag(SourceType.publishedBook)
                    Text("Personal").tag(SourceType.personal)
                    Text("Website").tag(SourceType.website)
                }

                switch sourceType {
                case .publishedBook:
                    TextField("Author", text: $author)
                    TextField("ISBN", text: $isbn)
                case .personal:
                    TextField("Description", text: $description)
                case .website:
                    TextField("Source URL", text: $sourceUrl)
                }
            }
            .navigationTitle("New Collection")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create") { createCollection() }
                        .disabled(title.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
        .frame(minWidth: 360, minHeight: 280)
    }

    private func createCollection() {
        guard let repo = model.repository else { return }
        let owner = model.currentOwnerId
        let trimmed = title.trimmingCharacters(in: .whitespaces)
        let col: RecipeCollection
        switch sourceType {
        case .publishedBook:
            col = .cookbook(ownerId: owner, title: trimmed, author: author.nilIfEmpty, isbn: isbn.nilIfEmpty)
        case .personal:
            col = .personal(ownerId: owner, title: trimmed, description: description.nilIfEmpty)
        case .website:
            col = .web(ownerId: owner, title: trimmed, sourceUrl: sourceUrl.nilIfEmpty)
        }
        try? repo.saveCollection(col, ownerId: owner)
        model.refreshOutboxCount()
        dismiss()
    }
}

struct AllRecipesView: View {
    @Environment(AppModel.self) private var model
    let starredOnly: Bool
    @State private var cards: [RecipeCard] = []

    var body: some View {
        List(cards) { card in
            NavigationLink {
                RecipeDetailView(recipeId: card.id)
            } label: {
                RecipeCardRow(card: card)
            }
        }
        .navigationTitle(starredOnly ? "Favorites" : "All Recipes")
        .task { load() }
    }

    private func load() {
        guard let repo = model.repository else { return }
        cards = (try? repo.listAllRecipeCards(ownerId: model.currentOwnerId, starredOnly: starredOnly, limit: 500)) ?? []
    }
}

struct RecentlyViewedView: View {
    @Environment(AppModel.self) private var model
    @State private var cards: [RecipeCard] = []

    var body: some View {
        List(cards) { card in
            NavigationLink {
                RecipeDetailView(recipeId: card.id)
            } label: {
                RecipeCardRow(card: card)
            }
        }
        .navigationTitle("Recently Viewed")
        .task {
            cards = (try? model.repository?.listRecentlyViewed(ownerId: model.currentOwnerId)) ?? []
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
