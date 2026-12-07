import CookYourBooksDomain
import SwiftUI

struct CookingTrackerView: View {
    @Environment(AppModel.self) private var model
    @State private var planned: [CookingEvent] = []
    @State private var cooked: [CookingEvent] = []

    var body: some View {
        List {
            Section("Planned (\(planned.count))") {
                if planned.isEmpty {
                    Text("No upcoming meals planned.").foregroundStyle(.secondary)
                } else {
                    ForEach(planned) { event in
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(event.occasionNote ?? event.eventDate).font(.headline)
                                HStack(spacing: 8) {
                                    Text(event.eventDate).font(.caption).foregroundStyle(.secondary)
                                    if let slot = event.mealSlot {
                                        Text(slot.rawValue.capitalized).font(.caption).foregroundStyle(.orange)
                                    }
                                }
                            }
                            Spacer()
                            // Co-members' plans are read-only (household sharing).
                            if event.sharedWithHouseholdId == nil {
                                Button("Mark Cooked") { markCooked(event) }
                                    .buttonStyle(.bordered)
                            }
                        }
                    }
                }
            }

            Section("Cooking History (\(cooked.count))") {
                if cooked.isEmpty {
                    Text("Recipes you log as cooked appear here with durable snapshots.").foregroundStyle(.secondary)
                } else {
                    ForEach(cooked) { event in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(event.recipeSnapshot?.title ?? event.occasionNote ?? "Cooked Meal")
                                .font(.headline)
                            HStack(spacing: 8) {
                                Text(event.eventDate).font(.caption).foregroundStyle(.secondary)
                                if let slot = event.mealSlot {
                                    Text(slot.rawValue.capitalized).font(.caption).foregroundStyle(.orange)
                                }
                                if !event.adjustments.isEmpty {
                                    Text("\(event.adjustments.count) adjustments")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            if let notes = event.notes, !notes.isEmpty {
                                Text(notes).font(.callout).foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
        }
        .navigationTitle("Cooking Tracker")
        .task { load() }
    }

    private func load() {
        guard let repo = model.repository else { return }
        planned = (try? repo.listCookingEvents(ownerId: model.currentOwnerId, status: .planned)) ?? []
        cooked = (try? repo.listCookingEvents(ownerId: model.currentOwnerId, status: .cooked)) ?? []
    }

    private func markCooked(_ event: CookingEvent) {
        guard let repo = model.repository else { return }
        let snap: RecipeSnapshot
        if let rid = event.recipeId, let recipe = try? repo.fetchRecipe(id: rid)?.recipe {
            snap = .of(recipe)
        } else {
            snap = RecipeSnapshot(title: event.occasionNote ?? "Meal", ingredients: [], instructions: [])
        }
        let updated = event.markedCooked(snapshot: snap)
        try? repo.saveCookingEvent(updated, ownerId: model.currentOwnerId)
        model.refreshOutboxCount()
        load()
    }
}
