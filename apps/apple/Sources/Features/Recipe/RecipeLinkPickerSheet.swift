import CookYourBooksData
import CookYourBooksDomain
import SwiftUI

/// Searchable picker over the user's whole library (own + household-shared).
/// Single-select via `onPick`, or multi-select via `onPickMany`.
struct RecipeLinkPickerSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    let title: String
    var excludeRecipeIds: Set<String> = []
    /// Ids shown pre-checked in multi-select mode.
    var preselectedIds: Set<String> = []
    var allowsMultipleSelection = false
    var onPick: ((PickableRecipe) -> Void)?
    var onPickMany: (([PickableRecipe]) -> Void)?

    @State private var query = ""
    @State private var all: [PickableRecipe] = []
    @State private var selection: Set<String> = []

    init(
        title: String,
        excludeRecipeIds: Set<String> = [],
        onPick: @escaping (PickableRecipe) -> Void
    ) {
        self.title = title
        self.excludeRecipeIds = excludeRecipeIds
        self.onPick = onPick
    }

    init(
        title: String,
        preselectedIds: Set<String>,
        onPickMany: @escaping ([PickableRecipe]) -> Void
    ) {
        self.title = title
        self.preselectedIds = preselectedIds
        self.allowsMultipleSelection = true
        self.onPickMany = onPickMany
    }

    private var results: [PickableRecipe] {
        RecipeLibraryIndex.filter(all.filter { !excludeRecipeIds.contains($0.id) }, query: query)
    }

    var body: some View {
        NavigationStack {
            List(results) { item in
                Button {
                    if allowsMultipleSelection {
                        if selection.contains(item.id) { selection.remove(item.id) } else { selection.insert(item.id) }
                    } else {
                        onPick?(item)
                        dismiss()
                    }
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.title).foregroundStyle(.primary)
                            HStack(spacing: 6) {
                                if let c = item.collectionTitle {
                                    Text(c)
                                }
                                if !item.hasContent {
                                    Text("· placeholder")
                                }
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if allowsMultipleSelection {
                            Image(systemName: selection.contains(item.id) ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(selection.contains(item.id) ? .orange : .secondary)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .overlay {
                if results.isEmpty {
                    ContentUnavailableView.search(text: query)
                }
            }
            .searchable(text: $query, prompt: "Search recipes")
            .navigationTitle(title)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                if allowsMultipleSelection {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done (\(selection.count))") {
                            let byId = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
                            onPickMany?(selection.compactMap { byId[$0] })
                            dismiss()
                        }
                    }
                }
            }
            .task {
                all = RecipeLibraryIndex.all(model)
                selection = preselectedIds
            }
        }
        .frame(minWidth: 420, minHeight: 520)
    }
}
