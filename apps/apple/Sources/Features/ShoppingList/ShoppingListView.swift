import CookYourBooksData
import CookYourBooksDomain
import CookYourBooksSync
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif
#if os(macOS)
import AppKit
#endif

/// Aggregated shopping list (`ShoppingListPage.tsx` + `PantrySection.tsx` parity).
///
/// - Recipes come from `model.selectedShoppingRecipeIds` (add from any recipe,
///   the picker here, or "From Planned Meals").
/// - Checked items and pantry staples persist in `UserDefaults`.
/// - Extras ("Paper towels") live in the server's `shopping_list_items` table
///   when signed in — the same list the web app and MCP tools edit — and in
///   `UserDefaults` when offline.
struct ShoppingListView: View {
    @Environment(AppModel.self) private var model

    @State private var list = ShoppingList(measured: [], uncountable: [])
    @State private var recipes: [Recipe] = []
    @State private var checked: Set<String> = ShoppingPrefs.loadSet(ShoppingPrefs.checkedKey)
    @State private var staples: Set<String> = ShoppingPrefs.loadSet(ShoppingPrefs.pantryKey)
    @State private var extras: [ShoppingListExtraItem] = []
    @State private var extrasAreRemote = false
    @State private var newExtraName = ""
    @State private var newExtraQuantity = ""
    @State private var newStaple = ""
    @State private var showingRecipePicker = false
    @State private var showPantryItems = false
    @State private var showStaplesEditor = false
    @State private var flash: String?
    @State private var errorMessage: String?

    private var toBuyMeasured: [ShoppingItem] { list.measured.filter { !isStaple($0.name) } }
    private var toBuyUncountable: [ShoppingItem] { list.uncountable.filter { !isStaple($0.name) } }
    private var inPantry: [ShoppingItem] { (list.measured + list.uncountable).filter { isStaple($0.name) } }

    var body: some View {
        List {
            if let flash {
                Label(flash, systemImage: "info.circle").foregroundStyle(.secondary)
            }
            recipesSection
            if !toBuyMeasured.isEmpty {
                Section("To Buy (\(toBuyMeasured.count))") {
                    ForEach(toBuyMeasured) { itemRow($0) }
                }
            }
            if !toBuyUncountable.isEmpty {
                Section("As Needed (\(toBuyUncountable.count))") {
                    ForEach(toBuyUncountable) { itemRow($0) }
                }
            }
            extrasSection
            pantrySection
        }
        .navigationTitle("Shopping List")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                ShareLink(item: shareText, subject: Text("Shopping List")) {
                    Label("Share", systemImage: "square.and.arrow.up")
                }
                .disabled(shareText.isEmpty)
                Menu {
                    Button { copyToClipboard() } label: { Label("Copy List", systemImage: "doc.on.doc") }
                        .disabled(shareText.isEmpty)
                    Divider()
                    Button("Uncheck All") {
                        checked.removeAll()
                        ShoppingPrefs.saveSet(checked, ShoppingPrefs.checkedKey)
                    }
                    .disabled(checked.isEmpty)
                    Button("Remove All Recipes", role: .destructive) {
                        model.selectedShoppingRecipeIds.removeAll()
                        checked.removeAll()
                        ShoppingPrefs.saveSet(checked, ShoppingPrefs.checkedKey)
                    }
                    .disabled(model.selectedShoppingRecipeIds.isEmpty)
                } label: {
                    Label("More", systemImage: "ellipsis.circle")
                }
            }
        }
        .sheet(isPresented: $showingRecipePicker) {
            RecipeLinkPickerSheet(title: "Add Recipes", preselectedIds: model.selectedShoppingRecipeIds) { picked in
                model.selectedShoppingRecipeIds = Set(picked.map(\.id))
            }
        }
        .alert("Shopping list", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
        .task(id: model.selectedShoppingRecipeIds) { rebuild() }
        .task { await loadExtras() }
        .task(id: flash) {
            guard flash != nil else { return }
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled { flash = nil }
        }
        .refreshable { await loadExtras() }
    }

    // MARK: Recipes

    private var recipesSection: some View {
        Section {
            if recipes.isEmpty {
                Text("Add recipes to build a combined list. You can also choose \"Add to Shopping List\" on any recipe.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            ForEach(recipes) { r in
                HStack {
                    NavigationLink {
                        RecipeDetailView(recipeId: r.id)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(r.title)
                            Text("\(r.ingredients.count) ingredients").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .swipeActions {
                    Button("Remove", role: .destructive) { model.selectedShoppingRecipeIds.remove(r.id) }
                }
                .contextMenu {
                    Button("Remove from List", role: .destructive) { model.selectedShoppingRecipeIds.remove(r.id) }
                }
            }
            .onDelete { offsets in
                for i in offsets { model.selectedShoppingRecipeIds.remove(recipes[i].id) }
            }
            HStack {
                Button {
                    showingRecipePicker = true
                } label: {
                    Label("Add Recipes", systemImage: "plus.circle")
                }
                Spacer()
                Menu {
                    Button("Today") { addPlanned(days: 0) }
                    Button("Next 3 Days") { addPlanned(days: 2) }
                    Button("Next 7 Days") { addPlanned(days: 6) }
                    Button("Next 14 Days") { addPlanned(days: 13) }
                } label: {
                    Label("From Planned Meals", systemImage: "calendar")
                }
                .fixedSize()
            }
            .buttonStyle(.borderless)
        } header: {
            Text("Recipes (\(recipes.count))")
        }
    }

    // MARK: Items

    private func itemRow(_ item: ShoppingItem) -> some View {
        let isChecked = checked.contains(item.id)
        return Button {
            toggleChecked(item.id)
        } label: {
            HStack(alignment: .firstTextBaseline) {
                Image(systemName: isChecked ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isChecked ? .orange : .secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.name)
                        .strikethrough(isChecked)
                        .foregroundStyle(isChecked ? .secondary : .primary)
                    if recipes.count > 1 {
                        Text(sourceTitles(item))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer()
                if item.quantityText != "as needed" {
                    Text(item.quantityText)
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("Always in My Pantry") { addStaple(item.name) }
        }
        .swipeActions(edge: .leading) {
            Button("Pantry") { addStaple(item.name) }.tint(.green)
        }
    }

    private func sourceTitles(_ item: ShoppingItem) -> String {
        item.sourceRecipeIds.compactMap { id in recipes.first { $0.id == id }?.title }.joined(separator: ", ")
    }

    // MARK: Extras

    private var extrasSection: some View {
        Section {
            ForEach(extras) { extra in
                Button {
                    Task { await toggleExtra(extra) }
                } label: {
                    HStack {
                        Image(systemName: extra.checked ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(extra.checked ? .orange : .secondary)
                        Text(extra.name)
                            .strikethrough(extra.checked)
                            .foregroundStyle(extra.checked ? .secondary : .primary)
                        Spacer()
                        if let q = extra.quantityText, !q.isEmpty {
                            Text(q).font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .onDelete { offsets in
                let doomed = offsets.map { extras[$0] }
                Task { await deleteExtras(doomed) }
            }
            HStack {
                TextField("Add an item (e.g. paper towels)", text: $newExtraName)
                    .onSubmit { Task { await addExtra() } }
                TextField("Qty", text: $newExtraQuantity)
                    .frame(maxWidth: 80)
                    .onSubmit { Task { await addExtra() } }
                Button {
                    Task { await addExtra() }
                } label: {
                    Image(systemName: "plus.circle.fill")
                }
                .buttonStyle(.borderless)
                .disabled(newExtraName.trimmedNonEmpty == nil)
            }
            if extras.contains(where: \.checked) {
                Button("Clear Checked Extras") { Task { await clearCheckedExtras() } }
                    .font(.caption)
            }
        } header: {
            Text("Extras")
        } footer: {
            Text(extrasAreRemote
                ? "Synced with your account — also editable on the web and by your AI assistant."
                : "Saved on this device.")
        }
    }

    // MARK: Pantry

    private var pantrySection: some View {
        Section {
            if !inPantry.isEmpty {
                DisclosureGroup("Already in your pantry (\(inPantry.count))", isExpanded: $showPantryItems) {
                    ForEach(inPantry) { item in
                        HStack {
                            Text(item.name).foregroundStyle(.secondary)
                            Spacer()
                            Button("Need It") { removeStaple(matching: item.name) }
                                .buttonStyle(.borderless)
                                .font(.caption)
                        }
                    }
                }
            }
            DisclosureGroup("Pantry staples (\(staples.count))", isExpanded: $showStaplesEditor) {
                ForEach(staples.sorted(), id: \.self) { s in
                    Text(s)
                        .swipeActions {
                            Button("Remove", role: .destructive) { removeStaple(s) }
                        }
                        .contextMenu {
                            Button("Remove", role: .destructive) { removeStaple(s) }
                        }
                }
                HStack {
                    TextField("Add a staple (e.g. salt)", text: $newStaple)
                        .onSubmit { commitNewStaple() }
                    Button("Add") { commitNewStaple() }
                        .buttonStyle(.borderless)
                        .disabled(newStaple.trimmedNonEmpty == nil)
                }
            }
        } header: {
            Text("Pantry")
        } footer: {
            Text("Staples you always have on hand are left off the list and the shared text.")
        }
    }

    // MARK: Logic

    private func rebuild() {
        guard let repo = model.repository else { return }
        recipes = model.selectedShoppingRecipeIds
            .compactMap { try? repo.fetchRecipe(id: $0)?.recipe }
            .sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
        list = ShoppingList.build(from: recipes)
        // Forget checks for items no longer on the list.
        let live = Set((list.measured + list.uncountable).map(\.id))
        let pruned = checked.intersection(live)
        if pruned != checked {
            checked = pruned
            ShoppingPrefs.saveSet(checked, ShoppingPrefs.checkedKey)
        }
    }

    private func toggleChecked(_ id: String) {
        if checked.contains(id) { checked.remove(id) } else { checked.insert(id) }
        ShoppingPrefs.saveSet(checked, ShoppingPrefs.checkedKey)
    }

    private func addPlanned(days: Int) {
        guard let repo = model.repository else { return }
        let start = CookingDay.todayISO
        let end = CookingDay.addingDays(days, to: start)
        let ids = ((try? repo.listCookingEvents(ownerId: model.currentOwnerId, status: .planned)) ?? [])
            .filter { $0.eventDate >= start && $0.eventDate <= end }
            .compactMap(\.recipeId)
        let before = model.selectedShoppingRecipeIds.count
        model.selectedShoppingRecipeIds.formUnion(ids)
        let added = model.selectedShoppingRecipeIds.count - before
        flash = ids.isEmpty
            ? "No meals planned for that range."
            : (added == 0 ? "Those planned recipes are already included." : "Added \(added) planned recipe\(added == 1 ? "" : "s").")
    }

    private func staplesKey(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private func isStaple(_ name: String) -> Bool {
        let key = staplesKey(name)
        return staples.contains { key == $0 || key.hasSuffix(" " + $0) }
    }

    private func addStaple(_ name: String) {
        guard let key = staplesKey(name).trimmedNonEmpty else { return }
        staples.insert(key)
        ShoppingPrefs.saveSet(staples, ShoppingPrefs.pantryKey)
    }

    private func removeStaple(_ staple: String) {
        staples.remove(staple)
        ShoppingPrefs.saveSet(staples, ShoppingPrefs.pantryKey)
    }

    private func removeStaple(matching name: String) {
        let key = staplesKey(name)
        staples = staples.filter { !(key == $0 || key.hasSuffix(" " + $0)) }
        ShoppingPrefs.saveSet(staples, ShoppingPrefs.pantryKey)
    }

    private func commitNewStaple() {
        addStaple(newStaple)
        newStaple = ""
    }

    // MARK: Extras persistence

    private func loadExtras() async {
        guard model.isOnlineAccount else {
            extrasAreRemote = false
            extras = ShoppingPrefs.loadLocalExtras()
            return
        }
        do {
            extras = try await model.supabaseClient.listShoppingListItems()
            extrasAreRemote = true
        } catch {
            // Offline: show the local list so the user can still shop.
            extrasAreRemote = false
            extras = ShoppingPrefs.loadLocalExtras()
        }
    }

    private func addExtra() async {
        guard let name = newExtraName.trimmedNonEmpty else { return }
        let qty = newExtraQuantity.trimmedNonEmpty
        newExtraName = ""
        newExtraQuantity = ""
        if extrasAreRemote {
            do {
                if let row = try await model.supabaseClient.addShoppingListItem(name: name, quantityText: qty) {
                    extras.insert(row, at: 0)
                } else {
                    await loadExtras()
                }
            } catch {
                newExtraName = name
                newExtraQuantity = qty ?? ""
                errorMessage = error.localizedDescription
            }
        } else {
            extras.insert(ShoppingListExtraItem(name: name, quantityText: qty), at: 0)
            ShoppingPrefs.saveLocalExtras(extras)
        }
    }

    private func toggleExtra(_ extra: ShoppingListExtraItem) async {
        guard let i = extras.firstIndex(where: { $0.id == extra.id }) else { return }
        extras[i].checked.toggle()
        let newValue = extras[i].checked
        if extrasAreRemote {
            do {
                try await model.supabaseClient.setShoppingListItemChecked(id: extra.id, checked: newValue)
            } catch {
                if let j = extras.firstIndex(where: { $0.id == extra.id }) { extras[j].checked = !newValue }
                errorMessage = error.localizedDescription
            }
        } else {
            ShoppingPrefs.saveLocalExtras(extras)
        }
    }

    private func deleteExtras(_ doomed: [ShoppingListExtraItem]) async {
        let ids = Set(doomed.map(\.id))
        extras.removeAll { ids.contains($0.id) }
        if extrasAreRemote {
            for id in ids {
                do {
                    try await model.supabaseClient.deleteShoppingListItem(id: id)
                } catch {
                    errorMessage = error.localizedDescription
                }
            }
        } else {
            ShoppingPrefs.saveLocalExtras(extras)
        }
    }

    private func clearCheckedExtras() async {
        if extrasAreRemote {
            do {
                try await model.supabaseClient.deleteCheckedShoppingListItems()
            } catch {
                errorMessage = error.localizedDescription
                return
            }
        }
        extras.removeAll(where: \.checked)
        if !extrasAreRemote { ShoppingPrefs.saveLocalExtras(extras) }
    }

    // MARK: Share / copy

    /// Plain-text list of what still needs buying (pantry staples and checked items omitted).
    private var shareText: String {
        var lines: [String] = []
        let measured = toBuyMeasured.filter { !checked.contains($0.id) }
        let vague = toBuyUncountable.filter { !checked.contains($0.id) }
        let extraLines = extras.filter { !$0.checked }
        for item in measured {
            lines.append("☐ \(item.quantityText) \(item.name)")
        }
        for item in vague {
            lines.append("☐ \(item.name)")
        }
        for extra in extraLines {
            lines.append("☐ \(extra.name)\(extra.quantityText.map { " (\($0))" } ?? "")")
        }
        guard !lines.isEmpty else { return "" }
        var header = "Shopping list"
        if !recipes.isEmpty {
            header += " — " + recipes.map(\.title).joined(separator: ", ")
        }
        return ([header, ""] + lines).joined(separator: "\n")
    }

    private func copyToClipboard() {
        #if os(iOS)
        UIPasteboard.general.string = shareText
        #elseif os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(shareText, forType: .string)
        #endif
        flash = "Copied to the clipboard."
    }
}

/// UserDefaults-backed shopping preferences.
enum ShoppingPrefs {
    static let checkedKey = "cookyourbooks.shopping.checked.v1"
    static let pantryKey = "cookyourbooks.shopping.pantry.v1"
    static let extrasKey = "cookyourbooks.shopping.extras.v1"

    static func loadSet(_ key: String) -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: key) ?? [])
    }

    static func saveSet(_ set: Set<String>, _ key: String) {
        UserDefaults.standard.set(Array(set).sorted(), forKey: key)
    }

    static func loadLocalExtras() -> [ShoppingListExtraItem] {
        guard let data = UserDefaults.standard.data(forKey: extrasKey) else { return [] }
        return (try? JSONDecoder().decode([ShoppingListExtraItem].self, from: data)) ?? []
    }

    static func saveLocalExtras(_ items: [ShoppingListExtraItem]) {
        if let data = try? JSONEncoder().encode(items) {
            UserDefaults.standard.set(data, forKey: extrasKey)
        }
    }
}
