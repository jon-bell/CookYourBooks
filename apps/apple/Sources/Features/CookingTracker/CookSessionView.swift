import CookYourBooksData
import CookYourBooksDomain
import SwiftUI

/// Multi-recipe workspace for everything planned on one day.
/// Hydrates or reuses a synced `MulticookSession` for `dateISO` and presents
/// the full `MulticookWorkspaceView` (ingredient overlay, bowls & equipment
/// counts, oven conflicts, unified timeline, AI cook plan, and shared timers).
struct CookSessionView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    let dateISO: String

    @State private var sessionId: String?
    @State private var isEmptyDay = false

    var body: some View {
        NavigationStack {
            Group {
                if let sessionId {
                    MulticookWorkspaceView(sessionId: sessionId, showCloseButton: true)
                } else if isEmptyDay {
                    ContentUnavailableView(
                        "Nothing planned",
                        systemImage: "calendar",
                        description: Text("Plan recipes for \(CookingDay.display(dateISO)) to cook them together in Multicook.")
                    )
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Close") { dismiss() }
                        }
                    }
                } else {
                    ProgressView("Preparing Multicook…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("Close") { dismiss() }
                            }
                        }
                }
            }
        }
        .cookingSheetSize(width: 720, height: 640)
        .task(id: dateISO) { hydrate() }
        .onChange(of: model.lastSyncReport) { _, _ in hydrate() }
    }

    private func hydrate() {
        guard let repo = model.repository else { return }
        let ownerId = model.currentOwnerId
        let dayEvents = ((try? repo.listCookingEvents(ownerId: ownerId)) ?? [])
            .filter { $0.eventDate == dateISO }

        var order: [String] = []
        var plannedByRecipe: [String: [String]] = [:]
        var hasOwnedCooked: Set<String> = []

        for ev in dayEvents {
            guard let rid = ev.recipeId else { continue }
            if plannedByRecipe[rid] == nil {
                plannedByRecipe[rid] = []
                order.append(rid)
            }
            let isOwned = ev.ownerId == ownerId && ev.sharedWithHouseholdId == nil
            if isOwned {
                if ev.status == .planned {
                    plannedByRecipe[rid, default: []].append(ev.id)
                } else if ev.status == .cooked {
                    hasOwnedCooked.insert(rid)
                }
            }
        }

        let links: [MulticookCalendarRecipeLink] = order.map { rid in
            let plannedIds = plannedByRecipe[rid] ?? []
            return MulticookCalendarRecipeLink(
                recipeId: rid,
                cookingEventIds: plannedIds,
                alreadyCooked: plannedIds.isEmpty && hasOwnedCooked.contains(rid)
            )
        }

        if let existing = try? repo.findMulticookSession(ownerId: ownerId, plannedDate: dateISO) {
            let reconciled = existing.reconcilingCalendarLinks(links)
            if reconciled != existing {
                try? repo.saveMulticookSession(reconciled, ownerId: ownerId)
                model.syncCookingChanges()
            }
            sessionId = existing.id
            isEmptyDay = false
            return
        }

        guard !links.isEmpty else {
            isEmptyDay = true
            return
        }

        let initialEntries: [MulticookRecipeEntry] = links.enumerated().map { idx, link in
            MulticookRecipeEntry(
                recipeId: link.recipeId,
                scaleFactor: 1.0,
                colorIndex: idx % 6,
                cookingEventIds: link.cookingEventIds.isEmpty ? nil : link.cookingEventIds,
                alreadyCooked: link.alreadyCooked ? true : nil
            )
        }

        let created = MulticookSession(
            ownerId: ownerId,
            title: "Cook Session · \(CookingDay.display(dateISO))",
            status: .active,
            plannedDate: dateISO,
            recipes: initialEntries
        )
        try? repo.saveMulticookSession(created, ownerId: ownerId)
        model.syncCookingChanges()
        sessionId = created.id
        isEmptyDay = false
    }
}
