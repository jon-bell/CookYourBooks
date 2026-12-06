import CookYourBooksData
import CookYourBooksSearch
import SwiftUI

struct SearchView: View {
    @Environment(AppModel.self) private var model
    @State private var query = ""
    @State private var response: SearchResponse?
    @State private var searchTask: Task<Void, Never>?

    var body: some View {
        VStack(spacing: 0) {
            if let timing = response?.timing, !query.isEmpty {
                HStack {
                    Text("\(timing.hitCount) results")
                        .font(.caption.weight(.medium))
                    Spacer()
                    Text(String(format: "%.1f ms · %@", timing.totalMs, timing.mode.uppercased()))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal)
                .padding(.vertical, 6)
                .background(.bar)
            }

            if query.trimmingCharacters(in: .whitespaces).isEmpty {
                ContentUnavailableView(
                    "Search Your Library",
                    systemImage: "magnifyingglass",
                    description: Text("Instant native SQLite FTS5 + semantic vector search across all your cookbooks and household recipes.")
                )
            } else if let hits = response?.hits, hits.isEmpty {
                ContentUnavailableView.search(text: query)
            } else if let hits = response?.hits {
                List(hits) { hit in
                    NavigationLink {
                        RecipeDetailView(recipeId: hit.recipeId)
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(hit.title).font(.headline)
                                HStack(spacing: 6) {
                                    Text(hit.collectionTitle).font(.caption).foregroundStyle(.secondary)
                                    if hit.isHouseholdShared {
                                        Image(systemName: "person.2.fill").font(.caption2).foregroundStyle(.blue)
                                    }
                                    if let score = hit.score {
                                        Text(String(format: "%.0f%% match", score * 100))
                                            .font(.caption2)
                                            .foregroundStyle(.orange)
                                    }
                                }
                            }
                            Spacer()
                            if hit.starred {
                                Image(systemName: "heart.fill").foregroundStyle(.pink)
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("Search")
        .searchable(text: $query, prompt: "Search recipes, ingredients, cookbooks…")
        .onChange(of: query) { _, newValue in
            runSearch(newValue)
        }
    }

    private func runSearch(_ text: String) {
        searchTask?.cancel()
        searchTask = Task {
            try? await Task.sleep(for: .milliseconds(80))
            guard !Task.isCancelled, let engine = model.searchEngine else { return }
            let result = try? await engine.search(ownerId: model.currentOwnerId, query: text)
            guard !Task.isCancelled else { return }
            response = result
        }
    }
}
