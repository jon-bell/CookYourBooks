import CookYourBooksDomain
import SwiftUI

struct ShoppingListView: View {
    @Environment(AppModel.self) private var model
    @State private var checkedItemIds: Set<String> = []
    @State private var list = ShoppingList(measured: [], uncountable: [])

    var body: some View {
        List {
            if list.measured.isEmpty && list.uncountable.isEmpty {
                ContentUnavailableView(
                    "Shopping List Empty",
                    systemImage: "cart",
                    description: Text("Open any recipe and choose \"Add to Shopping List\" to aggregate ingredients here.")
                )
            } else {
                if !list.measured.isEmpty {
                    Section("Measured (\(list.measured.count))") {
                        ForEach(list.measured) { item in
                            itemRow(item)
                        }
                    }
                }
                if !list.uncountable.isEmpty {
                    Section("To Taste / Pantry (\(list.uncountable.count))") {
                        ForEach(list.uncountable) { item in
                            itemRow(item)
                        }
                    }
                }
            }
        }
        .navigationTitle("Shopping List")
        .toolbar {
            if !model.selectedShoppingRecipeIds.isEmpty {
                Button("Clear") {
                    model.selectedShoppingRecipeIds.removeAll()
                    checkedItemIds.removeAll()
                    rebuild()
                }
            }
        }
        .task(id: model.selectedShoppingRecipeIds) { rebuild() }
    }

    private func itemRow(_ item: ShoppingItem) -> some View {
        Button {
            if checkedItemIds.contains(item.id) {
                checkedItemIds.remove(item.id)
            } else {
                checkedItemIds.insert(item.id)
            }
        } label: {
            HStack {
                Image(systemName: checkedItemIds.contains(item.id) ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(checkedItemIds.contains(item.id) ? .orange : .secondary)
                Text(item.name)
                    .strikethrough(checkedItemIds.contains(item.id))
                Spacer()
                Text(item.quantityText)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.plain)
    }

    private func rebuild() {
        guard let repo = model.repository else { return }
        let recipes = model.selectedShoppingRecipeIds.compactMap { try? repo.fetchRecipe(id: $0)?.recipe }
        list = ShoppingList.build(from: recipes)
    }
}
