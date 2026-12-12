import CookYourBooksData
import CookYourBooksSearch
import SwiftUI

enum SearchScope: String, CaseIterable, Identifiable {
    case all, mine, household, favorites
    var id: String { rawValue }

    var label: String {
        switch self {
        case .all: "All"
        case .mine: "My Recipes"
        case .household: "Household"
        case .favorites: "Favorites"
        }
    }

    func includes(_ hit: RecipeSearchHit) -> Bool {
        switch self {
        case .all: true
        case .mine: !hit.isHouseholdShared
        case .household: hit.isHouseholdShared
        case .favorites: hit.starred
        }
    }
}

/// Recent queries, newest first, persisted in `UserDefaults`.
struct RecentSearchStore {
    static let key = "cookyourbooks.search.recent.v1"
    static let limit = 12

    static func load() -> [String] {
        UserDefaults.standard.stringArray(forKey: key) ?? []
    }

    static func remembering(_ raw: String, in current: [String]) -> [String] {
        let q = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard q.count >= 2 else { return current }
        var next = current.filter { $0.caseInsensitiveCompare(q) != .orderedSame }
        next.insert(q, at: 0)
        return Array(next.prefix(limit))
    }

    static func save(_ items: [String]) {
        UserDefaults.standard.set(items, forKey: key)
    }
}

struct SearchView: View {
    @Environment(AppModel.self) private var model
    @State private var query = ""
    @State private var response: SearchResponse?
    @State private var searchTask: Task<Void, Never>?
    @State private var scope: SearchScope = .all
    @State private var collectionFilter: String?
    @State private var recent: [String] = RecentSearchStore.load()
    @State private var topTags: [TagSummary] = []

    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var filteredHits: [RecipeSearchHit] {
        (response?.hits ?? []).filter { hit in
            guard scope.includes(hit) else { return false }
            if let collectionFilter, hit.collectionId != collectionFilter { return false }
            return true
        }
    }

    private var collectionTitle: String? {
        guard let collectionFilter else { return nil }
        return model.collectionSummaries.first { $0.id == collectionFilter }?.title
    }

    var body: some View {
        VStack(spacing: 0) {
            filterBar

            if let timing = response?.timing, !trimmedQuery.isEmpty {
                HStack {
                    Text(resultCountLabel(total: timing.hitCount))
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

            if trimmedQuery.isEmpty {
                emptyState
            } else if let response, filteredHits.isEmpty {
                if response.hits.isEmpty {
                    ContentUnavailableView.search(text: query)
                } else {
                    ContentUnavailableView(
                        "No Matches in This Filter",
                        systemImage: "line.3.horizontal.decrease.circle",
                        description: Text("\(response.hits.count) results are hidden by the current filter.")
                    )
                }
            } else if response != nil {
                List(filteredHits) { hit in
                    NavigationLink {
                        RecipeDetailView(recipeId: hit.recipeId)
                    } label: {
                        SearchHitRow(hit: hit)
                    }
                    .simultaneousGesture(TapGesture().onEnded { remember(query) })
                }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle("Search")
        .searchable(text: $query, prompt: "Search recipes, ingredients, cookbooks…")
        .onSubmit(of: .search) { remember(query) }
        .onChange(of: query) { _, newValue in
            runSearch(newValue)
        }
        .task { loadTopTags() }
    }

    // MARK: Filters

    private var filterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(SearchScope.allCases) { option in
                    chip(option.label, selected: scope == option) { scope = option }
                }
                Divider().frame(height: 20)
                Menu {
                    Button {
                        collectionFilter = nil
                    } label: {
                        if collectionFilter == nil { Label("All Collections", systemImage: "checkmark") } else { Text("All Collections") }
                    }
                    Divider()
                    ForEach(model.collectionSummaries) { summary in
                        Button {
                            collectionFilter = summary.id
                        } label: {
                            if collectionFilter == summary.id {
                                Label(summary.title, systemImage: "checkmark")
                            } else {
                                Text(summary.title)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "books.vertical")
                        Text(collectionTitle ?? "Any Collection").lineLimit(1)
                        Image(systemName: "chevron.down").font(.caption2)
                    }
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(collectionFilter != nil ? Color.orange : Color.secondary.opacity(0.12), in: Capsule())
                    .foregroundStyle(collectionFilter != nil ? Color.white : Color.primary)
                }
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .buttonStyle(.plain)
                .fixedSize()
            }
            .padding(.horizontal)
            .padding(.vertical, 8)
        }
    }

    private func chip(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(.medium))
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(selected ? Color.orange : Color.secondary.opacity(0.12), in: Capsule())
                .foregroundStyle(selected ? Color.white : Color.primary)
        }
        .buttonStyle(.plain)
    }

    private func resultCountLabel(total: Int) -> String {
        let shown = filteredHits.count
        let cap = total >= HybridSearchEngine.defaultLimit ? "\(total)+" : "\(total)"
        return shown == total ? "\(cap) results" : "\(shown) of \(cap) results"
    }

    // MARK: Empty state

    private var emptyState: some View {
        List {
            if !recent.isEmpty {
                Section {
                    FlowChips(items: recent) { item in
                        query = item
                    }
                    .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
                } header: {
                    HStack {
                        Text("Recent Searches")
                        Spacer()
                        Button("Clear") {
                            recent = []
                            RecentSearchStore.save([])
                        }
                        .font(.caption)
                        .buttonStyle(.borderless)
                    }
                }
            }

            Section("Browse") {
                NavigationLink {
                    TagBrowseView()
                } label: {
                    Label("Browse by Tag", systemImage: "tag")
                }
                if !topTags.isEmpty {
                    FlowChips(items: topTags.prefix(12).map { "#\($0.label)" }) { label in
                        query = String(label.dropFirst())
                    }
                    .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
                }
            }

            Section {
                Text("Instant native SQLite FTS5 + semantic vector search across your cookbooks and household recipes.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: Actions

    private func remember(_ text: String) {
        let next = RecentSearchStore.remembering(text, in: recent)
        guard next != recent else { return }
        recent = next
        RecentSearchStore.save(next)
    }

    private func loadTopTags() {
        topTags = (try? model.repository?.listAllTagSummaries(ownerId: model.currentOwnerId)) ?? []
    }

    private func runSearch(_ text: String) {
        searchTask?.cancel()
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            response = nil
            return
        }
        searchTask = Task {
            try? await Task.sleep(for: .milliseconds(80))
            guard !Task.isCancelled, let engine = model.searchEngine else { return }
            let result = try? await engine.search(ownerId: model.currentOwnerId, query: text)
            guard !Task.isCancelled else { return }
            response = result
            // A query that settles for a while counts as a "recent search" too.
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let result, !result.hits.isEmpty else { return }
            remember(text)
        }
    }
}

private struct SearchHitRow: View {
    let hit: RecipeSearchHit

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(hit.title).font(.headline)
                    if hit.isPlaceholder {
                        Text("TOC")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.secondary.opacity(0.15), in: Capsule())
                    }
                }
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

/// Wrapping row of tappable capsule chips.
private struct FlowChips: View {
    let items: [String]
    let onTap: (String) -> Void

    var body: some View {
        WrapLayout(spacing: 8) {
            ForEach(items, id: \.self) { item in
                Button {
                    onTap(item)
                } label: {
                    Text(item)
                        .font(.caption)
                        .lineLimit(1)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color.secondary.opacity(0.12), in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
    }
}

private struct WrapLayout: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let finiteWidth = proposal.width.flatMap { $0.isFinite ? $0 : nil }
        let rows = arrange(width: finiteWidth ?? .infinity, subviews: subviews)
        let height = rows.last.map { $0.y + $0.height } ?? 0
        let width = rows.map(\.width).max() ?? 0
        return CGSize(width: finiteWidth ?? width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let rows = arrange(width: bounds.width, subviews: subviews)
        for row in rows {
            var x = bounds.minX
            for index in row.indices {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(at: CGPoint(x: x, y: bounds.minY + row.y), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
        }
    }

    private struct Row {
        var indices: [Int] = []
        var y: CGFloat = 0
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func arrange(width maxWidth: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = []
        var current = Row()
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(.unspecified)
            let needed = current.indices.isEmpty ? size.width : current.width + spacing + size.width
            if needed > maxWidth, !current.indices.isEmpty {
                rows.append(current)
                current = Row(y: current.y + current.height + spacing)
            }
            current.width = current.indices.isEmpty ? size.width : current.width + spacing + size.width
            current.height = max(current.height, size.height)
            current.indices.append(index)
        }
        if !current.indices.isEmpty { rows.append(current) }
        return rows
    }
}
