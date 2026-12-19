import CookYourBooksData
import CookYourBooksDomain
import SwiftUI

/// Multicook hub: start an on-the-go session, preplan a named/scheduled menu,
/// or jump back into any active, planned, or past Multicook session.
struct MulticookHubView: View {
    @Environment(AppModel.self) private var model

    @State private var sessions: [MulticookSession] = []
    @State private var showingQuickPicker = false
    @State private var showingPreplan = false
    @State private var openSessionId: String?
    @State private var errorMessage: String?

    private var activeSessions: [MulticookSession] { sessions.filter { $0.status == .active } }
    private var plannedSessions: [MulticookSession] { sessions.filter { $0.status == .planned } }
    private var completedSessions: [MulticookSession] { sessions.filter { $0.status == .completed } }

    var body: some View {
        List {
            Section {
                HStack(spacing: 10) {
                    Button {
                        showingQuickPicker = true
                    } label: {
                        Label("Start Quick Multicook", systemImage: "flame.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)

                    Button {
                        showingPreplan = true
                    } label: {
                        Label("Preplan Menu", systemImage: "calendar.badge.plus")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                }
            }

            if sessions.isEmpty {
                Section {
                    ContentUnavailableView(
                        "Cook Multiple Recipes Together",
                        systemImage: "square.stack.3d.up",
                        description: Text("Overlay shared ingredients like sugar and butter, count mixing bowls upfront, catch oven conflicts, and follow one timeline with shared timers.")
                    )
                }
            } else {
                if !activeSessions.isEmpty {
                    Section("Active Now") {
                        ForEach(activeSessions) { sessionRow($0) }
                    }
                }
                if !plannedSessions.isEmpty {
                    Section("Preplanned Menus") {
                        ForEach(plannedSessions) { sessionRow($0) }
                    }
                }
                if !completedSessions.isEmpty {
                    Section("Past Multicooks") {
                        ForEach(completedSessions) { sessionRow($0) }
                    }
                }
            }
        }
        .navigationTitle("Multicook")
        .navigationDestination(item: $openSessionId) { id in
            MulticookWorkspaceView(sessionId: id)
        }
        .sheet(isPresented: $showingQuickPicker) {
            RecipeLinkPickerSheet(title: "Pick Recipes to Cook Now", preselectedIds: []) { picked in
                createQuickSession(recipeIds: Array(picked).sorted())
            }
        }
        .sheet(isPresented: $showingPreplan) {
            PreplanMulticookSheet { created in
                saveAndOpen(created)
            }
        }
        .alert("Multicook", isPresented: Binding(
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

    private func sessionRow(_ session: MulticookSession) -> some View {
        Button {
            openSessionId = session.id
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(session.title.isEmpty ? "Multicook Session" : session.title)
                        .font(.headline)
                        .foregroundStyle(.primary)
                    HStack(spacing: 6) {
                        Text("\(session.recipes.count) recipe\(session.recipes.count == 1 ? "" : "s")")
                        if let date = session.plannedDate {
                            Text("· \(CookingDay.display(date))")
                        }
                        if let slot = session.mealSlot {
                            Text("· \(slot.label)")
                        }
                        if session.aiPlan != nil {
                            Label("AI Plan", systemImage: "sparkles")
                                .foregroundStyle(.purple)
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
        .buttonStyle(.plain)
        .swipeActions(edge: .trailing) {
            if session.ownerId == model.currentOwnerId && session.sharedWithHouseholdId == nil {
                Button(role: .destructive) {
                    deleteSession(session.id)
                } label: {
                    Label("Delete", systemImage: "trash")
                }
            }
        }
    }

    private func load() {
        guard let repo = model.repository else { return }
        sessions = (try? repo.listMulticookSessions(ownerId: model.currentOwnerId)) ?? []
    }

    private func createQuickSession(recipeIds: [String]) {
        guard !recipeIds.isEmpty else { return }
        let created = MulticookSession.create(
            ownerId: model.currentOwnerId,
            title: "Quick Multicook",
            status: .active,
            recipeIds: recipeIds
        )
        saveAndOpen(created)
    }

    private func saveAndOpen(_ created: MulticookSession) {
        guard let repo = model.repository else { return }
        do {
            try repo.saveMulticookSession(created, ownerId: model.currentOwnerId)
            model.syncCookingChanges()
            load()
            openSessionId = created.id
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func deleteSession(_ id: String) {
        guard let repo = model.repository else { return }
        do {
            try repo.deleteMulticookSession(id: id)
            model.syncCookingChanges()
            load()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

private struct PreplanMulticookSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let onCreate: (MulticookSession) -> Void

    @State private var title = ""
    @State private var hasDate = true
    @State private var date = Date()
    @State private var mealSlot: MealSlot? = .dinner
    @State private var serveTime = ""
    @State private var selectedIds: Set<String> = []
    @State private var showingPicker = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Menu") {
                    TextField("Title (e.g. Sunday Dinner)", text: $title)
                    Button {
                        showingPicker = true
                    } label: {
                        HStack {
                            Text("Recipes")
                            Spacer()
                            Text(selectedIds.isEmpty ? "Pick recipes…" : "\(selectedIds.count) selected")
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Section("Schedule") {
                    Toggle("Plan for a Date", isOn: $hasDate)
                    if hasDate {
                        DatePicker("Date", selection: $date, displayedComponents: .date)
                        Picker("Meal Slot", selection: $mealSlot) {
                            Text("Anytime").tag(MealSlot?.none)
                            ForEach(MealSlot.allCases, id: \.self) { slot in
                                Text(slot.label).tag(MealSlot?.some(slot))
                            }
                        }
                    }
                    TextField("Target Serve Time (e.g. 19:00)", text: $serveTime)
                }
            }
            .navigationTitle("Preplan Multicook")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create") {
                        let session = MulticookSession.create(
                            ownerId: model.currentOwnerId,
                            title: title.trimmedNonEmpty ?? "Planned Multicook",
                            status: .planned,
                            plannedDate: hasDate ? CookingDay.iso(date) : nil,
                            mealSlot: hasDate ? mealSlot : nil,
                            targetServeTime: serveTime.trimmedNonEmpty,
                            recipeIds: Array(selectedIds).sorted()
                        )
                        onCreate(session)
                        dismiss()
                    }
                    .disabled(selectedIds.isEmpty)
                }
            }
            .sheet(isPresented: $showingPicker) {
                RecipeLinkPickerSheet(title: "Pick Recipes", preselectedIds: selectedIds) { picked in
                    selectedIds = picked
                }
            }
        }
        .cookingSheetSize(width: 440, height: 420)
    }
}
