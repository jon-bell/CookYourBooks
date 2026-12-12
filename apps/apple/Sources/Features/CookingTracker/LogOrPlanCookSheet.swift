import CookYourBooksData
import CookYourBooksDomain
import CookYourBooksSync
import PhotosUI
import SwiftUI

extension RecipeAdjustment {
    /// One-line human summary ("Swapped butter → olive oil").
    var summary: String {
        switch self {
        case .ingredientSwap(_, let from, let to, _): "Swapped \(from) → \(to)"
        case .ingredientOmit(_, let from, _): "Left out \(from)"
        case .ingredientAdd(let to, _): "Added \(to)"
        case .instructionSwap(_, let n, _, let to, _): "Step \(n): \(to)"
        case .instructionSkip(_, let n, _, _): "Skipped step \(n)"
        }
    }

    var note: String? {
        switch self {
        case .ingredientSwap(_, _, _, let n), .ingredientOmit(_, _, let n), .ingredientAdd(_, let n),
             .instructionSwap(_, _, _, _, let n), .instructionSkip(_, _, _, let n):
            n
        }
    }

    var symbol: String {
        switch self {
        case .ingredientSwap, .instructionSwap: "arrow.left.arrow.right"
        case .ingredientOmit, .instructionSkip: "minus.circle"
        case .ingredientAdd: "plus.circle"
        }
    }
}

/// Signed-URL thumbnail for a `cooking-photos` path.
struct CookingPhotoThumb: View {
    @Environment(AppModel.self) private var model
    let path: String
    var size: CGFloat = 72

    @State private var url: URL?

    var body: some View {
        Group {
            if let url {
                AsyncImage(url: url) { img in
                    img.resizable().scaledToFill()
                } placeholder: {
                    Color.secondary.opacity(0.1)
                }
            } else {
                Color.secondary.opacity(0.1)
                    .overlay(Image(systemName: "photo").foregroundStyle(.secondary))
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .task(id: path) {
            guard model.isOnlineAccount else { return }
            url = try? await model.supabaseClient.cookingPhotoURL(path: path)
        }
    }
}

/// Log a cook (with snapshot, adjustments, photo) or plan a meal — or edit an
/// existing cooking event. Mirrors the web `LogCookDialog` + planner.
struct LogOrPlanCookSheet: View {
    enum Mode: String, CaseIterable, Identifiable {
        case log
        case plan
        var id: String { rawValue }
        var title: String { self == .log ? "Log a Cook" : "Plan a Meal" }
    }

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    let existing: CookingEvent?
    let onSaved: (() -> Void)?

    @State private var mode: Mode
    @State private var recipeId: String?
    @State private var recipe: Recipe?
    @State private var recipeTitle: String?
    @State private var date: Date
    @State private var mealSlot: MealSlot?
    @State private var category: OccasionCategory?
    @State private var occasionNote: String
    @State private var notes: String
    @State private var adjustments: [RecipeAdjustment]
    @State private var photoPaths: [String]
    @State private var photoItem: PhotosPickerItem?
    @State private var newPhotoData: Data?
    @State private var showingRecipePicker = false
    @State private var adjustmentKind: AdjustmentKind?
    @State private var isSaving = false
    @State private var errorMessage: String?

    init(
        mode: Mode,
        recipeId: String? = nil,
        date: Date = Date(),
        mealSlot: MealSlot? = nil,
        existing: CookingEvent? = nil,
        onSaved: (() -> Void)? = nil
    ) {
        self.existing = existing
        self.onSaved = onSaved
        _mode = State(initialValue: mode)
        _recipeId = State(initialValue: existing?.recipeId ?? recipeId)
        _recipeTitle = State(initialValue: existing?.recipeSnapshot?.title)
        _date = State(initialValue: existing.flatMap { CookingDay.date($0.eventDate) } ?? date)
        _mealSlot = State(initialValue: existing?.mealSlot ?? mealSlot)
        _category = State(initialValue: existing?.occasionCategory)
        _occasionNote = State(initialValue: existing?.occasionNote ?? "")
        _notes = State(initialValue: existing?.notes ?? "")
        _adjustments = State(initialValue: existing?.adjustments ?? [])
        _photoPaths = State(initialValue: existing?.photoPaths ?? [])
    }

    private var isReadOnly: Bool { existing?.sharedWithHouseholdId != nil }

    private var navTitle: String {
        if isReadOnly { return "Cooking Event" }
        if existing != nil { return existing?.status == .planned && mode == .log ? "Mark as Cooked" : "Edit \(mode == .log ? "Cook" : "Plan")" }
        return mode.title
    }

    var body: some View {
        NavigationStack {
            Form {
                if existing == nil {
                    Picker("Type", selection: $mode) {
                        ForEach(Mode.allCases) { m in Text(m.title).tag(m) }
                    }
                    .pickerStyle(.segmented)
                }
                if isReadOnly {
                    Label("Shared by a household member — read-only", systemImage: "person.2.fill")
                        .foregroundStyle(.secondary)
                }

                Section("Recipe") {
                    Button {
                        showingRecipePicker = true
                    } label: {
                        HStack {
                            Text(recipe?.title ?? recipeTitle ?? "Choose a recipe…")
                                .foregroundStyle(recipeId == nil ? .secondary : .primary)
                            Spacer()
                            Image(systemName: "chevron.right").foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(isReadOnly)
                }

                Section("When") {
                    DatePicker(mode == .log ? "Cooked on" : "Date", selection: $date, displayedComponents: .date)
                    Picker("Meal", selection: $mealSlot) {
                        Text("Any").tag(MealSlot?.none)
                        ForEach(MealSlot.allCases, id: \.self) { slot in
                            Label(slot.label, systemImage: slot.symbol).tag(MealSlot?.some(slot))
                        }
                    }
                    Picker("Occasion", selection: $category) {
                        Text("None").tag(OccasionCategory?.none)
                        ForEach(OccasionCategory.allCases, id: \.self) { c in
                            Text(c.label).tag(OccasionCategory?.some(c))
                        }
                    }
                    TextField("Occasion note (e.g. Sam's birthday)", text: $occasionNote)
                }

                Section(mode == .log ? "How did it go?" : "Notes") {
                    TextField(mode == .log ? "Cook notes" : "Notes", text: $notes, axis: .vertical)
                        .lineLimit(3...8)
                }

                if mode == .log {
                    adjustmentsSection
                    photosSection
                }
            }
            .formStyle(.grouped)
            .disabled(isReadOnly || isSaving)
            .navigationTitle(navTitle)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(isReadOnly ? "Close" : "Cancel") { dismiss() }
                }
                if !isReadOnly {
                    ToolbarItem(placement: .confirmationAction) {
                        if isSaving {
                            ProgressView()
                        } else {
                            Button("Save") { Task { await save() } }
                                .disabled(recipeId == nil)
                        }
                    }
                }
            }
            .sheet(isPresented: $showingRecipePicker) {
                RecipeLinkPickerSheet(title: "Choose Recipe") { picked in
                    recipeId = picked.id
                    recipeTitle = picked.title
                    loadRecipe()
                }
            }
            .sheet(item: $adjustmentKind) { kind in
                AdjustmentEditorSheet(kind: kind, recipe: recipe) { adjustments.append($0) }
            }
            .onChange(of: photoItem) { _, item in
                guard let item else { return }
                Task {
                    if let data = try? await item.loadTransferable(type: Data.self) {
                        newPhotoData = RecipeImageEncoding.jpeg(from: data, maxPixelSize: RecipeImageEncoding.photoMaxEdge)
                    }
                }
            }
            .alert("Couldn't save", isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(errorMessage ?? "")
            }
            .task { loadRecipe() }
        }
        .frame(minWidth: 460, minHeight: 560)
    }

    private var adjustmentsSection: some View {
        Section {
            ForEach(Array(adjustments.enumerated()), id: \.offset) { _, adj in
                VStack(alignment: .leading, spacing: 2) {
                    Label(adj.summary, systemImage: adj.symbol)
                    if let note = adj.note, !note.isEmpty {
                        Text(note).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .onDelete { adjustments.remove(atOffsets: $0) }
            Menu {
                ForEach(AdjustmentKind.allCases) { kind in
                    Button(kind.title) { adjustmentKind = kind }
                        .disabled(kind.needsRecipe && recipe == nil)
                }
            } label: {
                Label("Add Adjustment", systemImage: "plus")
            }
        } header: {
            Text("Adjustments")
        } footer: {
            Text("Record swaps, omissions and changed steps so next time you remember what you did.")
        }
    }

    private var photosSection: some View {
        Section("Photo") {
            if !photoPaths.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack {
                        ForEach(photoPaths, id: \.self) { path in
                            CookingPhotoThumb(path: path)
                                .contextMenu {
                                    Button("Remove", role: .destructive) { photoPaths.removeAll { $0 == path } }
                                }
                        }
                    }
                }
            }
            if let newPhotoData {
                HStack {
                    Image(systemName: "photo.badge.checkmark").foregroundStyle(.green)
                    Text("New photo ready (\(ByteCountFormatter.string(fromByteCount: Int64(newPhotoData.count), countStyle: .file)))")
                    Spacer()
                    Button("Remove") {
                        self.newPhotoData = nil
                        photoItem = nil
                    }
                }
            }
            PhotosPicker(selection: $photoItem, matching: .images) {
                Label(newPhotoData == nil ? "Add a Photo" : "Choose a Different Photo", systemImage: "camera")
            }
            .disabled(!model.isOnlineAccount)
            if !model.isOnlineAccount {
                Text("Sign in to attach photos.").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func loadRecipe() {
        guard let recipeId, let repo = model.repository else {
            recipe = nil
            return
        }
        recipe = try? repo.fetchRecipe(id: recipeId)?.recipe
    }

    private func save() async {
        guard let repo = model.repository, let recipeId else { return }
        isSaving = true
        defer { isSaving = false }
        let eventId = existing?.id ?? UUID().uuidString.lowercased()
        var paths = photoPaths
        if let newPhotoData {
            do {
                paths.append(try await model.supabaseClient.uploadCookingPhoto(eventId: eventId, jpegData: newPhotoData))
            } catch {
                errorMessage = "Photo upload failed: \(error.localizedDescription)"
                return
            }
        }

        let snapshot: RecipeSnapshot?
        if mode == .log {
            snapshot = recipe.map(RecipeSnapshot.of) ?? existing?.recipeSnapshot
                ?? RecipeSnapshot(title: recipeTitle ?? "Meal", ingredients: [], instructions: [])
        } else {
            snapshot = existing?.recipeSnapshot
        }
        let event = CookingEvent(
            id: eventId,
            ownerId: model.currentOwnerId,
            recipeId: recipeId,
            status: mode == .log ? .cooked : .planned,
            eventDate: CookingDay.iso(date),
            occasionCategory: category,
            mealSlot: mealSlot,
            occasionNote: occasionNote.trimmedNonEmpty,
            notes: notes.trimmedNonEmpty,
            adjustments: mode == .log ? adjustments : [],
            photoPaths: mode == .log ? paths : [],
            recipeSnapshot: snapshot
        )
        do {
            try repo.saveCookingEvent(event, ownerId: model.currentOwnerId)
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        model.refreshOutboxCount()
        onSaved?()
        dismiss()
    }
}

// MARK: - Adjustments

enum AdjustmentKind: String, CaseIterable, Identifiable {
    case swapIngredient, omitIngredient, addIngredient, changeStep, skipStep

    var id: String { rawValue }

    var title: String {
        switch self {
        case .swapIngredient: "Swap an Ingredient"
        case .omitIngredient: "Leave Out an Ingredient"
        case .addIngredient: "Add an Ingredient"
        case .changeStep: "Change a Step"
        case .skipStep: "Skip a Step"
        }
    }

    var needsRecipe: Bool { self != .addIngredient }
    var usesIngredient: Bool { self == .swapIngredient || self == .omitIngredient }
    var usesStep: Bool { self == .changeStep || self == .skipStep }
    var needsText: Bool { self == .swapIngredient || self == .addIngredient || self == .changeStep }
}

private struct AdjustmentEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    let kind: AdjustmentKind
    let recipe: Recipe?
    let onAdd: (RecipeAdjustment) -> Void

    @State private var ingredientId: String?
    @State private var instructionId: String?
    @State private var text = ""
    @State private var note = ""

    var body: some View {
        NavigationStack {
            Form {
                if kind.usesIngredient, let recipe {
                    Picker("Ingredient", selection: $ingredientId) {
                        Text("Choose…").tag(String?.none)
                        ForEach(recipe.ingredients) { ing in
                            Text(RecipeIngredientText.line(ing)).tag(String?.some(ing.id))
                        }
                    }
                }
                if kind.usesStep, let recipe {
                    Picker("Step", selection: $instructionId) {
                        Text("Choose…").tag(String?.none)
                        ForEach(recipe.instructions) { step in
                            Text("\(step.stepNumber). \(step.text)").lineLimit(2).tag(String?.some(step.id))
                        }
                    }
                }
                if kind.needsText {
                    TextField(placeholder, text: $text, axis: .vertical)
                }
                TextField("Note (optional)", text: $note)
            }
            .formStyle(.grouped)
            .navigationTitle(kind.title)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") {
                        if let adj = build() {
                            onAdd(adj)
                            dismiss()
                        }
                    }
                    .disabled(build() == nil)
                }
            }
        }
        .frame(minWidth: 420, minHeight: 320)
    }

    private var placeholder: String {
        switch kind {
        case .swapIngredient: "Used instead (e.g. olive oil)"
        case .addIngredient: "What you added (e.g. 1 tsp chili flakes)"
        default: "What you did instead"
        }
    }

    private func build() -> RecipeAdjustment? {
        let n = note.trimmedNonEmpty
        let t = text.trimmedNonEmpty
        let ing = recipe?.ingredients.first { $0.id == ingredientId }
        let step = recipe?.instructions.first { $0.id == instructionId }
        switch kind {
        case .swapIngredient:
            guard let ing, let t else { return nil }
            return .ingredientSwap(ingredientId: ing.id, fromName: ing.name, toText: t, note: n)
        case .omitIngredient:
            guard let ing else { return nil }
            return .ingredientOmit(ingredientId: ing.id, fromName: ing.name, note: n)
        case .addIngredient:
            guard let t else { return nil }
            return .ingredientAdd(toText: t, note: n)
        case .changeStep:
            guard let step, let t else { return nil }
            return .instructionSwap(instructionId: step.id, stepNumber: step.stepNumber, fromText: step.text, toText: t, note: n)
        case .skipStep:
            guard let step else { return nil }
            return .instructionSkip(instructionId: step.id, stepNumber: step.stepNumber, fromText: step.text, note: n)
        }
    }
}
