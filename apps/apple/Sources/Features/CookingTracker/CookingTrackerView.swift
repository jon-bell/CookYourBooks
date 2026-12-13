import CookYourBooksData
import CookYourBooksDomain
import SwiftUI

/// Planner + cooking journal (`CookingTrackerPage.tsx` parity): plan meals,
/// log cooks, edit / delete events, cook a day's plan as one session, and send
/// planned meals to the shopping list.
struct CookingTrackerView: View {
    @Environment(AppModel.self) private var model

    @State private var planned: [CookingEvent] = []
    @State private var cooked: [CookingEvent] = []
    @State private var titles: [String: String] = [:]
    @State private var newSheet: NewTarget?
    @State private var editing: EditTarget?
    @State private var session: SessionTarget?
    @State private var cookingTarget: CookingTarget?
    @State private var showPast = false
    @State private var flash: String?
    @State private var errorMessage: String?

    private struct CookingTarget: Identifiable {
        let recipe: Recipe
        let plan: CookingEvent?
        var id: String { plan?.id ?? recipe.id }
    }

    private struct NewTarget: Identifiable {
        let id = UUID()
        let mode: LogOrPlanCookSheet.Mode
        var recipeId: String? = nil
    }

    private struct EditTarget: Identifiable {
        let event: CookingEvent
        let mode: LogOrPlanCookSheet.Mode
        var id: String { event.id + mode.rawValue }
    }

    struct SessionTarget: Identifiable, Hashable {
        let dateISO: String
        var id: String { dateISO }
    }

    private var todayISO: String { CookingDay.todayISO }

    private var upcoming: [CookingEvent] {
        planned.filter { $0.eventDate >= todayISO }
    }

    private var overdue: [CookingEvent] {
        planned.filter { $0.eventDate < todayISO }
    }

    /// Upcoming plans grouped by day, soonest first; within a day by meal slot.
    private var upcomingByDay: [(date: String, events: [CookingEvent])] {
        let grouped = Dictionary(grouping: upcoming, by: \.eventDate)
        return grouped.sorted { $0.key < $1.key }.map { day, events in
            (day, events.sorted { slotRank($0.mealSlot) < slotRank($1.mealSlot) })
        }
    }

    var body: some View {
        List {
            if let flash {
                Label(flash, systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            }

            Section {
                HStack(spacing: 10) {
                    Button {
                        newSheet = NewTarget(mode: .plan)
                    } label: {
                        Label("Plan a Meal", systemImage: "calendar.badge.plus").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    Button {
                        newSheet = NewTarget(mode: .log)
                    } label: {
                        Label("Log a Cook", systemImage: "checkmark.seal").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)
                }
                if !upcoming.isEmpty {
                    Button {
                        addPlannedToShoppingList()
                    } label: {
                        Label("Add Planned Meals to Shopping List", systemImage: "cart.badge.plus")
                    }
                }
                if plannedRecipeIds(on: todayISO).count > 0 {
                    Button {
                        session = SessionTarget(dateISO: todayISO)
                    } label: {
                        Label("Cook Today's Session", systemImage: "flame")
                    }
                }
            }

            if upcomingByDay.isEmpty {
                Section("Planned") {
                    Text("No upcoming meals planned.").foregroundStyle(.secondary)
                }
            }
            ForEach(upcomingByDay, id: \.date) { day in
                Section {
                    ForEach(day.events) { event in
                        plannedRow(event)
                    }
                    .onDelete { offsets in delete(offsets.map { day.events[$0] }) }
                } header: {
                    HStack {
                        Text(CookingDay.display(day.date))
                        Spacer()
                        if day.events.contains(where: { $0.recipeId != nil }) {
                            Button {
                                session = SessionTarget(dateISO: day.date)
                            } label: {
                                Label("Cook Session", systemImage: "flame")
                                    .font(.caption)
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                }
            }

            if !overdue.isEmpty {
                Section {
                    DisclosureGroup("Past plans not logged (\(overdue.count))", isExpanded: $showPast) {
                        ForEach(overdue) { event in
                            plannedRow(event)
                        }
                        .onDelete { offsets in delete(offsets.map { overdue[$0] }) }
                    }
                }
            }

            Section("Cooking History (\(cooked.count))") {
                if cooked.isEmpty {
                    Text("Recipes you log as cooked appear here with a snapshot of what you made.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(cooked) { event in
                        cookedRow(event)
                    }
                    .onDelete { offsets in delete(offsets.map { cooked[$0] }) }
                }
            }
        }
        .navigationTitle("Cooking Tracker")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                NavigationLink {
                    ShoppingListView()
                } label: {
                    Label("Shopping List", systemImage: "cart")
                }
                Menu {
                    Button("Plan a Meal…") { newSheet = NewTarget(mode: .plan) }
                    Button("Log a Cook…") { newSheet = NewTarget(mode: .log) }
                } label: {
                    Label("Add", systemImage: "plus")
                }
            }
        }
        .sheet(item: $newSheet, onDismiss: load) { target in
            LogOrPlanCookSheet(mode: target.mode, recipeId: target.recipeId)
        }
        .sheet(item: $editing, onDismiss: load) { target in
            LogOrPlanCookSheet(mode: target.mode, existing: target.event)
        }
        .sheet(item: $session, onDismiss: load) { target in
            CookSessionView(dateISO: target.dateISO)
        }
        .sheet(item: $cookingTarget, onDismiss: load) { target in
            CookModeView(recipe: target.recipe, plannedEvent: target.plan)
        }
        .alert("Couldn't update", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
        .task { load() }
        .onChange(of: model.lastSyncReport) { _, _ in load() }
        .task(id: flash) {
            guard flash != nil else { return }
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled { flash = nil }
        }
        .refreshable {
            await model.syncNow()
            load()
        }
    }

    // MARK: Rows

    private func title(for event: CookingEvent) -> String {
        if let id = event.recipeId, let t = titles[id] { return t }
        return event.recipeSnapshot?.title ?? event.occasionNote ?? "Meal"
    }

    private func isOwned(_ event: CookingEvent) -> Bool {
        event.ownerId == model.currentOwnerId && event.sharedWithHouseholdId == nil
    }

    private func plannedRow(_ event: CookingEvent) -> some View {
        HStack {
            Button {
                editing = EditTarget(event: event, mode: .plan)
            } label: {
                HStack {
                    if let slot = event.mealSlot {
                        Image(systemName: slot.symbol).foregroundStyle(.orange).frame(width: 22)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text(title(for: event)).font(.headline).foregroundStyle(.primary)
                        HStack(spacing: 8) {
                            if let slot = event.mealSlot {
                                Text(slot.label).font(.caption).foregroundStyle(.orange)
                            }
                            if event.eventDate < todayISO {
                                Text(CookingDay.display(event.eventDate)).font(.caption).foregroundStyle(.secondary)
                            }
                            if let note = event.occasionNote, !note.isEmpty {
                                Text(note).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            if !isOwned(event) {
                                Label("Household", systemImage: "person.2").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if isOwned(event) {
                Button("Cooked") { editing = EditTarget(event: event, mode: .log) }
                    .buttonStyle(.bordered)
                    .font(.caption)
            }
        }
        .deleteDisabled(!isOwned(event))
        .contextMenu {
            if let rid = event.recipeId {
                Button("Cook Now") { openCookMode(rid, plan: isOwned(event) ? event : nil) }
                Button("Add to Shopping List") { model.selectedShoppingRecipeIds.insert(rid) }
            }
            if isOwned(event) {
                Button("Mark as Cooked…") { editing = EditTarget(event: event, mode: .log) }
                Button("Edit Plan…") { editing = EditTarget(event: event, mode: .plan) }
                Button("Delete", role: .destructive) { delete([event]) }
            }
        }
    }

    private func cookedRow(_ event: CookingEvent) -> some View {
        Button {
            editing = EditTarget(event: event, mode: .log)
        } label: {
            HStack(alignment: .top, spacing: 10) {
                if let first = event.photoPaths.first {
                    CookingPhotoThumb(path: first, size: 52)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(event.recipeSnapshot?.title ?? title(for: event))
                        .font(.headline)
                        .foregroundStyle(.primary)
                    HStack(spacing: 8) {
                        Text(CookingDay.display(event.eventDate)).font(.caption).foregroundStyle(.secondary)
                        if let slot = event.mealSlot {
                            Text(slot.label).font(.caption).foregroundStyle(.orange)
                        }
                        if !event.adjustments.isEmpty {
                            Text("\(event.adjustments.count) adjustment\(event.adjustments.count == 1 ? "" : "s")")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        if !isOwned(event) {
                            Label("Household", systemImage: "person.2").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    if let note = event.occasionNote, !note.isEmpty {
                        Text(note).font(.callout)
                    }
                    if let notes = event.notes, !notes.isEmpty {
                        Text(notes).font(.callout).foregroundStyle(.secondary).lineLimit(3)
                    }
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .deleteDisabled(!isOwned(event))
        .contextMenu {
            if let rid = event.recipeId {
                Button("Cook Again") { openCookMode(rid) }
                Button("Plan Again…") {
                    newSheet = NewTarget(mode: .plan, recipeId: rid)
                }
            }
            if isOwned(event) {
                Button("Delete", role: .destructive) { delete([event]) }
            }
        }
    }

    // MARK: Actions

    private func load() {
        guard let repo = model.repository else { return }
        planned = ((try? repo.listCookingEvents(ownerId: model.currentOwnerId, status: .planned)) ?? [])
            .sorted { ($0.eventDate, slotRank($0.mealSlot)) < ($1.eventDate, slotRank($1.mealSlot)) }
        cooked = (try? repo.listCookingEvents(ownerId: model.currentOwnerId, status: .cooked)) ?? []
        titles = Dictionary(uniqueKeysWithValues: Set((planned + cooked).compactMap(\.recipeId)).compactMap { id in
            guard let record = try? repo.fetchRecipeRecord(id: id), !record.deleted else { return nil }
            return (id, record.title)
        })
    }

    private func slotRank(_ slot: MealSlot?) -> Int {
        switch slot {
        case .breakfast: 0
        case .lunch: 1
        case .snack: 2
        case .dinner: 3
        case nil: 4
        }
    }

    private func plannedRecipeIds(on day: String) -> [String] {
        planned.filter { $0.eventDate == day }.compactMap(\.recipeId)
    }

    private func addPlannedToShoppingList() {
        let ids = Set(upcoming.compactMap(\.recipeId))
        let before = model.selectedShoppingRecipeIds.count
        model.selectedShoppingRecipeIds.formUnion(ids)
        let added = model.selectedShoppingRecipeIds.count - before
        flash = added == 0
            ? "Planned recipes are already on your shopping list."
            : "Added \(added) recipe\(added == 1 ? "" : "s") to your shopping list."
    }

    private func delete(_ events: [CookingEvent]) {
        guard let repo = model.repository else { return }
        let ownerId = model.currentOwnerId
        var removedPhotos: [String] = []
        for event in events where isOwned(event) {
            do {
                try repo.deleteCookingEvent(id: event.id)
                removedPhotos += event.photoPaths
            } catch {
                errorMessage = error.localizedDescription
            }
        }
        model.syncCookingChanges()
        load()
        if model.isOnlineAccount, !removedPhotos.isEmpty {
            let client = model.supabaseClient
            let paths = removedPhotos
            Task { try? await client.deleteCookingPhotos(paths: paths, ownerId: ownerId) }
        }
    }

    private func openCookMode(_ recipeId: String, plan: CookingEvent? = nil) {
        guard let detail = try? model.repository?.fetchRecipeDetail(id: recipeId),
              detail.isBodyLoaded else {
            errorMessage = "This recipe is unavailable or still downloading."
            return
        }
        cookingTarget = CookingTarget(recipe: detail.recipe, plan: plan)
    }
}
