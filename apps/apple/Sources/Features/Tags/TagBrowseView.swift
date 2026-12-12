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
            if didLoad && tags.isEmpty {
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
        .task { load() }
        .refreshable { load() }
    }

    private func load() {
        tags = (try? model.repository?.listAllTagSummaries(ownerId: model.currentOwnerId)) ?? []
        didLoad = true
    }
}

struct TaggedRecipesView: View {
    @Environment(AppModel.self) private var model
    let tag: TagSummary
    @State private var cards: [RecipeCard] = []
    @State private var didLoad = false

    var body: some View {
        List(cards) { card in
            NavigationLink {
                RecipeDetailView(recipeId: card.id)
            } label: {
                RecipeCardRow(card: card)
            }
        }
        .overlay {
            if didLoad && cards.isEmpty {
                ContentUnavailableView("No Recipes", systemImage: "tag.slash", description: Text("No recipes carry this tag anymore."))
            }
        }
        .navigationTitle("#\(tag.label)")
        .task(id: tag.normalized) {
            cards = (try? model.repository?.listRecipeCards(ownerId: model.currentOwnerId, tagNormalized: tag.normalized)) ?? []
            didLoad = true
        }
    }
}
