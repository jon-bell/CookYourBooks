import CookYourBooksData
import CookYourBooksDomain
import SwiftUI

/// Every tag in the visible library (own + household) with recipe counts
/// (mirrors web `/tags` + `TagFilterBar`).
struct TagBrowseView: View {
    @Environment(AppModel.self) private var model
    @State private var tags: [TagSummary] = []
    @State private var filterText = ""
    @State private var didLoad = false
    @State private var loadError: String?

    private var visible: [TagSummary] {
        let needle = RecipeTag.normalizeLabel(filterText)
        guard !needle.isEmpty else { return tags }
        return tags.filter { $0.normalized.contains(needle) }
    }

    var body: some View {
        List {
            ForEach(visible) { tag in
                NavigationLink {
                    TaggedRecipesView(tag: tag)
                } label: {
                    HStack {
                        Label(tag.label, systemImage: "tag")
                        Spacer()
                        Text("\(tag.recipeCount)")
                            .font(.caption.monospacedDigit())
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2)
                            .background(.secondary.opacity(0.14), in: Capsule())
                    }
                }
            }
        }
        .overlay {
            if let loadError {
                ContentUnavailableView("Couldn't Load Tags", systemImage: "exclamationmark.triangle", description: Text(loadError))
            } else if didLoad && tags.isEmpty {
                ContentUnavailableView(
                    "No Tags Yet",
                    systemImage: "tag",
                    description: Text("Add tags from any recipe page to group recipes across your cookbooks.")
                )
            } else if !filterText.isEmpty && visible.isEmpty {
                ContentUnavailableView.search(text: filterText)
            }
        }
        .navigationTitle("Tags")
        .searchable(text: $filterText, prompt: "Filter tags")
        .onLibraryChanges(model, onError: { loadError = $0 }) { repo in
            tags = try repo.listAllTagSummaries(ownerId: model.currentOwnerId, householdId: model.session?.householdId)
            loadError = nil
            didLoad = true
        }
        .refreshable { await model.syncNow() }
    }
}

struct TaggedRecipesView: View {
    @Environment(AppModel.self) private var model
    let tag: TagSummary
    @State private var cards: [RecipeCard] = []
    @State private var didLoad = false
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
                ContentUnavailableView("Couldn't Load Recipes", systemImage: "exclamationmark.triangle", description: Text(loadError))
            } else if didLoad && cards.isEmpty {
                ContentUnavailableView("No Recipes", systemImage: "tag.slash", description: Text("No recipes carry this tag anymore."))
            }
        }
        .navigationTitle("#\(tag.label)")
        .onLibraryChanges(model, onError: { loadError = $0 }) { repo in
            cards = try repo.listRecipeCards(
                ownerId: model.currentOwnerId, tagNormalized: tag.normalized, householdId: model.session?.householdId
            )
            loadError = nil
            didLoad = true
        }
        .id(tag.normalized)
        .refreshable { await model.syncNow() }
    }
}
