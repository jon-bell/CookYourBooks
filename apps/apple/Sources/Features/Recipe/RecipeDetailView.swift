import CookYourBooksData
import CookYourBooksDomain
import CookYourBooksSync
import PhotosUI
import SwiftUI

struct RecipeDetailView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let recipeId: String

    @State private var baseRecipe: Recipe?
    @State private var collectionId = ""
    @State private var scaleFactor: Double = 1.0
    @State private var unitSystem: UnitSystem?
    @State private var checkedIngredientIds: Set<String> = []
    @State private var tags: [RecipeTag] = []
    @State private var newTagText = ""
    @State private var houseRules: [ConversionRule] = []
    @State private var showingCookMode = false
    @State private var showingEditor = false
    @State private var showingMoveCopy = false
    @State private var showingDeleteConfirm = false
    @State private var cookSheetMode: LogOrPlanCookSheet.Mode?
    @State private var expandedSimplified: Set<String> = []
    @State private var coverItem: PhotosPickerItem?
    @State private var isUploadingCover = false
    @State private var openRecipeId: String?
    /// Co-member's recipe (household sharing): read-only.
    @State private var isHouseholdShared = false
    /// `false` while the first-load snapshot's bodies stage is still downloading.
    @State private var isBodyLoaded = true
    @State private var actionError: String?
    @State private var notFound = false
    @AppStorage(RecipeTextScale.storageKey) private var textScale: Double = 1.0

    private var canEdit: Bool { !isHouseholdShared && isBodyLoaded }

    private static let scalePresets: [(label: String, factor: Double)] = [
        ("½×", 0.5), ("1×", 1.0), ("1.5×", 1.5), ("2×", 2.0), ("3×", 3.0),
    ]

    private var displayedRecipe: Recipe? {
        guard var r = baseRecipe else { return nil }
        if scaleFactor != 1.0, let scaled = try? r.scaled(by: scaleFactor) {
            r = scaled
        }
        if let target = unitSystem {
            let registry = ConversionRegistry.standard.withRules(houseRules)
            r = r.converted(to: target, using: registry)
        }
        return r
    }

    var body: some View {
        Group {
            if let recipe = displayedRecipe, let base = baseRecipe {
                content(recipe, base: base)
            } else if notFound {
                ContentUnavailableView("Recipe not found", systemImage: "questionmark.folder")
            } else {
                ProgressView()
            }
        }
        .task(id: recipeId) {
            load()
            try? model.repository?.recordRecipeView(recipeId: recipeId, source: "detail")
        }
    }

    // MARK: Layout

    private func content(_ recipe: Recipe, base: Recipe) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if isHouseholdShared {
                    Label("Shared by a household member — read-only", systemImage: "person.2.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if !isBodyLoaded {
                    Label("Still downloading ingredients and steps…", systemImage: "arrow.down.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                headerSection(recipe)
                controlsSection(base)
                tagsSection
                ingredientsSection(recipe)
                instructionsSection(recipe)
                if let notes = recipe.notes, !notes.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Notes").font(.title3.bold())
                        Text(notes).font(RecipeTextScale.font(textScale)).textSelection(.enabled)
                    }
                }
                Divider()
                RecipeNutritionPanelView(recipe: base, scaleFactor: scaleFactor)
                Divider()
                RecipeAIToolsView(
                    recipe: base,
                    collectionId: collectionId,
                    canEdit: canEdit,
                    onRecipeUpdated: load,
                    onOpenRecipe: { openRecipeId = $0 }
                )
            }
            .padding()
            .frame(maxWidth: 900, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .navigationTitle(recipe.title)
        .toolbar { toolbar(recipe, base: base) }
        .navigationDestination(item: $openRecipeId) { id in
            RecipeDetailView(recipeId: id)
        }
        .sheet(isPresented: $showingCookMode) {
            CookModeView(recipe: recipe)
        }
        .sheet(isPresented: $showingEditor, onDismiss: load) {
            RecipeEditorView(collectionId: collectionId, existing: baseRecipe)
        }
        .sheet(isPresented: $showingMoveCopy, onDismiss: load) {
            MoveCopyRecipeSheet(recipe: base, currentCollectionId: collectionId, canMove: canEdit) { newId in
                if let newId { openRecipeId = newId }
            }
        }
        .sheet(item: $cookSheetMode) { mode in
            LogOrPlanCookSheet(mode: mode, recipeId: base.id)
        }
        .confirmationDialog("Delete \"\(base.title)\"?", isPresented: $showingDeleteConfirm, titleVisibility: .visible) {
            Button("Delete Recipe", role: .destructive) { deleteRecipe() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes the recipe from your library on every device.")
        }
        .onChange(of: coverItem) { _, item in
            guard let item else { return }
            Task { await uploadCover(item, base: base) }
        }
        .alert("Something went wrong", isPresented: Binding(
            get: { actionError != nil },
            set: { if !$0 { actionError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(actionError ?? "")
        }
    }

    @ToolbarContentBuilder
    private func toolbar(_ recipe: Recipe, base: Recipe) -> some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            Button {
                toggleStarred()
            } label: {
                Image(systemName: recipe.starred ? "heart.fill" : "heart")
                    .foregroundStyle(recipe.starred ? .pink : .primary)
            }
            .disabled(isHouseholdShared)
            .help(recipe.starred ? "Unfavorite" : "Favorite")

            Button {
                showingCookMode = true
            } label: {
                Label("Cook Mode", systemImage: "flame.fill")
            }
            .disabled(recipe.instructions.isEmpty)

            Menu {
                Section {
                    Button { cookSheetMode = .log } label: { Label("Log Cook…", systemImage: "checkmark.seal") }
                    Button { cookSheetMode = .plan } label: { Label("Plan Meal…", systemImage: "calendar.badge.plus") }
                    Button {
                        if model.selectedShoppingRecipeIds.contains(base.id) {
                            model.selectedShoppingRecipeIds.remove(base.id)
                        } else {
                            model.selectedShoppingRecipeIds.insert(base.id)
                        }
                    } label: {
                        Label(
                            model.selectedShoppingRecipeIds.contains(base.id) ? "Remove from Shopping List" : "Add to Shopping List",
                            systemImage: "cart"
                        )
                    }
                }
                Section {
                    Button { showingEditor = true } label: { Label("Edit Recipe", systemImage: "pencil") }
                        .disabled(!canEdit)
                    Button { adaptAndSave(base) } label: { Label("Create Adaptation", systemImage: "arrow.triangle.branch") }
                        .disabled(!canEdit)
                    Button { showingMoveCopy = true } label: { Label("Move or Copy…", systemImage: "folder") }
                        .disabled(!isBodyLoaded)
                }
                Section {
                    ShareLink(item: RecipeShareLinks.bareRecipeURL(recipeId: base.id)) {
                        Label("Share Link", systemImage: "link")
                    }
                    ShareLink(item: MarkdownExporter.export(recipe)) {
                        Label("Share Markdown", systemImage: "square.and.arrow.up")
                    }
                }
                Section {
                    Button(role: .destructive) { showingDeleteConfirm = true } label: {
                        Label("Delete Recipe", systemImage: "trash")
                    }
                    .disabled(isHouseholdShared)
                }
            } label: {
                Label("More", systemImage: "ellipsis.circle")
            }
        }
    }

    // MARK: Header

    @ViewBuilder
    private func headerSection(_ recipe: Recipe) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            coverView(recipe)

            WrappingMetaRow {
                if let servings = recipe.servings {
                    Label(servings.formatted, systemImage: "person.2")
                }
                if let time = recipe.timeEstimate, !time.isEmpty {
                    Label(time, systemImage: "clock")
                }
                if let book = recipe.bookTitle, !book.isEmpty {
                    Label(book, systemImage: "book.closed").foregroundStyle(.secondary)
                }
                if let pages = recipe.pageNumbers, !pages.isEmpty {
                    Label(pages.count == 1 ? "p. \(pages[0])" : "pp. \(pages.map(String.init).joined(separator: ", "))", systemImage: "doc.text")
                        .foregroundStyle(.secondary)
                }
            }
            .font(.subheadline)

            if let equipment = recipe.equipment, !equipment.isEmpty {
                CookChipFlow(items: equipment) { item in
                    Label(item, systemImage: "frying.pan")
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(.blue.opacity(0.12), in: Capsule())
                }
            }

            if let source = recipe.sourceUrl, let url = URL(string: source), url.scheme?.hasPrefix("http") == true {
                Link(destination: url) {
                    Label(url.host() ?? source, systemImage: "safari")
                        .font(.subheadline)
                }
            }

            if let desc = recipe.description, !desc.isEmpty {
                Text(desc).font(RecipeTextScale.font(textScale)).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func coverView(_ recipe: Recipe) -> some View {
        let canChangeCover = canEdit && model.isOnlineAccount
        if let cover = recipe.coverImagePath, !cover.isEmpty {
            AsyncImage(url: model.supabaseClient.connectionConfig.coverImageURL(path: cover, width: 900)) { img in
                img.resizable().scaledToFill()
            } placeholder: {
                Rectangle().fill(.secondary.opacity(0.1))
            }
            .frame(maxWidth: .infinity, maxHeight: 260)
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .overlay(alignment: .bottomTrailing) {
                if canChangeCover { coverPicker(label: "Change Photo") }
            }
        } else if canChangeCover {
            coverPicker(label: "Add Cover Photo")
        }
    }

    private func coverPicker(label: String) -> some View {
        PhotosPicker(selection: $coverItem, matching: .images) {
            if isUploadingCover {
                ProgressView().padding(8)
            } else {
                Label(label, systemImage: "camera")
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(.ultraThinMaterial, in: Capsule())
            }
        }
        .buttonStyle(.plain)
        .padding(10)
        .disabled(isUploadingCover)
    }

    // MARK: Controls

    private func controlsSection(_ base: Recipe) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                ForEach(Self.scalePresets, id: \.factor) { preset in
                    Button(preset.label) { scaleFactor = preset.factor }
                        .buttonStyle(.bordered)
                        .tint(abs(scaleFactor - preset.factor) < 0.001 ? .orange : .gray)
                }
                Spacer(minLength: 0)
            }
            HStack(spacing: 12) {
                if let baseServings = base.servings?.amount, baseServings > 0 {
                    Stepper(value: Binding(
                        get: { max(1, (baseServings * scaleFactor).rounded()) },
                        set: { scaleFactor = max(0.05, $0 / baseServings) }
                    ), in: 1...200, step: 1) {
                        Text("Servings: \(Quantity.formatNumber((baseServings * scaleFactor * 100).rounded() / 100))")
                    }
                } else {
                    Stepper(value: $scaleFactor, in: 0.25...20, step: 0.25) {
                        Text("Scale: \(Quantity.formatNumber(scaleFactor))×")
                    }
                }
                Spacer(minLength: 0)
                textSizeControl
            }
            Picker("Units", selection: $unitSystem) {
                Text("Original").tag(Optional<UnitSystem>.none)
                Text("Metric").tag(Optional(UnitSystem.metric))
                Text("US").tag(Optional(UnitSystem.imperial))
            }
            .pickerStyle(.segmented)
        }
    }

    private var textSizeControl: some View {
        HStack(spacing: 0) {
            Button {
                textScale = RecipeTextScale.smaller(textScale)
            } label: {
                Text("A−").font(.footnote.bold()).frame(minWidth: 30)
            }
            .disabled(textScale <= RecipeTextScale.steps.first!)
            Divider().frame(height: 18)
            Button {
                textScale = RecipeTextScale.larger(textScale)
            } label: {
                Text("A+").font(.body.bold()).frame(minWidth: 30)
            }
            .disabled(textScale >= RecipeTextScale.steps.last!)
        }
        .buttonStyle(.borderless)
        .padding(.vertical, 4)
        .padding(.horizontal, 6)
        .background(.secondary.opacity(0.1), in: Capsule())
        .help("Text size")
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Text size")
    }

    // MARK: Tags

    private var tagsSection: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(tags) { tag in
                    HStack(spacing: 4) {
                        Text("#\(tag.label)").font(.caption.weight(.medium))
                        // Only our own tags can be removed (co-members' tags are read-only).
                        if tag.ownerId == model.currentOwnerId {
                            Button {
                                perform { _ = try model.repository?.removeTag(id: tag.id) }
                            } label: {
                                Image(systemName: "xmark.circle.fill").font(.caption2)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(.orange.opacity(0.15), in: Capsule())
                }
                HStack(spacing: 4) {
                    TextField("Add tag", text: $newTagText)
                        .textFieldStyle(.plain)
                        .frame(width: 90)
                        .onSubmit { addTag() }
                    if !newTagText.isEmpty {
                        Button("Add", action: addTag).font(.caption)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(.secondary.opacity(0.12), in: Capsule())
            }
        }
    }

    // MARK: Ingredients & steps

    private func ingredientsSection(_ recipe: Recipe) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Ingredients").font(.title3.bold())
                Spacer()
                if !checkedIngredientIds.isEmpty {
                    Button("Reset") { checkedIngredientIds.removeAll() }
                        .font(.caption)
                        .buttonStyle(.borderless)
                }
            }
            ForEach(recipe.ingredients) { ing in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Button {
                        if checkedIngredientIds.contains(ing.id) {
                            checkedIngredientIds.remove(ing.id)
                        } else {
                            checkedIngredientIds.insert(ing.id)
                        }
                    } label: {
                        Image(systemName: checkedIngredientIds.contains(ing.id) ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(checkedIngredientIds.contains(ing.id) ? .orange : .secondary)
                    }
                    .buttonStyle(.plain)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            if ing.isMeasured, let qty = ing.quantity {
                                Text(qty.formatted).fontWeight(.semibold)
                            }
                            if let linkedId = ing.linkedRecipeId {
                                NavigationLink {
                                    RecipeDetailView(recipeId: linkedId)
                                } label: {
                                    Label(ing.name, systemImage: "link").labelStyle(.titleAndIcon)
                                }
                            } else {
                                Text(ing.name)
                            }
                            if let prep = ing.preparation, !prep.isEmpty {
                                Text(", \(prep)").foregroundStyle(.secondary)
                            }
                        }
                        .font(RecipeTextScale.font(textScale))
                        .strikethrough(checkedIngredientIds.contains(ing.id))
                        if let desc = ing.description, !desc.isEmpty {
                            Text(desc).font(RecipeTextScale.font(textScale, relative: 0.8)).foregroundStyle(.secondary)
                        }
                        if let notes = ing.notes, !notes.isEmpty {
                            Text(notes).font(RecipeTextScale.font(textScale, relative: 0.8)).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }

    private func instructionsSection(_ recipe: Recipe) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Instructions").font(.title3.bold())
            ForEach(recipe.instructions) { step in
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Step \(step.stepNumber)")
                            .font(.subheadline.bold())
                            .foregroundStyle(.orange)
                        if let temp = step.temperature {
                            Text(temp.formatted)
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 2)
                                .background(.red.opacity(0.15), in: Capsule())
                        }
                        Spacer()
                        if let simplified = step.simplifiedSteps, !simplified.isEmpty {
                            Button {
                                if expandedSimplified.contains(step.id) {
                                    expandedSimplified.remove(step.id)
                                } else {
                                    expandedSimplified.insert(step.id)
                                }
                            } label: {
                                Label("Simplified", systemImage: expandedSimplified.contains(step.id) ? "chevron.up" : "sparkles")
                                    .font(.caption)
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                    Text(step.text).font(RecipeTextScale.font(textScale)).textSelection(.enabled)
                    if let subs = step.subInstructions, !subs.isEmpty {
                        ForEach(subs, id: \.self) { sub in
                            Text("• \(sub)").font(RecipeTextScale.font(textScale, relative: 0.9)).foregroundStyle(.secondary)
                        }
                    }
                    if expandedSimplified.contains(step.id), let simplified = step.simplifiedSteps {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(Array(simplified.enumerated()), id: \.offset) { _, sub in
                                HStack(alignment: .firstTextBaseline) {
                                    Text("→ \(sub.text)").font(RecipeTextScale.font(textScale, relative: 0.9))
                                    if let d = sub.durationSec, d > 0 {
                                        Text(CookingDurationParser.formatClock(d, style: .words))
                                            .font(.caption)
                                            .foregroundStyle(.orange)
                                    }
                                }
                            }
                        }
                        .padding(8)
                        .background(.purple.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                    }
                    if let notes = step.notes, !notes.isEmpty {
                        Label(notes, systemImage: "lightbulb").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
            }
        }
    }

    // MARK: Actions

    private func load() {
        guard let repo = model.repository else { return }
        if let detail = try? repo.fetchRecipeDetail(id: recipeId) {
            baseRecipe = detail.recipe
            collectionId = detail.collectionId
            isHouseholdShared = detail.isHouseholdShared
            isBodyLoaded = detail.isBodyLoaded
            notFound = false
        } else {
            notFound = baseRecipe == nil
        }
        tags = (try? repo.listTags(forRecipeId: recipeId)) ?? []
        houseRules = (try? repo.listHouseConversionRules(ownerId: model.currentOwnerId)) ?? []
    }

    /// Runs a local write, surfacing repository refusals (read-only household content,
    /// body still downloading) instead of silently swallowing them.
    private func perform(_ write: () throws -> Void) {
        do {
            try write()
        } catch {
            actionError = error.localizedDescription
        }
        model.refreshOutboxCount()
        load()
    }

    private func toggleStarred() {
        perform { _ = try model.repository?.toggleStarred(recipeId: recipeId) }
    }

    private func addTag() {
        guard let repo = model.repository, !newTagText.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        let label = newTagText
        newTagText = ""
        perform { _ = try repo.addTag(recipeId: recipeId, label: label, ownerId: model.currentOwnerId) }
    }

    private func adaptAndSave(_ recipe: Recipe) {
        guard let repo = model.repository else { return }
        let adapted = recipe.adapted()
        do {
            try repo.saveRecipe(adapted, collectionId: collectionId)
            model.refreshOutboxCount()
            openRecipeId = adapted.id
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func deleteRecipe() {
        guard let repo = model.repository else { return }
        do {
            try repo.deleteRecipe(id: recipeId)
            model.selectedShoppingRecipeIds.remove(recipeId)
            model.refreshOutboxCount()
            dismiss()
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func uploadCover(_ item: PhotosPickerItem, base: Recipe) async {
        isUploadingCover = true
        defer {
            isUploadingCover = false
            coverItem = nil
        }
        do {
            guard let raw = try await item.loadTransferable(type: Data.self),
                  let full = RecipeImageEncoding.jpeg(from: raw, maxPixelSize: RecipeImageEncoding.coverMaxEdge)
            else {
                actionError = "That image couldn't be read."
                return
            }
            let thumb = RecipeImageEncoding.jpeg(from: raw, maxPixelSize: RecipeImageEncoding.thumbMaxEdge)
            let path = try await model.supabaseClient.uploadRecipeCover(
                recipeId: base.id,
                imageData: full,
                thumbnailData: thumb,
                previousPath: base.coverImagePath
            )
            // Re-read so a concurrent edit isn't clobbered by the stale `base`.
            let current = (try? model.repository?.fetchRecipe(id: base.id)?.recipe) ?? base
            var fields = RecipeFields(current)
            fields.coverImagePath = path
            let updated = fields.recipe
            perform { _ = try model.repository?.saveRecipe(updated, collectionId: collectionId) }
        } catch {
            actionError = "Cover upload failed: \(error.localizedDescription)"
        }
    }
}

/// Wrapping row for the recipe meta labels.
private struct WrappingMetaRow<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        CookChipFlowLayout(spacing: 14) { content }
    }
}

// MARK: - Move / Copy

private struct MoveCopyRecipeSheet: View {
    enum Action: String, CaseIterable, Identifiable {
        case move = "Move"
        case copy = "Copy"
        var id: String { rawValue }
    }

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    let recipe: Recipe
    let currentCollectionId: String
    let canMove: Bool
    /// Called with the new recipe id after a copy (nil after a move).
    let onDone: (String?) -> Void

    @State private var action: Action = .copy
    @State private var destinationId: String?
    @State private var errorMessage: String?

    private var destinations: [CollectionSummary] {
        model.collectionSummaries.filter {
            $0.ownerId == model.currentOwnerId && !$0.isHouseholdShared && $0.id != currentCollectionId
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Picker("Action", selection: $action) {
                    ForEach(Action.allCases) { a in Text(a.rawValue).tag(a) }
                }
                .pickerStyle(.segmented)
                .disabled(!canMove)

                Section {
                    if destinations.isEmpty {
                        Text("You don't have another collection yet. Create one from the Library.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(destinations) { c in
                        Button {
                            destinationId = c.id
                        } label: {
                            HStack {
                                Text(c.title).foregroundStyle(.primary)
                                Spacer()
                                Text("\(c.recipeCount)").foregroundStyle(.secondary)
                                if destinationId == c.id {
                                    Image(systemName: "checkmark").foregroundStyle(.orange)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                } header: {
                    Text("Destination collection")
                } footer: {
                    Text(action == .move
                        ? "Moves \"\(recipe.title)\" out of its current collection."
                        : "Creates an independent copy of \"\(recipe.title)\".")
                }

                if let errorMessage {
                    Text(errorMessage).foregroundStyle(.red)
                }
            }
            .formStyle(.grouped)
            .navigationTitle("\(action.rawValue) Recipe")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(action.rawValue) { commit() }.disabled(destinationId == nil)
                }
            }
            .onAppear { if canMove { action = .move } }
        }
        .frame(minWidth: 420, minHeight: 440)
    }

    private func commit() {
        guard let repo = model.repository, let destinationId else { return }
        do {
            switch action {
            case .move:
                try repo.saveRecipe(recipe, collectionId: destinationId)
                model.refreshOutboxCount()
                dismiss()
                onDone(nil)
            case .copy:
                let copy = recipe.duplicatedForCopy()
                try repo.saveRecipe(copy, collectionId: destinationId)
                model.refreshOutboxCount()
                dismiss()
                onDone(copy.id)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
