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
    }

    private func hydrate() {
        guard let repo = model.repository else { return }
        let ownerId = model.currentOwnerId
        let dayEvents = ((try? repo.listCookingEvents(ownerId: ownerId, status: .planned)) ?? [])
            .filter { $0.eventDate == dateISO }

        var seen: Set<String> = []
        let plannedEntries: [MulticookRecipeEntry] = dayEvents.compactMap { ev in
            guard let rid = ev.recipeId, seen.insert(rid).inserted else { return nil }
            let linkedEventId = (ev.ownerId == ownerId && ev.sharedWithHouseholdId == nil) ? ev.id : nil
            return MulticookRecipeEntry(
                recipeId: rid,
                scaleFactor: 1.0,
                colorIndex: (seen.count - 1) % 6,
                cookingEventId: linkedEventId
            )
        }

        if let existing = try? repo.findMulticookSession(ownerId: ownerId, plannedDate: dateISO) {
            var updated = existing
            var changed = false
            for entry in plannedEntries where !updated.recipes.contains(where: { $0.recipeId == entry.recipeId }) {
                updated = updated.addingRecipe(
                    entry.recipeId,
                    scaleFactor: entry.scaleFactor,
                    cookingEventId: entry.cookingEventId
                )
                changed = true
            }
            if changed {
                try? repo.saveMulticookSession(updated, ownerId: ownerId)
                model.syncCookingChanges()
            }
            sessionId = existing.id
            isEmptyDay = false
            return
        }

        guard !plannedEntries.isEmpty else {
            isEmptyDay = true
            return
        }

        let created = MulticookSession(
            ownerId: ownerId,
            title: "Cook Session · \(CookingDay.display(dateISO))",
            status: .active,
            plannedDate: dateISO,
            recipes: plannedEntries
        )
        try? repo.saveMulticookSession(created, ownerId: ownerId)
        model.syncCookingChanges()
        sessionId = created.id
        isEmptyDay = false
    }
}
