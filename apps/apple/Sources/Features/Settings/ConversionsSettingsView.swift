import CookYourBooksData
import CookYourBooksDomain
import Foundation
import SwiftUI

/// House conversion rules CRUD — native port of `ConversionsSection.tsx`.
/// Rules are written locally via `LibraryRepository` (which enqueues the outbox
/// push) and synced to `conversion_rules`; HOUSE rules beat RECIPE and STANDARD.
struct ConversionsSettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var rules: [ConversionRule] = []
    @State private var editing: RuleDraft?
    @State private var error: String?

    var body: some View {
        List {
            Section {
                Text("Personal equivalents that override the global defaults — e.g. \"1 piece onion ≈ 240 gram\". Used everywhere the app converts a recipe quantity from one unit to another.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            if let error {
                Section { SettingsMessage(text: error) }
            }
            Section {
                if rules.isEmpty {
                    Text("No house conversions yet.").foregroundStyle(.secondary)
                }
                let shownRules = rules
                ForEach(shownRules) { rule in
                    Button {
                        editing = RuleDraft(rule: rule)
                    } label: {
                        ruleRow(rule)
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button("Edit") { editing = RuleDraft(rule: rule) }
                        Button("Delete", role: .destructive) { delete([rule]) }
                    }
                }
                .onDelete { offsets in
                    delete(offsets.compactMap { shownRules.indices.contains($0) ? shownRules[$0] : nil })
                }
            } header: {
                Text("House conversions (\(rules.count))")
            } footer: {
                if !rules.isEmpty { Text("Tap a rule to edit it; swipe to delete.") }
            }
        }
        .navigationTitle("Unit Conversions")
        .settingsInlineTitle()
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    editing = RuleDraft()
                } label: {
                    Label("Add Rule", systemImage: "plus")
                }
            }
        }
        .sheet(item: $editing) { draft in
            ConversionRuleEditor(draft: draft) { rule in
                try save(rule, isNew: draft.isNew)
            }
        }
        .onAppear(perform: reload)
        .onChange(of: model.isSyncing) { _, syncing in
            if !syncing { reload() }
        }
    }

    private func ruleRow(_ rule: ConversionRule) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(rule.ingredientName.map { $0.isEmpty ? "Any ingredient" : $0 } ?? "Any ingredient")
                    .font(.body.weight(.medium))
                if let notes = rule.notes, !notes.isEmpty {
                    Text(notes).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            Text("1 \(rule.fromUnit) = \(rule.factor.formatted(.number.precision(.significantDigits(1...8)))) \(rule.toUnit)")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing)
        }
        .contentShape(Rectangle())
    }

    private func reload() {
        guard let repo = model.repository else { return }
        do {
            rules = try repo.listHouseConversionRules(ownerId: model.currentOwnerId)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func save(_ rule: ConversionRule, isNew: Bool) throws {
        guard let repo = model.repository else { throw RuleEditError.libraryUnavailable }
        let ownerId = model.currentOwnerId
        let current = try repo.listHouseConversionRules(ownerId: ownerId)
        guard isNew || current.contains(where: { $0.id == rule.id }) else {
            throw RuleEditError.ruleRemoved
        }
        let duplicate = current.first {
            $0.id != rule.id
                && Units.canonicalName($0.fromUnit) == rule.fromUnit
                && Units.canonicalName($0.toUnit) == rule.toUnit
                && ($0.ingredientName ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    == (rule.ingredientName ?? "").lowercased()
        }
        if let duplicate {
            guard isNew else { throw RuleEditError.duplicate }
            let update = try ConversionRule(
                id: duplicate.id, fromUnit: rule.fromUnit, toUnit: rule.toUnit,
                factor: rule.factor, ingredientName: rule.ingredientName, notes: rule.notes, priority: .house
            )
            try repo.saveHouseConversionRule(update, ownerId: ownerId)
        } else {
            try repo.saveHouseConversionRule(rule, ownerId: ownerId)
        }
        didChangeRules()
    }

    private func delete(_ targets: [ConversionRule]) {
        guard let repo = model.repository else { return }
        var didDelete = false
        var deleteError: String?
        do {
            for rule in targets {
                try repo.deleteHouseConversionRule(id: rule.id)
                didDelete = true
            }
        } catch {
            deleteError = error.localizedDescription
        }
        if didDelete { didChangeRules() }
        if let deleteError { error = deleteError }
    }

    private func didChangeRules() {
        reload()
        model.refreshOutboxCount()
        let ownerId = model.currentOwnerId
        Task {
            try await model.waitForCurrentSync()
            guard model.currentOwnerId == ownerId, model.pendingOutboxCount > 0 else { return }
            await model.syncNow()
        }
    }

    private enum RuleEditError: LocalizedError {
        case libraryUnavailable, duplicate, ruleRemoved

        var errorDescription: String? {
            switch self {
            case .libraryUnavailable: "Your library isn't open yet."
            case .duplicate: "A rule already exists for these units and ingredient."
            case .ruleRemoved: "This rule was deleted. Close the editor and add a new rule."
            }
        }
    }
}

/// Editable form state. `fromAmount`/`toAmount` mirror the web form: the stored
/// factor is `toAmount / fromAmount`.
struct RuleDraft: Identifiable, Hashable {
    var id: String
    var isNew: Bool
    var fromAmount: String
    var fromUnit: String
    var ingredient: String
    var toAmount: String
    var toUnit: String
    var notes: String

    init() {
        id = UUID().uuidString.lowercased()
        isNew = true
        fromAmount = "1"
        fromUnit = "piece"
        ingredient = ""
        toAmount = ""
        toUnit = "gram"
        notes = ""
    }

    init(rule: ConversionRule) {
        id = rule.id
        isNew = false
        fromAmount = "1"
        fromUnit = rule.fromUnit
        ingredient = rule.ingredientName ?? ""
        toAmount = String(rule.factor)
        toUnit = rule.toUnit
        notes = rule.notes ?? ""
    }
}

private struct ConversionRuleEditor: View {
    @State var draft: RuleDraft
    let onSave: (ConversionRule) throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var error: String?

    /// Taste-tier units are meaningless to convert; excluded like the web form.
    private static let unitOptions: [String] = Units.all.filter { $0.dimension != .taste }.map(\.name)

    init(draft: RuleDraft, onSave: @escaping (ConversionRule) throws -> Void) {
        _draft = State(initialValue: draft)
        self.onSave = onSave
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Ingredient") {
                    TextField("Any ingredient (optional)", text: $draft.ingredient)
                }
                Section("Conversion") {
                    HStack {
                        TextField("Amount", text: $draft.fromAmount)
                            .settingsDecimalInput()
                            .frame(maxWidth: 90)
                        unitPicker(selection: $draft.fromUnit)
                    }
                    HStack {
                        Text("equals").foregroundStyle(.secondary)
                        Spacer()
                    }
                    HStack {
                        TextField("Amount", text: $draft.toAmount)
                            .settingsDecimalInput()
                            .frame(maxWidth: 90)
                        unitPicker(selection: $draft.toUnit)
                    }
                }
                Section("Notes") {
                    TextField("Optional", text: $draft.notes, axis: .vertical)
                }
                if let error {
                    Section { SettingsMessage(text: error) }
                }
            }
            .formStyle(.grouped)
            .navigationTitle(draft.isNew ? "New Conversion" : "Edit Conversion")
            .settingsInlineTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 380)
        #endif
    }

    private func unitPicker(selection: Binding<String>) -> some View {
        Picker("Unit", selection: selection) {
            ForEach(Self.unitOptions, id: \.self) { Text($0).tag($0) }
            // Keep a legacy / free-text unit selectable when editing an old rule.
            if !Self.unitOptions.contains(selection.wrappedValue) {
                Text(selection.wrappedValue).tag(selection.wrappedValue)
            }
        }
        .labelsHidden()
    }

    private static func parse(_ s: String) -> Double? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: ".")
        if let v = Double(t) { return v }
        // Accept simple fractions like "1/2".
        let parts = t.split(separator: "/", omittingEmptySubsequences: false)
        if parts.count == 2,
           let numerator = Double(parts[0].trimmingCharacters(in: .whitespaces)), numerator.isFinite, numerator > 0,
           let denominator = Double(parts[1].trimmingCharacters(in: .whitespaces)), denominator.isFinite, denominator > 0 {
            return numerator / denominator
        }
        return nil
    }

    private func save() {
        guard let fromAmount = Self.parse(draft.fromAmount), fromAmount.isFinite, fromAmount > 0 else {
            error = "Left-hand amount must be a positive number."
            return
        }
        guard let toAmount = Self.parse(draft.toAmount), toAmount.isFinite, toAmount > 0 else {
            error = "Right-hand amount must be a positive number."
            return
        }
        let fromUnit = Units.canonicalName(draft.fromUnit)
        let toUnit = Units.canonicalName(draft.toUnit)
        guard !fromUnit.isEmpty, !toUnit.isEmpty else {
            error = "Pick units for both sides."
            return
        }
        let ingredient = draft.ingredient.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let ingredientOrNil: String? = ingredient.isEmpty ? nil : ingredient
        if fromUnit == toUnit && ingredientOrNil == nil {
            error = "A generic rule converting a unit to itself is a no-op."
            return
        }
        let notes = draft.notes.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let rule = try ConversionRule(
                id: draft.id,
                fromUnit: fromUnit,
                toUnit: toUnit,
                factor: toAmount / fromAmount,
                ingredientName: ingredientOrNil,
                notes: notes.isEmpty ? nil : notes,
                priority: .house
            )
            try onSave(rule)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}
