import CookYourBooksData
import CookYourBooksDomain
import SwiftUI

/// Preview-first bulk recipe title cleanup sheet for a collection.
///
/// Shows every recipe whose title `RecipeTitleCleaner` would normalize, lets
/// the user toggle individual recipes (with Select All / Select None) and edit
/// any suggested title inline, then applies all selected renames in a single
/// safe `LibraryRepository.renameRecipes` transaction without touching unloaded
/// recipe bodies, ingredients, instructions, covers, or tags.
struct CleanRecipeTitlesSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    let collectionId: String
    let collectionTitle: String
    let onApplied: @MainActor (Int) -> Void

    private struct DraftItem: Identifiable {
        let id: String
        let currentTitle: String
        var newTitle: String
        var isSelected: Bool
    }

    @State private var drafts: [DraftItem]
    @State private var errorMessage: String?

    init(
        collectionId: String,
        collectionTitle: String,
        cards: [RecipeCard],
        onApplied: @escaping @MainActor (Int) -> Void = { _ in }
    ) {
        self.collectionId = collectionId
        self.collectionTitle = collectionTitle
        self.onApplied = onApplied
        let proposals = RecipeTitleCleaner.proposals(for: cards.map { (id: $0.id, title: $0.title) })
        _drafts = State(initialValue: proposals.map {
            DraftItem(id: $0.id, currentTitle: $0.currentTitle, newTitle: $0.suggestedTitle, isSelected: true)
        })
    }

    private var selectedCount: Int {
        drafts.filter(\.isSelected).count
    }

    private var applicableRenames: [(recipeId: String, title: String)] {
        drafts.compactMap { item in
            guard item.isSelected else { return nil }
            let trimmed = item.newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed != item.currentTitle else { return nil }
            return (recipeId: item.id, title: trimmed)
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                if drafts.isEmpty {
                    ContentUnavailableView(
                        "All Titles Look Clean",
                        systemImage: "checkmark.circle",
                        description: Text("No recipes in “\(collectionTitle)” need title cleanup.")
                    )
                } else {
                    List {
                        if let errorMessage {
                            Section {
                                Text(errorMessage)
                                    .font(.footnote)
                                    .foregroundStyle(.red)
                            }
                        }

                        Section {
                            HStack {
                                Text("\(selectedCount) of \(drafts.count) selected")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Button("Select All") {
                                    for i in drafts.indices { drafts[i].isSelected = true }
                                }
                                .buttonStyle(.borderless)
                                .font(.footnote)
                                .disabled(selectedCount == drafts.count)
                                Button("Select None") {
                                    for i in drafts.indices { drafts[i].isSelected = false }
                                }
                                .buttonStyle(.borderless)
                                .font(.footnote)
                                .disabled(selectedCount == 0)
                            }
                        } footer: {
                            Text("Fixes whitespace, stray trailing punctuation, and ALL-CAPS or all-lowercase titles. Tap any title below to tweak it before applying.")
                        }

                        Section("Proposed Changes") {
                            ForEach($drafts) { $draft in
                                HStack(alignment: .top, spacing: 10) {
                                    Button {
                                        draft.isSelected.toggle()
                                    } label: {
                                        Image(systemName: draft.isSelected ? "checkmark.circle.fill" : "circle")
                                            .font(.title3)
                                            .foregroundStyle(draft.isSelected ? Color.orange : Color.secondary)
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel(draft.isSelected ? "Deselect \(draft.currentTitle)" : "Select \(draft.currentTitle)")
                                    .padding(.top, 2)

                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(draft.currentTitle)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .strikethrough()
                                            .lineLimit(2)
                                        TextField("Cleaned title", text: $draft.newTitle)
                                            .font(.subheadline.weight(.medium))
                                            .disabled(!draft.isSelected)
                                    }
                                }
                                .padding(.vertical, 2)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Clean Up Titles")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(drafts.isEmpty ? "Done" : "Cancel") { dismiss() }
                }
                if !drafts.isEmpty {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Apply (\(applicableRenames.count))") {
                            applyRenames()
                        }
                        .disabled(applicableRenames.isEmpty)
                    }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 480)
        #endif
    }

    private func applyRenames() {
        guard let repo = model.repository else { return }
        let renames = applicableRenames
        guard !renames.isEmpty else { return }
        do {
            let count = try repo.renameRecipes(
                collectionId: collectionId,
                renames: renames,
                ownerId: model.currentOwnerId
            )
            if count > 0 {
                model.scheduleLibraryPush()
            }
            onApplied(count)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
