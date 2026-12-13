import CookYourBooksData
import CookYourBooksDomain
import CookYourBooksSync
import SwiftUI

/// Multi-recipe workspace for everything planned on one day
/// (`CookSessionPage.tsx` parity): switch between recipes, one shared set of
/// timers, a combined ingredient checklist, and "mark all cooked".
struct CookSessionView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    let dateISO: String

    private enum Tab: Hashable {
        case combined
        case recipe(String)
    }

    @State private var events: [CookingEvent] = []
    @State private var recipes: [Recipe] = []
    @State private var tab: Tab = .combined
    @State private var timers = CookTimerStore()
    @State private var ingredientChecks: [String: Set<String>] = [:]
    @State private var combinedChecks: Set<String> = []
    @State private var stepChecks: Set<String> = []
    @State private var cookModeRecipe: Recipe?
    @State private var showingAddTimer = false
    @State private var showingMarkAll = false
    @State private var errorMessage: String?
    @AppStorage(RecipeTextScale.storageKey) private var textScale: Double = 1.0

    private var combinedList: ShoppingList { ShoppingList.build(from: recipes) }

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                if recipes.isEmpty {
                    ContentUnavailableView(
                        events.isEmpty ? "Nothing planned" : "No recipes available",
                        systemImage: "calendar",
                        description: Text(events.isEmpty
                            ? "Plan recipes for \(CookingDay.display(dateISO)) to cook them together here."
                            : "Recipes may still be downloading or may have been removed.")
                    )
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack {
                            tabChip("All", .combined)
                            ForEach(recipes) { r in tabChip(r.title, .recipe(r.id)) }
                        }
                    }

                    ScrollView {
                        Group {
                            switch tab {
                            case .combined:
                                combinedView
                            case .recipe(let id):
                                if let r = recipes.first(where: { $0.id == id }) {
                                    recipeView(r)
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }

                }
                CookTimersBar(store: timers)
            }
            .padding()
            .navigationTitle("Cook Session · \(CookingDay.display(dateISO))")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    Button {
                        showingAddTimer = true
                    } label: {
                        Label("Add Timer", systemImage: "timer")
                    }
                    Button {
                        showingMarkAll = true
                    } label: {
                        Label("Mark All Cooked", systemImage: "checkmark.seal")
                    }
                    .disabled(ownedPlannedEvents.isEmpty)
                }
            }
            .sheet(isPresented: $showingAddTimer) {
                AddCookTimerSheet { label, secs in timers.add(label: label, seconds: secs) }
            }
            .sheet(item: $cookModeRecipe) { r in
                CookModeView(recipe: r, timerStore: timers, allowsLogging: false)
            }
            .confirmationDialog(
                "Log \(ownedPlannedEvents.count) planned meal\(ownedPlannedEvents.count == 1 ? "" : "s") as cooked?",
                isPresented: $showingMarkAll,
                titleVisibility: .visible
            ) {
                Button("Mark All Cooked") { markAllCooked() }
                Button("Cancel", role: .cancel) {}
            }
            .alert("Couldn't save", isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(errorMessage ?? "")
            }
            .task { load() }
            .onChange(of: model.lastSyncReport) { _, _ in load() }
        }
        .cookingSheetSize(width: 640, height: 600)
        .modifier(CookIdleTimerModifier())
        .onDisappear { timers.stop() }
    }

    private var ownedPlannedEvents: [CookingEvent] {
        events.filter { $0.status == .planned && $0.ownerId == model.currentOwnerId && $0.sharedWithHouseholdId == nil }
    }

    private func tabChip(_ title: String, _ value: Tab) -> some View {
        Button {
            tab = value
        } label: {
            Text(title)
                .lineLimit(1)
                .font(.callout.weight(tab == value ? .semibold : .regular))
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(tab == value ? Color.orange.opacity(0.2) : Color.secondary.opacity(0.1), in: Capsule())
        }
        .buttonStyle(.plain)
    }

    // MARK: Combined

    private var combinedView: some View {
        let list = combinedList
        return VStack(alignment: .leading, spacing: 12) {
            Text("\(recipes.count) recipes · \(list.measured.count + list.uncountable.count) ingredients")
                .font(.caption)
                .foregroundStyle(.secondary)
            ForEach(list.measured + list.uncountable) { item in
                Button {
                    if combinedChecks.contains(item.id) { combinedChecks.remove(item.id) } else { combinedChecks.insert(item.id) }
                } label: {
                    HStack(alignment: .firstTextBaseline) {
                        Image(systemName: combinedChecks.contains(item.id) ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(combinedChecks.contains(item.id) ? .orange : .secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(item.quantityText == "as needed" ? "" : item.quantityText + " ")\(item.name)")
                                .font(RecipeTextScale.font(textScale))
                                .strikethrough(combinedChecks.contains(item.id))
                            if item.sourceRecipeIds.count > 1 || recipes.count > 1 {
                                Text(item.sourceRecipeIds.compactMap { id in recipes.first { $0.id == id }?.title }.joined(separator: ", "))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: Per recipe

    private func recipeView(_ recipe: Recipe) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(recipe.title).font(.title2.bold())
                Spacer()
                Button {
                    cookModeRecipe = recipe
                } label: {
                    Label("Step-by-Step", systemImage: "flame.fill")
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
                .disabled(recipe.instructions.isEmpty)
            }
            if let slot = events.first(where: { $0.recipeId == recipe.id })?.mealSlot {
                Label(slot.label, systemImage: slot.symbol).font(.caption).foregroundStyle(.orange)
            }

            Text("Ingredients").font(.headline)
            CookIngredientChecklist(
                ingredients: recipe.ingredients,
                checked: Binding(
                    get: { ingredientChecks[recipe.id, default: []] },
                    set: { ingredientChecks[recipe.id] = $0 }
                ),
                textScale: textScale
            )

            Text("Steps").font(.headline)
            ForEach(recipe.instructions) { step in
                stepRow(step, recipe: recipe)
            }
        }
    }

    private func stepRow(_ step: Instruction, recipe: Recipe) -> some View {
        let key = "\(recipe.id)|\(step.id)"
        let done = stepChecks.contains(key)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Button {
                    if done { stepChecks.remove(key) } else { stepChecks.insert(key) }
                } label: {
                    Image(systemName: done ? "checkmark.square.fill" : "square")
                        .foregroundStyle(done ? .orange : .secondary)
                }
                .buttonStyle(.plain)
                Text("\(step.stepNumber).").bold().foregroundStyle(.orange)
                Text(step.text)
                    .font(RecipeTextScale.font(textScale))
                    .foregroundStyle(done ? .secondary : .primary)
                    .strikethrough(done)
                if let t = step.temperature {
                    Text(t.formatted).font(.caption.bold()).foregroundStyle(.red)
                }
            }
            let durations = CookingDurationParser.durations(for: step)
            if !durations.isEmpty {
                CookChipFlow(items: durations) { d in
                    Button {
                        timers.add(label: "\(recipe.title) · \(d.label)", seconds: d.seconds)
                        CookTimerAlert.tick()
                    } label: {
                        Label(d.label, systemImage: "timer")
                    }
                    .buttonStyle(.bordered)
                    .tint(.orange)
                    .font(.caption)
                }
                .padding(.leading, 30)
            }
        }
        .padding(10)
        .background(.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
    }

    // MARK: Data

    private func load() {
        guard let repo = model.repository else { return }
        events = ((try? repo.listCookingEvents(ownerId: model.currentOwnerId, status: .planned)) ?? [])
            .filter { $0.eventDate == dateISO }
        var seen: Set<String> = []
        recipes = events.compactMap(\.recipeId).filter { seen.insert($0).inserted }.compactMap {
            guard let detail = try? repo.fetchRecipeDetail(id: $0), detail.isBodyLoaded else { return nil }
            return detail.recipe
        }
        if case .recipe(let id) = tab, !recipes.contains(where: { $0.id == id }) {
            tab = .combined
        }
    }

    private func markAllCooked() {
        guard let repo = model.repository else { return }
        let selectedIds = Set(ownedPlannedEvents.map(\.id))
        let ownerId = model.currentOwnerId
        var failures: [String] = []
        do {
            let latest = try repo.listCookingEvents(ownerId: ownerId, status: .planned)
            for event in latest where selectedIds.contains(event.id) && event.ownerId == ownerId
                && event.eventDate == dateISO && event.sharedWithHouseholdId == nil {
                do {
                    let snapshot: RecipeSnapshot
                    if let recipeId = event.recipeId {
                        guard let detail = try repo.fetchRecipeDetail(id: recipeId), detail.isBodyLoaded else {
                            failures.append("A planned recipe is unavailable or still downloading.")
                            continue
                        }
                        snapshot = .of(detail.recipe)
                    } else {
                        snapshot = event.recipeSnapshot ?? RecipeSnapshot(
                            title: event.occasionNote ?? "Meal", ingredients: [], instructions: []
                        )
                    }
                    try repo.saveCookingEvent(event.markedCooked(snapshot: snapshot), ownerId: ownerId)
                } catch {
                    failures.append(error.localizedDescription)
                }
            }
        } catch {
            failures.append(error.localizedDescription)
        }
        model.syncCookingChanges()
        load()
        if failures.isEmpty {
            dismiss()
        } else {
            errorMessage = failures.joined(separator: "\n")
        }
    }
}
