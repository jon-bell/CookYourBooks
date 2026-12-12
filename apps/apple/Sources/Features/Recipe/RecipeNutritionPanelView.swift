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
    @State private var densityRules: [DensityRule] = []
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var perServing = true
    @State private var showMatches = false
    @State private var overrideRow: IngredientNutritionRow?

    private var recipeKey: String {
        recipe.id + "|" + recipe.ingredients.map { ing in
            if ing.isMeasured, let q = ing.quantity {
                return "\(ing.name)|\(q.unit)|\(q.numericValue)"
            }
            return "\(ing.name)|vague"
        }.joined(separator: ";")
    }

    private var servingsCount: Double? {
        guard let s = recipe.servings?.amount, s > 0 else { return nil }
        return s
    }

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
                if let totals = result?.totals, !isExpanded {
                    Text(summaryLine(totals))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .tint(.primary)
        .task(id: isExpanded ? recipeKey : "") {
            guard isExpanded, model.isOnlineAccount else { return }
            await load()
        }
        .sheet(item: $overrideRow) { row in
            if let ing = recipe.ingredients.first(where: { $0.id == row.ingredientId }) {
                IngredientMatchOverrideSheet(row: row, ingredient: ing, densityRules: densityRules) { updated in
                    result = result?.replacing(updated)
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
        } else if isLoading && result == nil {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Looking up \(recipe.ingredients.filter(\.isMeasured).count) ingredients…")
                    .foregroundStyle(.secondary)
            }
        } else if let errorMessage, result == nil {
            VStack(alignment: .leading, spacing: 6) {
                Text(errorMessage).font(.callout).foregroundStyle(.red)
                Button("Retry") { Task { await load() } }
            }
        } else if let result {
            totalsView(result)
            matchesView(result)
        }
    }

    // MARK: Totals

    private func displayedTotals(_ totals: NutrientTotals) -> NutrientTotals {
        if perServing, let servingsCount {
            return NutritionMath.scaleToServing(totals: totals, servingsCount: servingsCount)
        }
        return totals.scaled(by: scaleFactor)
    }

    @ViewBuilder
    private func totalsView(_ result: RecipeNutritionResult) -> some View {
        let t = displayedTotals(result.totals)
        if servingsCount != nil {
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
                HStack {
                    Text("\(result.errors.count) lookups failed.").foregroundStyle(.orange)
                    Button("Retry") { Task { await load() } }.buttonStyle(.borderless)
                }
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
        if isLoading {
            ProgressView().controlSize(.small)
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
        return "\(formatNutrient(t.caloriesKcal)) kcal\(perServing && servingsCount != nil ? " / serving" : "")"
    }

    // MARK: Loading

    private func load() async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        let house = (try? model.repository?.listHouseConversionRules(ownerId: model.currentOwnerId)) ?? []
        var rules = NutritionLookup.gramDensityRules(house)
        if let global = try? await model.supabaseClient.fetchGlobalGramDensityRules() {
            rules += global
        }
        densityRules = rules
        do {
            result = try await model.supabaseClient.lookupRecipeNutrition(ingredients: recipe.ingredients, densityRules: rules)
        } catch {
            if !Task.isCancelled { errorMessage = error.localizedDescription }
        }
    }
}

private func formatNutrient(_ v: Double) -> String {
    if v >= 100 { return String(Int(v.rounded())) }
    if v >= 10 { return String(format: "%.0f", v) }
    if v == 0 { return "0" }
    return String(format: "%.1f", v)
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
    let densityRules: [DensityRule]
    let onChanged: (IngredientNutritionRow) -> Void

    @State private var query: String
    @State private var includeBranded = false
    @State private var hits: [NutritionFact] = []
    @State private var selected: NutritionFact?
    @State private var gramsPerUnitText = ""
    @State private var isSearching = false
    @State private var isSaving = false
    @State private var errorMessage: String?

    init(row: IngredientNutritionRow, ingredient: Ingredient, densityRules: [DensityRule], onChanged: @escaping (IngredientNutritionRow) -> Void) {
        self.row = row
        self.ingredient = ingredient
        self.densityRules = densityRules
        self.onChanged = onChanged
        let terms = IngredientTermExtractor.extract(ingredient.name).normalized
        _query = State(initialValue: terms.isEmpty ? ingredient.name : terms)
        _selected = State(initialValue: row.fact)
    }

    private var unit: String { ingredient.quantity?.unit.trimmingCharacters(in: .whitespaces).lowercased() ?? "" }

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
                    if isSearching && hits.isEmpty {
                        ProgressView()
                    } else if hits.isEmpty {
                        Text("No foods found. Try a simpler name (e.g. \"butter\").").foregroundStyle(.secondary)
                    }
                    ForEach(hits, id: \.self) { fact in
                        Button {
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
                    HStack {
                        Text("Results")
                        if isSearching && !hits.isEmpty { ProgressView().controlSize(.mini) }
                    }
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
                        .disabled(isSaving || row.origin != .user)
                } footer: {
                    Text("Your choice applies to \"\(row.lookupKey)\" in every recipe.")
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Nutrition Match")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if isSaving {
                        ProgressView()
                    } else {
                        Button("Save") { Task { await save() } }
                            .disabled(selected == nil)
                    }
                }
            }
            .task(id: "\(query)|\(includeBranded)") { await search() }
            .alert("Couldn't update match", isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(errorMessage ?? "")
            }
        }
        .frame(minWidth: 480, minHeight: 600)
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

    private func search() async {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else {
            hits = []
            return
        }
        try? await Task.sleep(for: .milliseconds(300))
        guard !Task.isCancelled else { return }
        isSearching = true
        defer { isSearching = false }
        let client = model.supabaseClient
        do {
            hits = try await client.nutritionSearch(query: q, limit: 15, includeBranded: includeBranded)
        } catch {
            guard !Task.isCancelled else { return }
            // Edge Function down? Fall back to the direct lexical RPC.
            hits = (try? await client.searchNutritionFoods(query: q, limit: 15, genericOnly: !includeBranded)) ?? []
        }
    }

    private func save() async {
        guard let selected else { return }
        isSaving = true
        defer { isSaving = false }
        var custom: [String: Double] = [:]
        if !unit.isEmpty, let g = Double(gramsPerUnitText.replacingOccurrences(of: ",", with: ".")), g > 0 {
            custom[unit] = g
        }
        let client = model.supabaseClient
        do {
            try await client.saveIngredientNutritionMapping(
                ingredientKey: row.lookupKey,
                source: selected.source,
                sourceId: selected.sourceId,
                customGramsPerUnit: custom
            )
            onChanged(try await client.resolveIngredientNutrition(ingredient, densityRules: densityRules))
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func clear() async {
        isSaving = true
        defer { isSaving = false }
        let client = model.supabaseClient
        do {
            try await client.deleteIngredientNutritionMapping(ingredientKey: row.lookupKey)
            onChanged(try await client.resolveIngredientNutrition(ingredient, densityRules: densityRules))
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
