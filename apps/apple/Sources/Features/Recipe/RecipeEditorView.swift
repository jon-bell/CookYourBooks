import CookYourBooksData
import CookYourBooksDomain
import SwiftUI

/// Dual-mode recipe editor (`RecipeEditorPage.tsx` parity).
///
/// - **Structured** (default) edits every ingredient / step individually and
///   round-trips ALL fields: ids, step→ingredient refs, linked recipes,
///   temperatures, sub-instructions, simplified steps, equipment, pages,
///   source URL and the cover path.
/// - **Quick Paste** is a plain-text view; switching back (or saving from it)
///   reuses the existing ingredient / step for every unchanged line, so pasting
///   never wipes refs or links on lines you didn't touch.
struct RecipeEditorView: View {
    enum Mode: String, CaseIterable, Identifiable {
        case structured = "Structured"
        case paste = "Quick Paste"
        var id: String { rawValue }
    }

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    let collectionId: String
    let existing: Recipe?
    var onSaved: ((Recipe) -> Void)?

    @State private var mode: Mode = .structured
    @State private var fields: RecipeFields
    @State private var servingsText = ""
    @State private var servingsMaxText = ""
    @State private var servingsUnit = ""
    @State private var equipmentText = ""
    @State private var pagesText = ""
    @State private var ingredientsText = ""
    @State private var instructionsText = ""
    @State private var editingIngredient: EditableIngredient?
    @State private var editingInstruction: EditableInstruction?
    @State private var saveError: String?

    init(collectionId: String, existing: Recipe?, onSaved: ((Recipe) -> Void)? = nil) {
        self.collectionId = collectionId
        self.existing = existing
        self.onSaved = onSaved
        let base = existing ?? Recipe(title: "")
        _fields = State(initialValue: RecipeFields(base))
        _servingsText = State(initialValue: base.servings.map { Quantity.formatNumber($0.amount) } ?? "")
        _servingsMaxText = State(initialValue: base.servings?.amountMax.map { Quantity.formatNumber($0) } ?? "")
        _servingsUnit = State(initialValue: base.servings?.description ?? "")
        _equipmentText = State(initialValue: (base.equipment ?? []).joined(separator: ", "))
        _pagesText = State(initialValue: (base.pageNumbers ?? []).map(String.init).joined(separator: ", "))
    }

    var body: some View {
        NavigationStack {
            Form {
                Picker("Editor", selection: $mode) {
                    ForEach(Mode.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)

                basicsSection
                if mode == .structured {
                    structuredIngredients
                    structuredInstructions
                } else {
                    Section {
                        TextEditor(text: $ingredientsText).frame(minHeight: 160)
                    } header: {
                        Text("Ingredients (one per line)")
                    } footer: {
                        Text("e.g. \"2 cups flour, sifted\". Unchanged lines keep their links and step references.")
                    }
                    Section("Instructions (one step per line)") {
                        TextEditor(text: $instructionsText).frame(minHeight: 180)
                    }
                }
                detailsSection
                Section("Notes") {
                    TextField("Notes", text: optionalBinding(\.notes), axis: .vertical)
                        .lineLimit(3...10)
                }
            }
            .formStyle(.grouped)
            .navigationTitle(existing == nil ? "New Recipe" : "Edit Recipe")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }
                        .disabled(fields.title.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                #if os(iOS)
                if mode == .structured {
                    ToolbarItem(placement: .primaryAction) { EditButton() }
                }
                #endif
            }
            .onChange(of: mode) { old, new in
                if old == .structured && new == .paste {
                    exportToText()
                } else if old == .paste && new == .structured {
                    importFromText()
                }
            }
            .sheet(item: $editingIngredient) { item in
                IngredientEditorSheet(
                    ingredient: item.ingredient,
                    hostRecipeId: fields.id,
                    isNew: item.isNew
                ) { updated in
                    if let i = fields.ingredients.firstIndex(where: { $0.id == updated.id }) {
                        fields.ingredients[i] = updated
                    } else {
                        fields.ingredients.append(updated)
                    }
                }
            }
            .sheet(item: $editingInstruction) { item in
                InstructionEditorSheet(
                    instruction: item.instruction,
                    ingredients: fields.ingredients,
                    isNew: item.isNew
                ) { updated in
                    if let i = fields.instructions.firstIndex(where: { $0.id == updated.id }) {
                        fields.instructions[i] = updated
                    } else {
                        fields.instructions.append(updated)
                    }
                }
            }
            .alert("Couldn't save", isPresented: Binding(
                get: { saveError != nil },
                set: { if !$0 { saveError = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(saveError ?? "")
            }
        }
        .frame(minWidth: 540, minHeight: 640)
    }

    // MARK: Sections

    private var basicsSection: some View {
        Section("Basics") {
            TextField("Recipe Title", text: $fields.title)
            HStack {
                TextField("Servings", text: $servingsText)
                    #if os(iOS)
                    .keyboardType(.decimalPad)
                    #endif
                Text("–").foregroundStyle(.secondary)
                TextField("Max (optional)", text: $servingsMaxText)
                    #if os(iOS)
                    .keyboardType(.decimalPad)
                    #endif
                TextField("Unit (e.g. cookies)", text: $servingsUnit)
            }
            TextField("Time Estimate (e.g. 45 min)", text: optionalBinding(\.timeEstimate))
            TextField("Headnote / Description", text: optionalBinding(\.description), axis: .vertical)
                .lineLimit(2...6)
        }
    }

    private var structuredIngredients: some View {
        Section {
            ForEach(fields.ingredients) { ing in
                Button {
                    editingIngredient = EditableIngredient(ingredient: ing, isNew: false)
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(RecipeIngredientText.line(ing)).foregroundStyle(.primary)
                            if let linked = ing.linkedRecipeId {
                                Label(linkedTitle(linked), systemImage: "link")
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                            }
                            if let notes = ing.notes, !notes.isEmpty {
                                Text(notes).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .contextMenu {
                    Button("Move Up") { moveIngredient(ing.id, by: -1) }
                    Button("Move Down") { moveIngredient(ing.id, by: 1) }
                    Button("Delete", role: .destructive) { deleteIngredient(ing.id) }
                }
            }
            .onMove { fields.ingredients.move(fromOffsets: $0, toOffset: $1) }
            .onDelete { offsets in
                for id in offsets.map({ fields.ingredients[$0].id }) { deleteIngredient(id) }
            }
            Button {
                editingIngredient = EditableIngredient(ingredient: .vague(name: ""), isNew: true)
            } label: {
                Label("Add Ingredient", systemImage: "plus.circle")
            }
        } header: {
            Text("Ingredients (\(fields.ingredients.count))")
        }
    }

    private var structuredInstructions: some View {
        Section {
            ForEach(Array(fields.instructions.enumerated()), id: \.element.id) { idx, step in
                Button {
                    editingInstruction = EditableInstruction(instruction: step, isNew: false)
                } label: {
                    HStack(alignment: .top) {
                        Text("\(idx + 1).").bold().foregroundStyle(.orange)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(step.text).foregroundStyle(.primary).lineLimit(4)
                            HStack(spacing: 8) {
                                if let t = step.temperature { badge(t.formatted, "thermometer.medium") }
                                if !step.ingredientRefs.isEmpty { badge("\(step.ingredientRefs.count) ingredients", "link") }
                                if let subs = step.subInstructions, !subs.isEmpty { badge("\(subs.count) sub-steps", "list.bullet.indent") }
                                if let s = step.simplifiedSteps, !s.isEmpty { badge("simplified", "sparkles") }
                            }
                        }
                        Spacer()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .contextMenu {
                    Button("Move Up") { moveInstruction(step.id, by: -1) }
                    Button("Move Down") { moveInstruction(step.id, by: 1) }
                    Button("Delete", role: .destructive) { fields.instructions.removeAll { $0.id == step.id } }
                }
            }
            .onMove { fields.instructions.move(fromOffsets: $0, toOffset: $1) }
            .onDelete { fields.instructions.remove(atOffsets: $0) }
            Button {
                editingInstruction = EditableInstruction(
                    instruction: Instruction(stepNumber: fields.instructions.count + 1, text: ""),
                    isNew: true
                )
            } label: {
                Label("Add Step", systemImage: "plus.circle")
            }
        } header: {
            Text("Instructions (\(fields.instructions.count))")
        }
    }

    private var detailsSection: some View {
        Section {
            TextField("Equipment (comma separated)", text: $equipmentText)
            TextField("Book title", text: optionalBinding(\.bookTitle))
            TextField("Page numbers (e.g. 112, 113)", text: $pagesText)
            TextField("Source URL", text: optionalBinding(\.sourceUrl))
                #if os(iOS)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                #endif
                .autocorrectionDisabled()
        } header: {
            Text("Details")
        } footer: {
            if fields.coverImagePath != nil {
                Text("The recipe's cover photo is kept. Change it from the recipe page.")
            }
        }
    }

    private func badge(_ text: String, _ symbol: String) -> some View {
        Label(text, systemImage: symbol)
            .font(.caption2)
            .foregroundStyle(.secondary)
    }

    private func optionalBinding(_ keyPath: WritableKeyPath<RecipeFields, String?> & Sendable) -> Binding<String> {
        Binding(
            get: { fields[keyPath: keyPath] ?? "" },
            set: { fields[keyPath: keyPath] = $0.isEmpty ? nil : $0 }
        )
    }

    private func linkedTitle(_ id: String) -> String {
        (try? model.repository?.fetchRecipeRecord(id: id))?.title ?? "Linked recipe"
    }

    // MARK: Mutations

    private func deleteIngredient(_ id: String) {
        fields.ingredients.removeAll { $0.id == id }
        fields.instructions = fields.instructions.map { step in
            guard step.ingredientRefs.contains(where: { $0.ingredientId == id }) else { return step }
            return Instruction(
                id: step.id,
                stepNumber: step.stepNumber,
                text: step.text,
                ingredientRefs: step.ingredientRefs.filter { $0.ingredientId != id },
                temperature: step.temperature,
                subInstructions: step.subInstructions,
                simplifiedSteps: step.simplifiedSteps,
                notes: step.notes
            )
        }
    }

    private func moveIngredient(_ id: String, by delta: Int) {
        guard let i = fields.ingredients.firstIndex(where: { $0.id == id }) else { return }
        let j = i + delta
        guard fields.ingredients.indices.contains(j) else { return }
        fields.ingredients.swapAt(i, j)
    }

    private func moveInstruction(_ id: String, by delta: Int) {
        guard let i = fields.instructions.firstIndex(where: { $0.id == id }) else { return }
        let j = i + delta
        guard fields.instructions.indices.contains(j) else { return }
        fields.instructions.swapAt(i, j)
    }

    // MARK: Paste <-> structured

    private func exportToText() {
        ingredientsText = fields.ingredients.map(RecipeIngredientText.line).joined(separator: "\n")
        instructionsText = fields.instructions.map(\.text).joined(separator: "\n")
    }

    /// Rebuilds the structured lists from the text, reusing the existing item
    /// for every line that is unchanged (so ids, refs, links survive).
    private func importFromText() {
        var unusedIngredients = fields.ingredients
        var newIngredients: [Ingredient] = []
        for raw in ingredientsText.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            if let i = unusedIngredients.firstIndex(where: { RecipeIngredientText.line($0) == line }) {
                newIngredients.append(unusedIngredients.remove(at: i))
            } else if let parsed = IngredientParser.parseLine(line) {
                newIngredients.append(parsed)
            }
        }
        let keptIds = Set(newIngredients.map(\.id))

        var unusedSteps = fields.instructions
        var newSteps: [Instruction] = []
        for raw in instructionsText.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            if let i = unusedSteps.firstIndex(where: { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) == line }) {
                newSteps.append(unusedSteps.remove(at: i))
            } else {
                newSteps.append(Instruction(stepNumber: newSteps.count + 1, text: line))
            }
        }
        fields.ingredients = newIngredients
        fields.instructions = newSteps.map { step in
            Instruction(
                id: step.id,
                stepNumber: step.stepNumber,
                text: step.text,
                ingredientRefs: step.ingredientRefs.filter { keptIds.contains($0.ingredientId) },
                temperature: step.temperature,
                subInstructions: step.subInstructions,
                simplifiedSteps: step.simplifiedSteps,
                notes: step.notes
            )
        }
    }

    // MARK: Save

    private func save() {
        guard let repo = model.repository else { return }
        if mode == .paste { importFromText() }

        let amount = Double(servingsText.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: "."))
        let maxAmount = Double(servingsMaxText.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: "."))
        if let amount {
            do {
                fields.servings = try Servings(
                    amount: amount,
                    description: servingsUnit.trimmedNonEmpty,
                    amountMax: maxAmount.flatMap { $0 > amount ? $0 : nil }
                )
            } catch {
                saveError = error.localizedDescription
                return
            }
        } else {
            fields.servings = nil
        }

        let equipment = equipmentText.split(separator: ",").compactMap { String($0).trimmedNonEmpty }
        fields.equipment = equipment.isEmpty ? nil : equipment
        let pages = pagesText.split(whereSeparator: { $0 == "," || $0 == " " }).compactMap { Int($0) }
        fields.pageNumbers = pages.isEmpty ? nil : pages
        fields.title = fields.title.trimmingCharacters(in: .whitespacesAndNewlines)
        fields.sourceUrl = fields.sourceUrl?.trimmedNonEmpty
        fields.timeEstimate = fields.timeEstimate?.trimmedNonEmpty
        fields.description = fields.description?.trimmedNonEmpty
        fields.notes = fields.notes?.trimmedNonEmpty

        // Renumber steps and drop refs to ingredients that no longer exist.
        let ingredientIds = Set(fields.ingredients.map(\.id))
        fields.ingredients = fields.ingredients.filter { !$0.name.trimmingCharacters(in: .whitespaces).isEmpty }
        fields.instructions = fields.instructions
            .filter { !$0.text.trimmingCharacters(in: .whitespaces).isEmpty }
            .enumerated()
            .map { idx, step in
                Instruction(
                    id: step.id,
                    stepNumber: idx + 1,
                    text: step.text,
                    ingredientRefs: step.ingredientRefs.filter { ingredientIds.contains($0.ingredientId) },
                    temperature: step.temperature,
                    subInstructions: step.subInstructions,
                    simplifiedSteps: step.simplifiedSteps,
                    notes: step.notes
                )
            }

        let recipe = fields.recipe
        do {
            try repo.saveRecipe(recipe, collectionId: collectionId)
        } catch {
            // e.g. read-only household content, or the body is still downloading.
            saveError = error.localizedDescription
            return
        }
        model.refreshOutboxCount()
        onSaved?(recipe)
        dismiss()
    }
}

private struct EditableIngredient: Identifiable {
    let ingredient: Ingredient
    let isNew: Bool
    var id: String { ingredient.id }
}

private struct EditableInstruction: Identifiable {
    let instruction: Instruction
    let isNew: Bool
    var id: String { instruction.id }
}

// MARK: - Ingredient editor

private struct IngredientEditorSheet: View {
    enum QuantityKind: String, CaseIterable, Identifiable {
        case exact = "Amount"
        case fraction = "Fraction"
        case range = "Range"
        var id: String { rawValue }
    }

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    let original: Ingredient
    let hostRecipeId: String
    let isNew: Bool
    let onSave: (Ingredient) -> Void

    @State private var isMeasured: Bool
    @State private var name: String
    @State private var preparation: String
    @State private var notes: String
    @State private var vagueDescription: String
    @State private var quantityKind: QuantityKind
    @State private var amount: String
    @State private var whole: String
    @State private var numerator: String
    @State private var denominator: String
    @State private var minText: String
    @State private var maxText: String
    @State private var unit: String
    @State private var linkedRecipeId: String?
    @State private var linkSource: LinkSource?
    @State private var showingLinkPicker = false
    @State private var error: String?

    init(ingredient: Ingredient, hostRecipeId: String, isNew: Bool, onSave: @escaping (Ingredient) -> Void) {
        self.original = ingredient
        self.hostRecipeId = hostRecipeId
        self.isNew = isNew
        self.onSave = onSave
        _isMeasured = State(initialValue: ingredient.isMeasured || isNew)
        _name = State(initialValue: ingredient.name)
        _preparation = State(initialValue: ingredient.preparation ?? "")
        _notes = State(initialValue: ingredient.notes ?? "")
        _vagueDescription = State(initialValue: ingredient.description ?? "")
        _linkedRecipeId = State(initialValue: ingredient.linkedRecipeId)
        _linkSource = State(initialValue: ingredient.linkSource)
        var kind = QuantityKind.exact
        var amount = "", whole = "", num = "", den = "", lo = "", hi = "", unit = ""
        switch ingredient.quantity {
        case .exact(let a, let u)?:
            amount = Quantity.formatNumber(a)
            unit = u
        case .fractional(let w, let n, let d, let u)?:
            kind = .fraction
            whole = w > 0 ? String(w) : ""
            num = String(n)
            den = String(d)
            unit = u
        case .range(let mn, let mx, let u)?:
            kind = .range
            lo = Quantity.formatNumber(mn)
            hi = Quantity.formatNumber(mx)
            unit = u
        case nil:
            break
        }
        _quantityKind = State(initialValue: kind)
        _amount = State(initialValue: amount)
        _whole = State(initialValue: whole)
        _numerator = State(initialValue: num)
        _denominator = State(initialValue: den)
        _minText = State(initialValue: lo)
        _maxText = State(initialValue: hi)
        _unit = State(initialValue: unit)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name (e.g. all-purpose flour)", text: $name)
                    Toggle("Measured quantity", isOn: $isMeasured)
                }
                if isMeasured {
                    Section("Quantity") {
                        Picker("Kind", selection: $quantityKind) {
                            ForEach(QuantityKind.allCases) { Text($0.rawValue).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        switch quantityKind {
                        case .exact:
                            numberField("Amount (e.g. 1.5)", $amount)
                        case .fraction:
                            HStack {
                                numberField("Whole", $whole)
                                numberField("Numerator", $numerator)
                                Text("/")
                                numberField("Denominator", $denominator)
                            }
                        case .range:
                            HStack {
                                numberField("Min", $minText)
                                Text("–")
                                numberField("Max", $maxText)
                            }
                        }
                        HStack {
                            TextField("Unit (e.g. cup, g, clove)", text: $unit)
                            Menu {
                                ForEach(Units.all, id: \.name) { u in
                                    Button(u.name) { unit = u.name }
                                }
                            } label: {
                                Image(systemName: "list.bullet")
                            }
                            .fixedSize()
                        }
                    }
                } else {
                    Section("Amount") {
                        TextField("Description (e.g. to taste, for greasing)", text: $vagueDescription)
                    }
                }
                Section("Details") {
                    TextField("Preparation (e.g. finely chopped)", text: $preparation)
                    TextField("Notes", text: $notes, axis: .vertical)
                }
                Section {
                    if let linkedRecipeId {
                        HStack {
                            Label(
                                (try? model.repository?.fetchRecipeRecord(id: linkedRecipeId))?.title ?? "Linked recipe",
                                systemImage: "link"
                            )
                            Spacer()
                            Button("Remove", role: .destructive) {
                                self.linkedRecipeId = nil
                                linkSource = .dismissed
                            }
                        }
                    }
                    Button(linkedRecipeId == nil ? "Link to a Recipe…" : "Change Linked Recipe…") {
                        showingLinkPicker = true
                    }
                } header: {
                    Text("Linked Recipe")
                } footer: {
                    Text("Link a component recipe (e.g. \"pie crust\") so it opens from this ingredient.")
                }
            }
            .formStyle(.grouped)
            .navigationTitle(isNew ? "Add Ingredient" : "Edit Ingredient")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { commit() }
                        .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .sheet(isPresented: $showingLinkPicker) {
                RecipeLinkPickerSheet(title: "Link Recipe", excludeRecipeIds: [hostRecipeId]) { picked in
                    linkedRecipeId = picked.id
                    linkSource = .manual
                }
            }
            .alert("Check the quantity", isPresented: Binding(
                get: { error != nil },
                set: { if !$0 { error = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(error ?? "")
            }
        }
        .frame(minWidth: 440, minHeight: 520)
    }

    private func numberField(_ title: String, _ text: Binding<String>) -> some View {
        TextField(title, text: text)
            #if os(iOS)
            .keyboardType(.decimalPad)
            #endif
    }

    private func num(_ s: String) -> Double? {
        Double(s.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: "."))
    }

    private func commit() {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let u = unit.trimmingCharacters(in: .whitespacesAndNewlines)
        var result: Ingredient
        if isMeasured {
            let q: Quantity
            do {
                switch quantityKind {
                case .exact:
                    guard let a = num(amount) else { throw EditorError("Enter an amount.") }
                    q = try .makeExact(a, unit: u)
                case .fraction:
                    guard let n = Int(numerator), let d = Int(denominator) else {
                        throw EditorError("Enter a numerator and denominator.")
                    }
                    q = try .makeFractional(whole: Int(whole) ?? 0, numerator: n, denominator: d, unit: u)
                case .range:
                    guard let lo = num(minText), let hi = num(maxText) else { throw EditorError("Enter both ends of the range.") }
                    q = try .makeRange(min: lo, max: hi, unit: u)
                }
            } catch {
                self.error = error.localizedDescription
                return
            }
            result = .measured(
                id: original.id,
                name: trimmedName,
                quantity: q,
                preparation: preparation.trimmedNonEmpty,
                notes: notes.trimmedNonEmpty,
                linkedRecipeId: linkedRecipeId,
                linkSource: linkSource
            )
        } else {
            result = .vague(
                id: original.id,
                name: trimmedName,
                preparation: preparation.trimmedNonEmpty,
                notes: notes.trimmedNonEmpty,
                description: vagueDescription.trimmedNonEmpty,
                linkedRecipeId: linkedRecipeId,
                linkSource: linkSource
            )
        }
        onSave(result)
        dismiss()
    }
}

private struct EditorError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

// MARK: - Instruction editor

private struct InstructionEditorSheet: View {
    @Environment(\.dismiss) private var dismiss

    let original: Instruction
    let ingredients: [Ingredient]
    let isNew: Bool
    let onSave: (Instruction) -> Void

    @State private var text: String
    @State private var hasTemperature: Bool
    @State private var temperatureValue: String
    @State private var temperatureUnit: TemperatureUnit
    @State private var subInstructions: [String]
    @State private var notes: String
    @State private var refIds: Set<String>
    @State private var simplifiedSteps: [SimplifiedStep]?

    init(instruction: Instruction, ingredients: [Ingredient], isNew: Bool, onSave: @escaping (Instruction) -> Void) {
        self.original = instruction
        self.ingredients = ingredients
        self.isNew = isNew
        self.onSave = onSave
        _text = State(initialValue: instruction.text)
        _hasTemperature = State(initialValue: instruction.temperature != nil)
        _temperatureValue = State(initialValue: instruction.temperature.map { Quantity.formatNumber($0.value) } ?? "350")
        _temperatureUnit = State(initialValue: instruction.temperature?.unit ?? .fahrenheit)
        _subInstructions = State(initialValue: instruction.subInstructions ?? [])
        _notes = State(initialValue: instruction.notes ?? "")
        _refIds = State(initialValue: Set(instruction.ingredientRefs.map(\.ingredientId)))
        _simplifiedSteps = State(initialValue: instruction.simplifiedSteps)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Step") {
                    TextField("What to do", text: $text, axis: .vertical)
                        .lineLimit(3...10)
                }
                Section("Temperature") {
                    Toggle("Oven / stovetop temperature", isOn: $hasTemperature)
                    if hasTemperature {
                        HStack {
                            TextField("Value", text: $temperatureValue)
                                #if os(iOS)
                                .keyboardType(.numberPad)
                                #endif
                            Picker("Unit", selection: $temperatureUnit) {
                                Text("°F").tag(TemperatureUnit.fahrenheit)
                                Text("°C").tag(TemperatureUnit.celsius)
                            }
                            .pickerStyle(.segmented)
                            .frame(maxWidth: 140)
                        }
                    }
                }
                Section("Sub-steps") {
                    ForEach(subInstructions.indices, id: \.self) { i in
                        HStack {
                            TextField("Sub-step", text: Binding(
                                get: { subInstructions.indices.contains(i) ? subInstructions[i] : "" },
                                set: { if subInstructions.indices.contains(i) { subInstructions[i] = $0 } }
                            ))
                            Button(role: .destructive) {
                                subInstructions.remove(at: i)
                            } label: {
                                Image(systemName: "minus.circle")
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                    Button {
                        subInstructions.append("")
                    } label: {
                        Label("Add Sub-step", systemImage: "plus")
                    }
                }
                if !ingredients.isEmpty {
                    Section {
                        ForEach(ingredients) { ing in
                            Toggle(RecipeIngredientText.line(ing), isOn: Binding(
                                get: { refIds.contains(ing.id) },
                                set: { on in
                                    if on { refIds.insert(ing.id) } else { refIds.remove(ing.id) }
                                }
                            ))
                        }
                    } header: {
                        Text("Ingredients used in this step")
                    } footer: {
                        Text("Cook Mode shows these beside the step.")
                    }
                }
                if let simplified = simplifiedSteps, !simplified.isEmpty {
                    Section {
                        ForEach(Array(simplified.enumerated()), id: \.offset) { _, s in
                            Text("→ \(s.text)").font(.callout)
                        }
                        Button("Clear Simplified Steps", role: .destructive) { simplifiedSteps = nil }
                    } header: {
                        Text("Simplified steps (AI)")
                    } footer: {
                        Text("If you rewrite this step, clear these and run Simplify Steps again.")
                    }
                }
                Section("Notes") {
                    TextField("Notes", text: $notes, axis: .vertical)
                }
            }
            .formStyle(.grouped)
            .navigationTitle(isNew ? "Add Step" : "Edit Step \(original.stepNumber)")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { commit() }
                        .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .frame(minWidth: 460, minHeight: 560)
    }

    private func commit() {
        let temperature: Temperature? = hasTemperature
            ? Double(temperatureValue.trimmingCharacters(in: .whitespaces)).map { Temperature(value: $0, unit: temperatureUnit) }
            : nil
        // Keep existing refs (with their per-step quantities) in ingredient order.
        let existingRefs = Dictionary(original.ingredientRefs.map { ($0.ingredientId, $0) }, uniquingKeysWith: { a, _ in a })
        let refs = ingredients.filter { refIds.contains($0.id) }.map { ing in
            existingRefs[ing.id] ?? IngredientRef(ingredientId: ing.id)
        }
        let subs = subInstructions.compactMap(\.trimmedNonEmpty)
        onSave(Instruction(
            id: original.id,
            stepNumber: original.stepNumber,
            text: text.trimmingCharacters(in: .whitespacesAndNewlines),
            ingredientRefs: refs,
            temperature: temperature,
            subInstructions: subs.isEmpty ? nil : subs,
            simplifiedSteps: simplifiedSteps,
            notes: notes.trimmedNonEmpty
        ))
        dismiss()
    }
}
