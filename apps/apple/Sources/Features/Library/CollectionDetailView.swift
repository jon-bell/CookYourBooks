import CookYourBooksData
import CookYourBooksDomain
import SwiftUI

struct CollectionDetailView: View {
    @Environment(AppModel.self) private var model
    let collectionId: String

    @State private var collection: RecipeCollection?
    @State private var cards: [RecipeCard] = []
    @State private var notes: [CollectionNote] = []
    @State private var filterText = ""
    @State private var starredOnly = false
    @State private var showingEditor = false

    /// A co-member's household-shared collection is read-only.
    private var isReadOnly: Bool { collection?.sharedWithHouseholdId != nil }

    private var visibleCards: [RecipeCard] {
        cards.filter { card in
            if starredOnly && !card.starred { return false }
            if filterText.isEmpty { return true }
            return card.title.localizedCaseInsensitiveContains(filterText)
        }
    }

    var body: some View {
        List {
            if !notes.isEmpty {
                Section("Collection Notes") {
                    ForEach(notes) { note in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(note.title).font(.subheadline.weight(.semibold))
                            Text(note.body).font(.caption).foregroundStyle(.secondary).lineLimit(3)
                        }
                    }
                }
            }

            Section("Recipes (\(visibleCards.count))") {
                ForEach(visibleCards) { card in
                    NavigationLink {
                        RecipeDetailView(recipeId: card.id)
                    } label: {
                        RecipeCardRow(card: card)
                    }
                    .moveDisabled(isReadOnly)
                }
                .onMove { source, destination in
                    var ids = cards.map(\.id)
                    ids.move(fromOffsets: source, toOffset: destination)
                    try? model.repository?.reorderRecipes(collectionId: collectionId, orderedRecipeIds: ids)
                    load()
                }
            }
        }
        .navigationTitle(collection?.title ?? "Collection")
        .searchable(text: $filterText, prompt: "Filter recipes")
        .toolbar {
            ToolbarItem(placement: .automatic) {
                Toggle(isOn: $starredOnly) {
                    Label("Favorites", systemImage: starredOnly ? "heart.fill" : "heart")
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Button {
                    showingEditor = true
                } label: {
                    Label("Add Recipe", systemImage: "plus")
                }
                .disabled(isReadOnly)
            }
        }
        .sheet(isPresented: $showingEditor, onDismiss: load) {
            RecipeEditorView(collectionId: collectionId, existing: nil)
        }
        .task(id: collectionId) { load() }
    }

    private func load() {
        guard let repo = model.repository else { return }
        collection = try? repo.fetchCollection(id: collectionId)
        cards = (try? repo.listRecipeCards(collectionId: collectionId)) ?? []
        notes = (try? repo.listCollectionNotes(collectionId: collectionId)) ?? []
    }
}
