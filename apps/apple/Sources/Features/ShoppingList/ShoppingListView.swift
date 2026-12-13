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
/// - Extras are saved locally per account and reconciled with
///   `shopping_list_items` when connected.
struct ShoppingListView: View {
    @Environment(AppModel.self) private var model

    @State private var list = ShoppingList(measured: [], uncountable: [])
    @State private var recipes: [Recipe] = []
    @State private var unloadedRecipeIds: Set<String> = []
    @State private var checked: Set<String> = []
    @State private var staples: Set<String> = []
    @State private var extrasStore = ShoppingExtrasStore.shared
    @State private var newExtraName = ""
    @State private var newExtraQuantity = ""
    @State private var newStaple = ""
    @State private var showingRecipePicker = false
    @State private var showPantryItems = false
    @State private var showStaplesEditor = false
    @State private var flash: String?
    @State private var errorMessage: String?

    private var extraOwnerId: String? { model.isOnlineAccount ? model.currentOwnerId : nil }
    private var extras: [ShoppingListExtraItem] { extrasStore.list(ownerId: extraOwnerId) }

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
                        ShoppingPrefs.saveSet(checked, ShoppingPrefs.checkedKey(for: model.currentOwnerId))
                    }
                    .disabled(checked.isEmpty)
                    Button("Remove All Recipes", role: .destructive) {
                        model.selectedShoppingRecipeIds.removeAll()
                        checked.removeAll()
                        ShoppingPrefs.saveSet(checked, ShoppingPrefs.checkedKey(for: model.currentOwnerId))
                    }
                    .disabled(model.selectedShoppingRecipeIds.isEmpty)
                } label: {
                    Label("More", systemImage: "ellipsis.circle")
                }
            }
        }
        .sheet(isPresented: $showingRecipePicker) {
            RecipeLinkPickerSheet(title: "Add Recipes", preselectedIds: model.selectedShoppingRecipeIds) { picked in
                model.selectedShoppingRecipeIds = picked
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
        .task(id: model.currentOwnerId) {
            loadScopedPrefs()
            rebuild()
        }
        .task(id: model.selectedShoppingRecipeIds) { rebuild() }
        .onChange(of: model.lastSyncReport) { _, _ in rebuild() }
        .onChange(of: model.collectionSummaries) { _, _ in rebuild() }
        .task(id: extraOwnerId) {
            guard let ownerId = extraOwnerId else { return }
            let client = model.supabaseClient
            while !Task.isCancelled {
                await extrasStore.sync(ownerId: ownerId, client: client)
                do {
                    try await Task.sleep(for: .seconds(20))
                } catch {
                    return
                }
            }
        }
        .task(id: flash) {
            guard flash != nil else { return }
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled { flash = nil }
        }
        .refreshable {
            rebuild()
            if let ownerId = extraOwnerId {
                await extrasStore.sync(ownerId: ownerId, client: model.supabaseClient)
            }
        }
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
                            Text(unloadedRecipeIds.contains(r.id) ? "Still downloading" : "\(r.ingredients.count) ingredients")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                #if os(iOS)
                .swipeActions {
                    Button("Remove", role: .destructive) { model.selectedShoppingRecipeIds.remove(r.id) }
                }
                #endif
                .contextMenu {
                    Button("Remove from List", role: .destructive) { model.selectedShoppingRecipeIds.remove(r.id) }
                }
            }
            .onDelete { offsets in
                for i in offsets { model.selectedShoppingRecipeIds.remove(recipes[i].id) }
            }
            let unavailable = model.selectedShoppingRecipeIds.subtracting(recipes.map(\.id))
            if !unavailable.isEmpty {
                Button("Remove Unavailable Recipes", role: .destructive) {
                    model.selectedShoppingRecipeIds.subtract(unavailable)
                }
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
        #if os(iOS)
        .swipeActions(edge: .leading) {
            Button("Pantry") { addStaple(item.name) }.tint(.green)
        }
        #endif
    }

    private func sourceTitles(_ item: ShoppingItem) -> String {
        item.sourceRecipeIds.compactMap { id in recipes.first { $0.id == id }?.title }.joined(separator: ", ")
    }

    // MARK: Extras

    private var extrasSection: some View {
        Section {
            ForEach(extras) { extra in
                Button {
                    editExtras([.check(extra.id, !extra.checked)])
                } label: {
                    HStack {
                        Image(systemName: extra.checked ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(extra.checked ? .orange : .secondary)
                        VStack(alignment: .leading) {
                            Text(extra.name)
                                .strikethrough(extra.checked)
                                .foregroundStyle(extra.checked ? .secondary : .primary)
                            if let note = extra.note?.trimmedNonEmpty {
                                Text(note).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        if let q = extra.quantityText, !q.isEmpty {
                            Text(q).font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .contextMenu {
                    Button("Remove", role: .destructive) { editExtras([.remove(extra.id)]) }
                }
            }
            .onDelete { offsets in
                let ids = extras.map(\.id)
                editExtras(offsets.compactMap { ids.indices.contains($0) ? .remove(ids[$0]) : nil })
            }
            HStack {
                TextField("Add an item (e.g. paper towels)", text: $newExtraName)
                    .onSubmit { addExtra() }
                TextField("Qty", text: $newExtraQuantity)
                    .frame(maxWidth: 80)
                    .onSubmit { addExtra() }
                Button {
                    addExtra()
                } label: {
                    Image(systemName: "plus.circle.fill")
                }
                .buttonStyle(.borderless)
                .disabled(newExtraName.trimmedNonEmpty == nil)
            }
            if extras.contains(where: \.checked) {
                Button("Clear Checked Extras") {
                    editExtras(extras.filter(\.checked).map { .remove($0.id) })
                }
                    .font(.caption)
            }
            if let ownerId = extraOwnerId, !extrasStore.list(ownerId: nil).isEmpty {
                Button("Import Device Extras") {
                    extrasStore.importDeviceExtras(ownerId: ownerId)
                    retryExtrasSync(ownerId)
                }
            }
        } header: {
            Text("Extras")
        } footer: {
            if let ownerId = extraOwnerId {
                if extrasStore.needsSync(ownerId: ownerId) {
                    Text("Changes are saved on this device and waiting to sync.")
                }
                if let message = extrasStore.errors[ownerId] {
                    Text(message)
                    Button("Retry Sync") { retryExtrasSync(ownerId) }
                }
            } else {
                Text("Saved on this device.")
            }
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
                        #if os(iOS)
                        .swipeActions {
                            Button("Remove", role: .destructive) { removeStaple(s) }
                        }
                        #endif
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
        let details = model.selectedShoppingRecipeIds
            .compactMap { try? repo.fetchRecipeDetail(id: $0) }
            .sorted { $0.recipe.title.localizedCaseInsensitiveCompare($1.recipe.title) == .orderedAscending }
        recipes = details.map(\.recipe)
        unloadedRecipeIds = Set(details.filter { !$0.isBodyLoaded }.map { $0.recipe.id })
        list = ShoppingList.build(from: details.filter(\.isBodyLoaded).map(\.recipe))
        // The selection may include recipes still downloading or temporarily
        // unavailable. Keep check marks until the full selection can be read.
        guard details.count == model.selectedShoppingRecipeIds.count, unloadedRecipeIds.isEmpty else { return }
        let live = Set((list.measured + list.uncountable).map(\.id))
        let pruned = checked.intersection(live)
        if pruned != checked {
            checked = pruned
            ShoppingPrefs.saveSet(checked, ShoppingPrefs.checkedKey(for: model.currentOwnerId))
        }
    }

    private func loadScopedPrefs() {
        checked = ShoppingPrefs.loadSet(ShoppingPrefs.checkedKey(for: model.currentOwnerId))
        staples = ShoppingPrefs.loadSet(ShoppingPrefs.pantryKey(for: model.currentOwnerId))
    }

    private func toggleChecked(_ id: String) {
        if checked.contains(id) { checked.remove(id) } else { checked.insert(id) }
        ShoppingPrefs.saveSet(checked, ShoppingPrefs.checkedKey(for: model.currentOwnerId))
    }

    private func addPlanned(days: Int) {
        guard let repo = model.repository else { return }
        let start = CookingDay.todayISO
        let end = CookingDay.addingDays(days, to: start)
        let events: [CookingEvent]
        do {
            events = try repo.listCookingEvents(ownerId: model.currentOwnerId, status: .planned)
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        let ids = events.filter { $0.eventDate >= start && $0.eventDate <= end }.compactMap(\.recipeId)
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
        return staples.contains(key)
    }

    private func addStaple(_ name: String) {
        guard let key = staplesKey(name).trimmedNonEmpty else { return }
        staples.insert(key)
        ShoppingPrefs.saveSet(staples, ShoppingPrefs.pantryKey(for: model.currentOwnerId))
    }

    private func removeStaple(_ staple: String) {
        staples.remove(staple)
        ShoppingPrefs.saveSet(staples, ShoppingPrefs.pantryKey(for: model.currentOwnerId))
    }

    private func removeStaple(matching name: String) {
        removeStaple(staplesKey(name))
    }

    private func commitNewStaple() {
        addStaple(newStaple)
        newStaple = ""
    }

    // MARK: Extras persistence

    private func addExtra() {
        guard let name = newExtraName.trimmedNonEmpty else { return }
        let extra = ShoppingListExtraItem(
            name: name, quantityText: newExtraQuantity.trimmedNonEmpty,
            createdAt: ISO8601DateFormatter().string(from: .now)
        )
        editExtras([.insert(extra)])
        newExtraName = ""
        newExtraQuantity = ""
    }

    private func editExtras(_ changes: [ShoppingExtrasStore.Change]) {
        let ownerId = extraOwnerId
        extrasStore.edit(changes, ownerId: ownerId)
        if let ownerId { retryExtrasSync(ownerId) }
    }

    private func retryExtrasSync(_ ownerId: String) {
        let client = model.supabaseClient
        Task { await extrasStore.sync(ownerId: ownerId, client: client) }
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
            let quantity = extra.quantityText?.trimmedNonEmpty.map { "\($0) " } ?? ""
            let note = extra.note?.trimmedNonEmpty.map { " (\($0))" } ?? ""
            lines.append("☐ \(quantity)\(extra.name)\(note)")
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

    static func checkedKey(for ownerId: String) -> String { "\(checkedKey).\(ownerId)" }
    static func pantryKey(for ownerId: String) -> String { "\(pantryKey).\(ownerId)" }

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

}

/// Cached rows and queued mutations are persisted together. A single drain
/// per account preserves the order of quick toggles, deletes and inserts.
@Observable
@MainActor
private final class ShoppingExtrasStore {
    static let shared = ShoppingExtrasStore()

    enum Change: Codable {
        case insert(ShoppingListExtraItem)
        case check(String, Bool)
        case remove(String)

        func apply(to items: inout [ShoppingListExtraItem]) {
            switch self {
            case .insert(let item):
                if !items.contains(where: { $0.id == item.id }) { items.insert(item, at: 0) }
            case .check(let id, let value):
                if let index = items.firstIndex(where: { $0.id == id }) { items[index].checked = value }
            case .remove(let id):
                items.removeAll { $0.id == id }
            }
        }

        func send(ownerId: String, client: SupabaseClient) async throws {
            switch self {
            case .insert(let item):
                try await client.insertShoppingListItemIfMissing(item, ownerId: ownerId)
            case .check(let id, let checked):
                try await client.setShoppingListItemChecked(id: id, checked: checked, ownerId: ownerId)
            case .remove(let id):
                try await client.deleteShoppingListItem(id: id, ownerId: ownerId)
            }
        }
    }

    private struct State: Codable {
        var items: [ShoppingListExtraItem] = []
        var pending: [Change] = []
    }

    private var states: [String: State] = [:]
    private var syncing: Set<String> = []
    private(set) var errors: [String: String] = [:]

    private func storageKey(_ ownerId: String?) -> String {
        "cookyourbooks.shopping.accountExtras.v1." + (ownerId ?? "device")
    }

    private func state(_ ownerId: String?) -> State {
        let key = storageKey(ownerId)
        if let state = states[key] { return state }
        if let data = UserDefaults.standard.data(forKey: key),
           let state = try? JSONDecoder().decode(State.self, from: data) { return state }
        return State(items: ownerId == nil ? ShoppingPrefs.loadLocalExtras() : [])
    }

    private func save(_ state: State, ownerId: String?) {
        let key = storageKey(ownerId)
        if let data = try? JSONEncoder().encode(state) {
            UserDefaults.standard.set(data, forKey: key)
        }
        states[key] = state
    }

    func list(ownerId: String?) -> [ShoppingListExtraItem] {
        let items = state(ownerId).items
        return items.filter { !$0.checked } + items.filter(\.checked)
    }

    func needsSync(ownerId: String) -> Bool { !state(ownerId).pending.isEmpty }

    func edit(_ changes: [Change], ownerId: String?) {
        guard !changes.isEmpty else { return }
        var next = state(ownerId)
        for change in changes { change.apply(to: &next.items) }
        if ownerId != nil { next.pending.append(contentsOf: changes) }
        save(next, ownerId: ownerId)
    }

    func importDeviceExtras(ownerId: String) {
        let knownIds = Set(state(ownerId).items.map(\.id))
        let changes = state(nil).items.filter { !knownIds.contains($0.id) }.reversed().map(Change.insert)
        edit(changes, ownerId: ownerId)
        save(State(), ownerId: nil)
        UserDefaults.standard.removeObject(forKey: ShoppingPrefs.extrasKey)
    }

    func sync(ownerId: String, client: SupabaseClient) async {
        guard syncing.insert(ownerId).inserted else { return }
        defer { syncing.remove(ownerId) }
        do {
            while true {
                try Task.checkCancellation()
                while let change = state(ownerId).pending.first {
                    try await change.send(ownerId: ownerId, client: client)
                    var next = state(ownerId)
                    next.pending.removeFirst()
                    save(next, ownerId: ownerId)
                    try Task.checkCancellation()
                }
                let remote = try await client.listShoppingListItems(ownerId: ownerId)
                try Task.checkCancellation()
                // A mutation made while the GET was in flight is already on disk.
                // Send it before installing a new remote snapshot.
                if state(ownerId).pending.isEmpty {
                    save(State(items: remote), ownerId: ownerId)
                    errors[ownerId] = nil
                    break
                }
            }
        } catch {
            if !Task.isCancelled { errors[ownerId] = error.localizedDescription }
        }
    }
}
