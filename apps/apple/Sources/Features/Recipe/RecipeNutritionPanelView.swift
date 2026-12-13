import CookYourBooksData
import CookYourBooksDomain
import CookYourBooksSync
import SwiftUI

/// Collapsible per-recipe nutrition (`RecipeNutritionPanel.tsx` parity).
///
/// Resolution mirrors `useRecipeNutrition`: persisted mapping (user, then
/// platform default) → cached fact → provisional auto-match via the `nutrition`
/// Edge Function. Grams come from house + global gram densities, the food's
/// portions, then mass / water-equivalent. Tap a row to override its match.
struct RecipeNutritionPanelView: View {
    @Environment(AppModel.self) private var model

    /// The unscaled recipe.
    let recipe: Recipe
    /// Current detail-page scale (whole-recipe totals follow it; per-serving doesn't change).
    let scaleFactor: Double

    @State private var isExpanded = false
    @State private var result: RecipeNutritionResult?
    @State private var loadedKey: LookupKey?
    @State private var retryCount = 0
    @State private var errorMessage: String?
    @State private var perServing = true
    @State private var showMatches = false
    @State private var overrideRow: IngredientNutritionRow?

    private struct LookupKey: Hashable {
        let ownerId: String
        let recipeId: String
        let ingredients: [Ingredient]
        let retry: Int
    }

    private var lookupKey: LookupKey {
        LookupKey(ownerId: model.currentOwnerId, recipeId: recipe.id, ingredients: recipe.ingredients, retry: retryCount)
    }

    private var servingFactor: Double? { NutritionLookup.servingFactor(recipe.servings?.amount) }

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            VStack(alignment: .leading, spacing: 12) {
                content
            }
            .padding(.top, 8)
        } label: {
            HStack {
                Label("Nutrition", systemImage: "chart.pie")
                    .font(.title3.bold())
                Spacer()
                if loadedKey == lookupKey, let totals = result?.totals, !isExpanded, model.isOnlineAccount {
                    Text(summaryLine(totals))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .tint(.primary)
        .task(id: isExpanded && model.isOnlineAccount ? lookupKey : nil) {
            guard isExpanded, model.isOnlineAccount else { return }
            await load(lookupKey)
        }
        .sheet(item: $overrideRow) { row in
            if let ing = recipe.ingredients.first(where: { $0.id == row.ingredientId }) {
                IngredientMatchOverrideSheet(row: row, ingredient: ing) {
                    retryCount += 1
                }
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        if !model.isOnlineAccount {
            Text("Sign in to calculate nutrition from USDA FoodData Central.")
                .font(.callout)
                .foregroundStyle(.secondary)
        } else if loadedKey != lookupKey {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Looking up \(recipe.ingredients.filter(\.isMeasured).count) ingredients…")
                    .foregroundStyle(.secondary)
            }
        } else if let errorMessage, result == nil {
            VStack(alignment: .leading, spacing: 6) {
                Text(errorMessage).font(.callout).foregroundStyle(.red)
                Button("Retry") { retryCount += 1 }
            }
        } else if let result {
            totalsView(result)
            matchesView(result)
        }
    }

    // MARK: Totals

    private func displayedTotals(_ totals: NutrientTotals) -> NutrientTotals {
        if perServing, let servingFactor { return totals.scaled(by: servingFactor) }
        return totals.scaled(by: scaleFactor.isFinite && scaleFactor > 0 ? scaleFactor : 1)
    }

    @ViewBuilder
    private func totalsView(_ result: RecipeNutritionResult) -> some View {
        let t = displayedTotals(result.totals)
        if servingFactor != nil {
            Picker("Show", selection: $perServing) {
                Text("Per serving").tag(true)
                Text(scaleFactor == 1 ? "Whole recipe" : "Whole recipe (×\(Quantity.formatNumber(scaleFactor)))").tag(false)
            }
            .pickerStyle(.segmented)
        } else {
            Text("No servings set — showing the whole recipe.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }

        LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 10)], spacing: 10) {
            nutrientTile("Calories", value: t.caloriesKcal, unit: "kcal", highlight: true)
            nutrientTile("Protein", value: t.proteinG, unit: "g")
            nutrientTile("Carbs", value: t.carbsG, unit: "g")
            nutrientTile("Fat", value: t.fatG, unit: "g")
            nutrientTile("Sat. fat", value: t.saturatedFatG, unit: "g")
            nutrientTile("Sugar", value: t.sugarG, unit: "g")
            nutrientTile("Fiber", value: t.fiberG, unit: "g")
            nutrientTile("Sodium", value: t.sodiumMg, unit: "mg")
        }

        VStack(alignment: .leading, spacing: 4) {
            Text("Counted \(result.totals.matchedCount) of \(result.totals.totalCount) measured ingredients.")
            if result.totals.approximate {
                Text("≈ Some volumes were converted as if they were water.")
            }
            if result.needsReview {
                Text("Some matches were picked automatically — tap an ingredient to review.")
            }
            if !result.errors.isEmpty {
                Text("\(result.errors.count) lookups failed.").foregroundStyle(.orange)
            }
            if let errorMessage { Text(errorMessage).foregroundStyle(.orange) }
            if !result.errors.isEmpty || errorMessage != nil {
                Button("Retry") { retryCount += 1 }.buttonStyle(.borderless)
            }
            Text("Source: USDA FoodData Central / Open Food Facts. Estimates only.")
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    private func nutrientTile(_ title: String, value: Double, unit: String, highlight: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text("\(formatNutrient(value)) \(unit)")
                .font(highlight ? .title3.bold() : .headline)
                .foregroundStyle(highlight ? .orange : .primary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
    }

    // MARK: Matches

    @ViewBuilder
    private func matchesView(_ result: RecipeNutritionResult) -> some View {
        DisclosureGroup("Ingredient matches", isExpanded: $showMatches) {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(result.rows) { row in
                    Button {
                        if row.isMeasured { overrideRow = row }
                    } label: {
                        matchRow(row)
                    }
                    .buttonStyle(.plain)
                    .disabled(!row.isMeasured)
                }
            }
            .padding(.top, 6)
        }
    }

    private func matchRow(_ row: IngredientNutritionRow) -> some View {
        HStack(alignment: .top, spacing: 10) {
            statusIcon(row)
            VStack(alignment: .leading, spacing: 2) {
                Text(row.ingredientName).font(.callout.weight(.medium))
                Text(matchDescription(row))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 6)
            if let g = row.grams, let fact = row.fact {
                VStack(alignment: .trailing, spacing: 2) {
                    Text("\(row.approximate ? "≈" : "")\(formatNutrient(g)) g").font(.caption.monospacedDigit())
                    Text("\(formatNutrient((fact.caloriesKcal ?? 0) * g / 100)) kcal")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            if row.isMeasured {
                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
            }
        }
        .contentShape(Rectangle())
    }

    private func statusIcon(_ row: IngredientNutritionRow) -> some View {
        let (symbol, color): (String, Color) = {
            if !row.isMeasured { return ("minus.circle", .secondary) }
            switch row.origin {
            case .user: return ("checkmark.circle.fill", .green)
            case .platform: return ("checkmark.circle", .green)
            case .auto: return ("questionmark.circle", .orange)
            case .none: return ("exclamationmark.circle", .red)
            }
        }()
        return Image(systemName: symbol).foregroundStyle(color)
    }

    private func matchDescription(_ row: IngredientNutritionRow) -> String {
        if !row.isMeasured { return "Not measured — not counted" }
        guard let fact = row.fact else {
            return row.isCompound ? "Names more than one food — pick a match" : "No match — tap to choose one"
        }
        var s = fact.description
        if let brand = fact.brand { s += " (\(brand))" }
        if row.grams == nil { s += " · couldn't convert this unit to grams" }
        switch row.origin {
        case .user: s += " · your match"
        case .platform: s += " · curated"
        case .auto: s += " · auto"
        case .none: break
        }
        return s
    }

    private func summaryLine(_ totals: NutrientTotals) -> String {
        let t = displayedTotals(totals)
        return "\(formatNutrient(t.caloriesKcal)) kcal\(perServing && servingFactor != nil ? " / serving" : "")"
    }

    // MARK: Loading

    private func load(_ key: LookupKey) async {
        let client = model.supabaseClient
        var rules = NutritionLookup.gramDensityRules(
            (try? model.repository?.listHouseConversionRules(ownerId: key.ownerId)) ?? []
        )
        var densityError: String?
        do {
            rules += try await client.fetchGlobalGramDensityRules()
        } catch {
            guard !Task.isCancelled else { return }
            densityError = "Couldn't load platform densities. Some estimates may be less accurate."
        }
        do {
            let resolved = try await client.lookupRecipeNutrition(ingredients: key.ingredients, densityRules: rules)
            guard !Task.isCancelled else { return }
            result = resolved
            errorMessage = densityError
        } catch {
            guard !Task.isCancelled else { return }
            result = nil
            errorMessage = error.localizedDescription
        }
        loadedKey = key
    }
}

private func formatNutrient(_ value: Double) -> String {
    guard value.isFinite else { return "—" }
    if value >= 10 { return String(format: "%.0f", value) }
    if value == 0 { return "0" }
    return String(format: "%.1f", value)
}

// MARK: - Override sheet

/// Pick a different food for an ingredient (`IngredientMatchOverrideDialog.tsx`).
/// Saves a user-scope `ingredient_nutrition_mappings` row keyed on the
/// normalized ingredient name, so every recipe using it benefits.
struct IngredientMatchOverrideSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    let row: IngredientNutritionRow
    let ingredient: Ingredient
    let onChanged: () -> Void

    @State private var query: String
    @State private var includeBranded = false
    @State private var hits: [NutritionFact] = []
    @State private var selected: NutritionFact?
    @State private var gramsPerUnitText = ""
    @State private var loadedSearch: SearchKey?
    @State private var searchError: String?
    @State private var isSaving = false
    @State private var errorMessage: String?

    private struct SearchKey: Hashable {
        let query: String
        let includeBranded: Bool
    }

    init(row: IngredientNutritionRow, ingredient: Ingredient, onChanged: @escaping () -> Void) {
        self.row = row
        self.ingredient = ingredient
        self.onChanged = onChanged
        let terms = IngredientTermExtractor.extract(ingredient.name).normalized
        _query = State(initialValue: terms.isEmpty ? ingredient.name : terms)
        _selected = State(initialValue: row.fact)
        let unit = ingredient.quantity?.unit.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        if row.origin == .user, let grams = row.mapping?.customGramsPerUnit[unit] {
            _gramsPerUnitText = State(initialValue: String(grams))
        }
    }

    private var unit: String { ingredient.quantity?.unit.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "" }
    private var searchKey: SearchKey { SearchKey(query: query, includeBranded: includeBranded) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Ingredient", value: RecipeIngredientText.line(ingredient))
                    if let fact = row.fact {
                        LabeledContent("Current match", value: fact.description)
                    }
                }
                Section {
                    TextField("Search foods", text: $query)
                        .autocorrectionDisabled()
                    Toggle("Include branded products", isOn: $includeBranded)
                }
                Section {
                    if loadedSearch != searchKey {
                        ProgressView()
                    } else if let searchError {
                        Text(searchError).foregroundStyle(.red)
                    } else if hits.isEmpty {
                        Text("No foods found. Try a simpler name.").foregroundStyle(.secondary)
                    }
                    ForEach(loadedSearch == searchKey ? hits : [], id: \.self) { fact in
                        Button {
                            if selected.map(NutritionLookup.factKey) != NutritionLookup.factKey(fact) {
                                gramsPerUnitText = row.origin == .user && row.fact.map(NutritionLookup.factKey) == NutritionLookup.factKey(fact)
                                    ? row.mapping?.customGramsPerUnit[unit].map { String($0) } ?? "" : ""
                            }
                            selected = fact
                        } label: {
                            HStack(alignment: .top) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(fact.description).foregroundStyle(.primary)
                                    Text(factSubtitle(fact)).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if selected.map(NutritionLookup.factKey) == NutritionLookup.factKey(fact) {
                                    Image(systemName: "checkmark").foregroundStyle(.orange)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                } header: {
                    Text("Results")
                }
                if !unit.isEmpty {
                    Section {
                        TextField("Grams per \(unit) (optional)", text: $gramsPerUnitText)
                            #if os(iOS)
                            .keyboardType(.decimalPad)
                            #endif
                    } footer: {
                        Text("Override the weight of one \(unit) when the food's portion data is wrong or missing.")
                    }
                }
                Section {
                    Button("Clear My Match", role: .destructive) { Task { await clear() } }
                        .disabled(isSaving || row.mapping?.origin != .user)
                } footer: {
                    Text("Your choice applies to \"\(row.lookupKey)\" in every recipe.")
                }
            }
            .formStyle(.grouped)
            .disabled(isSaving)
            .interactiveDismissDisabled(isSaving)
            .navigationTitle("Nutrition Match")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(isSaving) }
                ToolbarItem(placement: .confirmationAction) {
                    if isSaving {
                        ProgressView()
                    } else {
                        Button("Save") { Task { await save() } }
                            .disabled(selected == nil)
                    }
                }
            }
            .task(id: searchKey) { await search(searchKey) }
            .alert("Couldn't update match", isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(errorMessage ?? "")
            }
        }
        .cookingSheetSize(width: 480, height: 600)
    }

    private func factSubtitle(_ fact: NutritionFact) -> String {
        var parts: [String] = []
        if let brand = fact.brand { parts.append(brand) }
        if let kcal = fact.caloriesKcal { parts.append("\(formatNutrient(kcal)) kcal / 100 g") }
        if let p = fact.proteinG { parts.append("P \(formatNutrient(p))g") }
        if let c = fact.carbsG { parts.append("C \(formatNutrient(c))g") }
        if let f = fact.fatG { parts.append("F \(formatNutrient(f))g") }
        parts.append(fact.source == .usdaFdc ? "USDA" : "Open Food Facts")
        return parts.joined(separator: " · ")
    }

    private func search(_ key: SearchKey) async {
        do {
            try await Task.sleep(for: .milliseconds(300))
            let found = try await model.supabaseClient.searchUsableNutritionFacts(
                query: key.query, limit: 15, includeBranded: key.includeBranded
            )
            try Task.checkCancellation()
            hits = found
            searchError = nil
        } catch {
            guard !Task.isCancelled else { return }
            hits = []
            searchError = error.localizedDescription
        }
        loadedSearch = key
    }

    private func save() async {
        guard !isSaving, let selected else { return }
        let sameFood = row.mapping?.source == selected.source && row.mapping?.sourceId == selected.sourceId
        var custom = sameFood && row.mapping?.origin == .user ? row.mapping?.customGramsPerUnit ?? [:] : [:]
        if !unit.isEmpty {
            if let typed = gramsPerUnitText.trimmedNonEmpty {
                guard let grams = Double(typed.replacingOccurrences(of: ",", with: ".")),
                      grams.isFinite, grams > 0 else {
                    errorMessage = "Enter a positive number of grams per unit."
                    return
                }
                custom[unit] = grams
            } else {
                custom.removeValue(forKey: unit)
            }
        }
        isSaving = true
        defer { isSaving = false }
        do {
            try await model.supabaseClient.saveIngredientNutritionMapping(
                ingredientKey: row.lookupKey,
                source: selected.source,
                sourceId: selected.sourceId,
                customGramsPerUnit: custom
            )
            onChanged()
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func clear() async {
        guard !isSaving else { return }
        isSaving = true
        defer { isSaving = false }
        let client = model.supabaseClient
        do {
            try await client.deleteIngredientNutritionMapping(ingredientKey: row.lookupKey)
            onChanged()
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
