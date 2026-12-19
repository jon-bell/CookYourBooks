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

    static func load(ownerId: String) -> [String] {
        UserDefaults.standard.stringArray(forKey: "\(key).\(ownerId)") ?? []
    }

    static func remembering(_ raw: String, in current: [String]) -> [String] {
        let q = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard q.count >= 2 else { return current }
        var next = current.filter { $0.caseInsensitiveCompare(q) != .orderedSame }
        next.insert(q, at: 0)
        return Array(next.prefix(limit))
    }

    static func save(_ items: [String], ownerId: String) {
        UserDefaults.standard.set(items, forKey: "\(key).\(ownerId)")
    }
}

struct SearchView: View {
    @Environment(AppModel.self) private var model
    @State private var query: String

    init(initialQuery: String = "") {
        _query = State(initialValue: initialQuery)
    }
    @State private var searchResult: SearchResult?
    @State private var libraryRevision = 0
    /// Bumped when connectivity returns while a literal-only fallback is on screen, so
    /// the same query re-runs and picks up semantic results.
    @State private var retryRevision = 0
    @State private var topTagsError: String?
    @State private var visibleCollections: Set<String> = []
    @State private var scope: SearchScope = .all
    @State private var collectionFilter: String?
    @State private var recent: [String] = []
    @State private var topTags: [TagSummary] = []
    @State private var selectedTag: TagSummary?

    private struct SearchRequest: Equatable {
        let text: String
        let ownerId: String
        let revision: Int
        var retry = 0

        /// Same results, ignoring the retry counter (a retry keeps showing the old hits).
        func showsSameResults(as other: SearchRequest) -> Bool {
            text == other.text && ownerId == other.ownerId && revision == other.revision
        }
    }

    private struct SearchResult {
        let request: SearchRequest
        let response: SearchResponse?
        let error: String?
    }

    private var request: SearchRequest {
        SearchRequest(
            text: query.trimmingCharacters(in: .whitespacesAndNewlines),
            ownerId: model.currentOwnerId,
            revision: libraryRevision,
            retry: retryRevision
        )
    }

    private var currentResult: SearchResult? {
        guard let searchResult, searchResult.request.showsSameResults(as: request) else { return nil }
        return searchResult
    }

    private var filteredHits: [RecipeSearchHit] {
        (currentResult?.response?.hits ?? []).filter { hit in
            scope.includes(hit) && visibleCollections.contains(hit.collectionId)
                && (collectionFilter == nil || hit.collectionId == collectionFilter)
        }
    }

    private var collectionTitle: String? {
        guard let collectionFilter else { return nil }
        return model.collectionSummaries.first { $0.id == collectionFilter }?.title
    }

    var body: some View {
        VStack(spacing: 0) {
            filterBar

            if currentResult?.response != nil, !request.text.isEmpty {
                HStack(spacing: 8) {
                    Text("\(filteredHits.count) results")
                        .font(.caption.weight(.medium))
                    Spacer()
                    if let timing = currentResult?.response?.timing {
                        SearchModeBadge(timing: timing)
                    }
                }
                .padding(.horizontal)
                .padding(.vertical, 6)
                .background(.bar)
            }

            if request.text.isEmpty {
                emptyState
            } else if let error = currentResult?.error {
                ContentUnavailableView {
                    Label("Search Couldn't Finish", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(error)
                } actions: {
                    Button("Retry") { libraryRevision += 1 }
                }
            } else if currentResult?.response != nil, filteredHits.isEmpty {
                ContentUnavailableView.search(text: query)
            } else if currentResult?.response != nil {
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
        .searchable(text: $query, prompt: "Search recipes and ingredients")
        .navigationDestination(item: $selectedTag) { tag in
            TaggedRecipesView(tag: tag)
        }
        .onSubmit(of: .search) { remember(query) }
        .task(id: request) { await runSearch(request) }
        .onChange(of: model.searchRecoveryRevision) { _, _ in
            // Back online with the embedder cooldown reset: re-run a query that was
            // served by the literal fallback so semantic results replace it.
            guard !request.text.isEmpty,
                  currentResult?.response?.timing.mode == SearchMode.fts5Fallback
            else { return }
            retryRevision += 1
        }
        .onChange(of: model.currentOwnerId, initial: true) { _, owner in
            recent = RecentSearchStore.load(ownerId: owner)
            collectionFilter = nil
        }
        .onLibraryChanges(model, onError: { topTagsError = $0 }) { repo in
            let owner = model.currentOwnerId
            let household = model.session?.householdId
            visibleCollections = try repo.visibleCollectionIDs(ownerId: owner, householdId: household)
            if let collectionFilter, !visibleCollections.contains(collectionFilter) {
                self.collectionFilter = nil
            }
            libraryRevision += 1
            topTags = try repo.listAllTagSummaries(ownerId: owner, householdId: household)
            topTagsError = nil
        }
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
                    ForEach(model.collectionSummaries.filter { visibleCollections.contains($0.id) }) { summary in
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
                            RecentSearchStore.save([], ownerId: model.currentOwnerId)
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
                if let topTagsError {
                    Text(topTagsError).font(.caption).foregroundStyle(.secondary)
                }
                if !topTags.isEmpty {
                    FlowChips(items: topTags.prefix(12).map { "#\($0.label)" }) { label in
                        selectedTag = topTags.first { "#\($0.label)" == label }
                    }
                    .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
                }
            }


        }
    }

    // MARK: Actions

    private func remember(_ text: String) {
        let next = RecentSearchStore.remembering(text, in: recent)
        guard next != recent else { return }
        recent = next
        RecentSearchStore.save(next, ownerId: model.currentOwnerId)
    }

    private func runSearch(_ input: SearchRequest) async {
        guard !input.text.isEmpty else { return }
        let diagnosticsGeneration = AppDiagnostics.shared.sessionGeneration
        do {
            try await Task.sleep(for: .milliseconds(150))
            guard let engine = model.searchEngine, let repo = model.repository else {
                throw SearchUnavailable()
            }
            // Search every visible recipe before applying UI filters. The rank
            // cutoff must not hide matches from the selected scope or collection.
            let counts = try repo.listCollectionSummaries(ownerId: input.ownerId)
            let limit = max(1, counts.reduce(0) { $0 + $1.recipeCount })
            let result = try await engine.search(ownerId: input.ownerId, query: input.text, limit: limit)
            guard !Task.isCancelled, input == request else { return }
            searchResult = SearchResult(request: input, response: result, error: nil)
            AppDiagnostics.shared.recordSearch(result.timing, generation: diagnosticsGeneration)
            if !result.hits.isEmpty {
                try await Task.sleep(for: .seconds(2))
                if input == request { remember(input.text) }
            }
        } catch {
            guard !Task.isCancelled, input == request else { return }
            AppDiagnostics.shared.recordError(error, context: "search", generation: diagnosticsGeneration)
            searchResult = SearchResult(request: input, response: nil, error: error.localizedDescription)
        }
    }

    private struct SearchUnavailable: LocalizedError {
        var errorDescription: String? { "The library is still opening." }
    }

}

/// Which path served the results: hybrid (FTS5 + gte-small vectors) or literal text only,
/// with the vector count and wall-clock time — the native `search/perf.ts` readout.
private struct SearchModeBadge: View {
    let timing: SearchTiming
    @State private var showDetails = false

    private var isHybrid: Bool { timing.mode == SearchMode.hybrid }
    private var isFallback: Bool { timing.mode == SearchMode.fts5Fallback }

    private var title: String { isHybrid ? "Hybrid AI + Text" : "Text Search" }
    private var icon: String { isHybrid ? "sparkles" : (isFallback ? "text.magnifyingglass" : "textformat") }
    private var tint: Color { isHybrid ? .purple : (isFallback ? .orange : .secondary) }

    private var metrics: String {
        let ms = timing.totalMs < 10 ? String(format: "%.1f ms", timing.totalMs) : "\(Int(timing.totalMs.rounded())) ms"
        if isHybrid {
            return "\(timing.vectorsScanned.formatted()) vectors · \(ms)"
        }
        return ms
    }

    private var helpText: String {
        if isHybrid {
            return "Matched titles and ingredients, plus recipes with similar meaning (gte-small embeddings)."
        }
        if isFallback {
            return "AI search is unavailable right now (\(timing.fallbackReason ?? "offline")), so these are text matches only."
        }
        return timing.vectorsScanned == 0
            ? "Text matches only — no recipe embeddings are on this device yet."
            : "Text matches only."
    }

    var body: some View {
        Button {
            showDetails.toggle()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: icon)
                Text(title).fontWeight(.semibold)
                Text(metrics).foregroundStyle(.secondary).monospacedDigit()
            }
            .font(.caption2)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(tint.opacity(0.12), in: Capsule())
            .foregroundStyle(tint == .secondary ? Color.primary : tint)
        }
        .buttonStyle(.plain)
        .help(helpText)
        .accessibilityLabel("\(title), \(metrics)")
        .accessibilityHint(helpText)
        .popover(isPresented: $showDetails) {
            VStack(alignment: .leading, spacing: 6) {
                Label(title, systemImage: icon).font(.headline)
                Text(helpText).font(.callout).foregroundStyle(.secondary)
                Divider()
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 3) {
                    stageRow("Text (FTS5)", timing.literalMs)
                    if timing.embedMs > 0 { stageRow(isFallback ? "Embed (failed)" : "Embed query", timing.embedMs) }
                    if timing.cosineMs > 0 { stageRow("Vector scan", timing.cosineMs) }
                    if timing.metadataMs > 0 { stageRow("Metadata", timing.metadataMs) }
                    stageRow("Total", timing.totalMs)
                }
                .font(.caption.monospacedDigit())
            }
            .padding()
            .frame(minWidth: 240)
            .presentationCompactAdaptation(.popover)
        }
    }

    private func stageRow(_ label: String, _ ms: Double) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary)
            Text(String(format: "%.1f ms", ms))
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
