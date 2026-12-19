import CookYourBooksData
import CookYourBooksDomain
import SwiftUI

/// Planner + cooking journal (`CookingTrackerPage.tsx` parity): plan meals,
/// log cooks, edit / delete events, cook a day's plan as one session, and send
/// planned meals to the shopping list. A Calendar / List switcher mirrors the
/// web month grid (`CalendarMonth.tsx`) with You-vs-Household day dots.
struct CookingTrackerView: View {
    @Environment(AppModel.self) private var model

    enum DisplayMode: String, CaseIterable, Identifiable {
        case calendar, list
        var id: String { rawValue }
        var label: String { self == .calendar ? "Calendar" : "List" }
    }

    @AppStorage("cookyourbooks.cookingTracker.displayMode") private var displayMode: DisplayMode = .list
    /// Any day inside the month the calendar shows.
    @State private var visibleMonth = Date()
    @State private var selectedDate = CookingDay.todayISO
    /// "You" vs co-member display names (web `useAttribution`).
    @State private var attribution = HouseholdAttribution(currentUserId: "")

    @State private var planned: [CookingEvent] = []
    @State private var cooked: [CookingEvent] = []
    @State private var titles: [String: String] = [:]
    @State private var newSheet: NewTarget?
    @State private var editing: EditTarget?
    @State private var session: SessionTarget?
    @State private var cookingTarget: CookingTarget?
    @State private var openRecipeId: String?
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
        var date: Date? = nil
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
                NavigationLink {
                    MulticookHubView()
                } label: {
                    Label("Multicook · Cook Recipes Together", systemImage: "square.stack.3d.up")
                }
                if plannedRecipeIds(on: todayISO).count > 0 {
                    Button {
                        session = SessionTarget(dateISO: todayISO)
                    } label: {
                        Label("Cook Today's Session", systemImage: "flame")
                    }
                }
            }

            Section {
                Picker("View", selection: $displayMode) {
                    ForEach(DisplayMode.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }

            switch displayMode {
            case .calendar: calendarSections
            case .list: listSections
            }
        }
        .navigationTitle("Cooking Tracker")
        .toolbar { toolbarContent }
        .navigationDestination(item: $openRecipeId) { id in
            RecipeDetailView(recipeId: id)
        }
        .sheet(item: $newSheet, onDismiss: load) { target in
            LogOrPlanCookSheet(mode: target.mode, recipeId: target.recipeId, date: target.date ?? Date())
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
        .task(id: "\(model.currentOwnerId)#\(model.isOnlineAccount)") {
            attribution.currentUserId = model.currentOwnerId
            let names = await model.loadHouseholdMemberNames()
            if !Task.isCancelled { attribution.memberNames = names }
        }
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

    // MARK: List mode

    @ViewBuilder
    private var listSections: some View {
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

    // MARK: Calendar mode

    /// ISO day → "is it mine?" flags for every cook / plan that day.
    private var badgesByDate: [String: [Bool]] {
        var map: [String: [Bool]] = [:]
        for event in planned + cooked {
            map[event.eventDate, default: []].append(isOwned(event))
        }
        return map
    }

    private var selectedDayEvents: [CookingEvent] {
        (planned + cooked)
            .filter { $0.eventDate == selectedDate }
            .sorted { (slotRank($0.mealSlot), $0.status == .cooked ? 0 : 1) < (slotRank($1.mealSlot), $1.status == .cooked ? 0 : 1) }
    }

    @ViewBuilder
    private var calendarSections: some View {
        Section {
            CalendarMonthGrid(
                month: visibleMonth,
                badgesByDate: badgesByDate,
                selectedDate: $selectedDate,
                onPrevMonth: { shiftMonth(-1) },
                onNextMonth: { shiftMonth(1) },
                onToday: {
                    visibleMonth = Date()
                    selectedDate = todayISO
                }
            )
            HStack(spacing: 16) {
                CalendarLegendDot(color: Color.primary, label: "You")
                CalendarLegendDot(color: Color.green, label: "Household")
                Spacer()
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }

        let dayEvents = selectedDayEvents
        Section {
            if dayEvents.isEmpty {
                Text("Nothing cooked or planned for this day.").foregroundStyle(.secondary)
            }
            ForEach(dayEvents) { event in
                if event.status == .cooked {
                    cookedRow(event, showStatusBadge: true)
                } else {
                    plannedRow(event, showStatusBadge: true)
                }
            }
            .onDelete { offsets in delete(offsets.map { dayEvents[$0] }) }
            HStack {
                Button {
                    newSheet = NewTarget(mode: .plan, date: CookingDay.date(selectedDate))
                } label: {
                    Label("Plan for This Day", systemImage: "calendar.badge.plus")
                }
                if selectedDate <= todayISO {
                    Button {
                        newSheet = NewTarget(mode: .log, date: CookingDay.date(selectedDate))
                    } label: {
                        Label("Log a Cook", systemImage: "checkmark.seal")
                    }
                }
            }
            .buttonStyle(.borderless)
        } header: {
            HStack {
                Text(Self.longDayLabel(selectedDate))
                Spacer()
                // Only planned events open in a cook session (CookSessionView
                // loads planned events and dedupes recipe ids), so count the
                // same set — historical cooks would open an empty session.
                let recipeCount = Set(dayEvents.filter { $0.status == .planned }.compactMap(\.recipeId)).count
                if recipeCount > 1 {
                    Button {
                        session = SessionTarget(dateISO: selectedDate)
                    } label: {
                        Label("Cook These Together (\(recipeCount))", systemImage: "flame")
                            .font(.caption)
                    }
                    .buttonStyle(.borderless)
                }
            }
        }
    }

    private func shiftMonth(_ delta: Int) {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .current
        if let next = cal.date(byAdding: .month, value: delta, to: visibleMonth) {
            visibleMonth = next
        }
    }

    /// "Saturday, December 19, 2026" (web `selectedDateLabel`).
    static func longDayLabel(_ iso: String) -> String {
        guard let d = CookingDay.date(iso) else { return iso }
        return d.formatted(.dateTime.weekday(.wide).month(.wide).day().year())
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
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

    // MARK: Rows

    private func title(for event: CookingEvent) -> String {
        if let id = event.recipeId, let t = titles[id] { return t }
        return event.recipeSnapshot?.title ?? event.occasionNote ?? "Meal"
    }

    private func isOwned(_ event: CookingEvent) -> Bool {
        event.ownerId == model.currentOwnerId && event.sharedWithHouseholdId == nil
    }

    private func statusBadge(isCooked: Bool) -> some View {
        Text(isCooked ? "Made" : "Planned")
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                isCooked ? Color.secondary.opacity(0.15) : Color.orange.opacity(0.18),
                in: Capsule()
            )
    }

    private func plannedRow(_ event: CookingEvent, showStatusBadge: Bool = false) -> some View {
        HStack(spacing: 8) {
            Button {
                if let rid = event.recipeId {
                    openRecipeId = rid
                } else {
                    editing = EditTarget(event: event, mode: .plan)
                }
            } label: {
                HStack(spacing: 8) {
                    if showStatusBadge {
                        statusBadge(isCooked: false)
                    }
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
                                Label(attribution.label(for: event.ownerId), systemImage: "person.2")
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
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
        .swipeActions(edge: .leading, allowsFullSwipe: false) {
            if isOwned(event) {
                Button {
                    editing = EditTarget(event: event, mode: .plan)
                } label: {
                    Label("Edit", systemImage: "pencil")
                }
                .tint(.orange)
            }
        }
        .deleteDisabled(!isOwned(event))
        .contextMenu {
            if let rid = event.recipeId {
                Button("View Recipe", systemImage: "book") { openRecipeId = rid }
                Button("Cook Now", systemImage: "flame") { openCookMode(rid, plan: isOwned(event) ? event : nil) }
                Button("Add to Shopping List", systemImage: "cart.badge.plus") { model.selectedShoppingRecipeIds.insert(rid) }
            }
            if isOwned(event) {
                Button("Mark as Cooked…", systemImage: "checkmark.seal") { editing = EditTarget(event: event, mode: .log) }
                Button("Edit Plan…", systemImage: "pencil") { editing = EditTarget(event: event, mode: .plan) }
                Button("Delete", systemImage: "trash", role: .destructive) { delete([event]) }
            }
        }
    }

    @ViewBuilder
    private func cookedRow(_ event: CookingEvent, showStatusBadge: Bool = false) -> some View {
        Group {
            if let rid = event.recipeId {
                NavigationLink {
                    RecipeDetailView(recipeId: rid)
                } label: {
                    cookedRowContent(event, showStatusBadge: showStatusBadge)
                }
            } else {
                Button {
                    editing = EditTarget(event: event, mode: .log)
                } label: {
                    cookedRowContent(event, showStatusBadge: showStatusBadge)
                }
                .buttonStyle(.plain)
            }
        }
        .swipeActions(edge: .leading, allowsFullSwipe: false) {
            if isOwned(event) {
                Button {
                    editing = EditTarget(event: event, mode: .log)
                } label: {
                    Label("Edit", systemImage: "pencil")
                }
                .tint(.orange)
            }
        }
        .deleteDisabled(!isOwned(event))
        .contextMenu {
            if let rid = event.recipeId {
                Button("View Recipe", systemImage: "book") { openRecipeId = rid }
                Button("Cook Again", systemImage: "flame") { openCookMode(rid) }
                Button("Plan Again…", systemImage: "calendar.badge.plus") {
                    newSheet = NewTarget(mode: .plan, recipeId: rid)
                }
            }
            if isOwned(event) {
                Button("Edit Log…", systemImage: "pencil") { editing = EditTarget(event: event, mode: .log) }
                Button("Delete", systemImage: "trash", role: .destructive) { delete([event]) }
            } else {
                Button("View Log Details…", systemImage: "info.circle") { editing = EditTarget(event: event, mode: .log) }
            }
        }
    }

    private func cookedRowContent(_ event: CookingEvent, showStatusBadge: Bool) -> some View {
        HStack(alignment: .top, spacing: 10) {
            if showStatusBadge {
                statusBadge(isCooked: true)
                    .padding(.top, 2)
            }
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
                        Label(attribution.label(for: event.ownerId), systemImage: "person.2")
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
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

// MARK: - Month grid (web `CalendarMonth.tsx`)

/// A 6×7 local-time month grid, week starting Sunday. Each day shows up to
/// four dots — primary for the current user's cooks/plans, green for a
/// household co-member's — plus "+N" overflow. Pure presentational: the
/// parent owns the month, the badges, and the selection.
struct CalendarMonthGrid: View {
    let month: Date
    /// ISO day → one `isMine` flag per entry on that day.
    let badgesByDate: [String: [Bool]]
    @Binding var selectedDate: String
    let onPrevMonth: () -> Void
    let onNextMonth: () -> Void
    var onToday: (() -> Void)?

    private static var calendar: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .current
        cal.firstWeekday = 1
        return cal
    }

    private static let weekdaySymbols = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]
    private let columns = Array(repeating: GridItem(.flexible(), spacing: 4), count: 7)

    /// 42 days from the Sunday on/before the 1st (web `monthMatrix`).
    static func days(inMonthOf date: Date) -> [Date] {
        let cal = calendar
        guard let first = cal.date(from: cal.dateComponents([.year, .month], from: date)) else { return [] }
        let weekday = cal.component(.weekday, from: first) // 1 = Sunday
        guard let start = cal.date(byAdding: .day, value: -(weekday - 1), to: first) else { return [] }
        return (0..<42).compactMap { cal.date(byAdding: .day, value: $0, to: start) }
    }

    var body: some View {
        let cal = Self.calendar
        let shownMonth = cal.component(.month, from: month)
        let todayISO = CookingDay.todayISO
        VStack(spacing: 8) {
            HStack {
                Button(action: onPrevMonth) {
                    Image(systemName: "chevron.left")
                }
                .accessibilityLabel("Previous month")
                Spacer()
                Text(month.formatted(.dateTime.month(.wide).year()))
                    .font(.headline)
                if let onToday {
                    Button("Today", action: onToday)
                        .font(.caption)
                }
                Spacer()
                Button(action: onNextMonth) {
                    Image(systemName: "chevron.right")
                }
                .accessibilityLabel("Next month")
            }
            .buttonStyle(.borderless)

            LazyVGrid(columns: columns, spacing: 4) {
                ForEach(Self.weekdaySymbols, id: \.self) { symbol in
                    Text(symbol)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                }
                ForEach(Self.days(inMonthOf: month), id: \.self) { day in
                    let iso = CookingDay.iso(day)
                    dayCell(
                        day: day, iso: iso,
                        inMonth: cal.component(.month, from: day) == shownMonth,
                        isToday: iso == todayISO,
                        badges: badgesByDate[iso] ?? []
                    )
                }
            }
        }
        .padding(.vertical, 4)
    }

    private func dayCell(day: Date, iso: String, inMonth: Bool, isToday: Bool, badges: [Bool]) -> some View {
        let isSelected = selectedDate == iso
        let count = badges.count
        return Button {
            selectedDate = iso
        } label: {
            VStack(spacing: 3) {
                Text("\(Self.calendar.component(.day, from: day))")
                    .font(.callout.weight(isToday ? .bold : .regular))
                    .foregroundStyle(inMonth ? Color.primary : Color.secondary.opacity(0.6))
                HStack(spacing: 2) {
                    ForEach(Array(badges.prefix(4).enumerated()), id: \.offset) { _, mine in
                        Circle()
                            .fill(mine ? Color.primary : Color.green)
                            .frame(width: 5, height: 5)
                    }
                    if count > 4 {
                        Text("+\(count - 4)").font(.system(size: 8)).foregroundStyle(.secondary)
                    }
                }
                .frame(height: 6)
            }
            .frame(maxWidth: .infinity, minHeight: 42)
            .background(
                isSelected ? Color.orange.opacity(0.18) : Color.clear,
                in: RoundedRectangle(cornerRadius: 8)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(isToday ? Color.orange : Color.clear, lineWidth: 1.5)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(day.formatted(.dateTime.month(.wide).day())), \(count) cook\(count == 1 ? "" : "s")")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private struct CalendarLegendDot: View {
    let color: Color
    let label: String

    var body: some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(label)
        }
    }
}
