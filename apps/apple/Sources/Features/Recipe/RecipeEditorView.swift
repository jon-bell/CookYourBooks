import CookYourBooksDomain
import SwiftUI

struct RecipeEditorView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    let collectionId: String
    let existing: Recipe?

    @State private var title = ""
    @State private var servingsText = ""
    @State private var timeEstimate = ""
    @State private var description = ""
    @State private var ingredientsText = ""
    @State private var instructionsText = ""
    @State private var notes = ""
    @State private var saveError: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("Basics") {
                    TextField("Recipe Title", text: $title)
                    TextField("Servings (e.g. 4)", text: $servingsText)
                    TextField("Time Estimate (e.g. 45 min)", text: $timeEstimate)
                    TextField("Headnote / Description", text: $description, axis: .vertical)
                        .lineLimit(2...5)
                }
                Section("Ingredients (one per line)") {
                    TextEditor(text: $ingredientsText)
                        .frame(minHeight: 140)
                }
                Section("Instructions (one step per line)") {
                    TextEditor(text: $instructionsText)
                        .frame(minHeight: 160)
                }
                Section("Notes") {
                    TextEditor(text: $notes)
                        .frame(minHeight: 80)
                }
            }
            .navigationTitle(existing == nil ? "New Recipe" : "Edit Recipe")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }
                        .disabled(title.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .onAppear { populate() }
            .alert("Couldn't save", isPresented: Binding(
                get: { saveError != nil },
                set: { if !$0 { saveError = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(saveError ?? "")
            }
        }
        .frame(minWidth: 480, minHeight: 540)
    }

    private func populate() {
        guard let r = existing else { return }
        title = r.title
        servingsText = r.servings.map { Quantity.formatNumber($0.amount) } ?? ""
        timeEstimate = r.timeEstimate ?? ""
        description = r.description ?? ""
        notes = r.notes ?? ""
        ingredientsText = r.ingredients.map { ing in
            let prep = ing.preparation.map { ", \($0)" } ?? ""
            if ing.isMeasured, let qty = ing.quantity {
                return "\(qty.formatted) \(ing.name)\(prep)"
            }
            return "\(ing.name)\(prep)"
        }.joined(separator: "\n")
        instructionsText = r.instructions.map(\.text).joined(separator: "\n")
    }

    private func save() {
        guard let repo = model.repository else { return }
        let parsedIngredients = ingredientsText
            .components(separatedBy: .newlines)
            .compactMap { IngredientParser.parseLine($0) }
        let parsedInstructions = instructionsText
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .enumerated()
            .map { idx, text in Instruction(stepNumber: idx + 1, text: text) }
        let parsedServings = Double(servingsText.trimmingCharacters(in: .whitespaces))
            .flatMap { try? Servings(amount: $0) }

        let recipe = Recipe(
            id: existing?.id ?? UUID().uuidString.lowercased(),
            title: title.trimmingCharacters(in: .whitespaces),
            servings: parsedServings,
            ingredients: parsedIngredients,
            instructions: parsedInstructions,
            notes: notes.nilIfEmpty,
            parentRecipeId: existing?.parentRecipeId,
            description: description.nilIfEmpty,
            timeEstimate: timeEstimate.nilIfEmpty,
            equipment: existing?.equipment,
            bookTitle: existing?.bookTitle,
            pageNumbers: existing?.pageNumbers,
            sourceImageText: existing?.sourceImageText,
            sourceUrl: existing?.sourceUrl,
            starred: existing?.starred ?? false,
            coverImagePath: existing?.coverImagePath
        )
        do {
            try repo.saveRecipe(recipe, collectionId: collectionId)
        } catch {
            // e.g. read-only household content, or the body is still downloading.
            saveError = error.localizedDescription
            return
        }
        model.refreshOutboxCount()
        dismiss()
    }
}
