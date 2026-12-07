import CookYourBooksData
import CookYourBooksDomain
import SwiftUI

struct RecipeDetailView: View {
    @Environment(AppModel.self) private var model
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
    /// Co-member's recipe (household sharing): read-only.
    @State private var isHouseholdShared = false
    /// `false` while the first-load snapshot's bodies stage is still downloading.
    @State private var isBodyLoaded = true
    @State private var actionError: String?

    private var canEdit: Bool { !isHouseholdShared && isBodyLoaded }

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
            if let recipe = displayedRecipe {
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
                        controlsSection
                        tagsSection
                        ingredientsSection(recipe)
                        instructionsSection(recipe)
                        if let notes = recipe.notes, !notes.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("Notes").font(.title3.bold())
                                Text(notes).font(.body)
                            }
                        }
                    }
                    .padding()
                }
                .navigationTitle(recipe.title)
                .toolbar {
                    ToolbarItemGroup(placement: .primaryAction) {
                        Button {
                            toggleStarred()
                        } label: {
                            Image(systemName: recipe.starred ? "heart.fill" : "heart")
                                .foregroundStyle(recipe.starred ? .pink : .primary)
                        }
                        .disabled(isHouseholdShared)
                        Button {
                            showingCookMode = true
                        } label: {
                            Label("Cook Mode", systemImage: "flame.fill")
                        }
                        Menu {
                            Button("Edit Recipe") { showingEditor = true }
                                .disabled(!canEdit)
                            Button("Create Adaptation") { adaptAndSave(recipe) }
                                .disabled(!canEdit)
                            Button(model.selectedShoppingRecipeIds.contains(recipe.id) ? "Remove from Shopping List" : "Add to Shopping List") {
                                if model.selectedShoppingRecipeIds.contains(recipe.id) {
                                    model.selectedShoppingRecipeIds.remove(recipe.id)
                                } else {
                                    model.selectedShoppingRecipeIds.insert(recipe.id)
                                }
                            }
                            ShareLink(item: MarkdownExporter.export(recipe)) {
                                Label("Share Markdown", systemImage: "square.and.arrow.up")
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                    }
                }
                .sheet(isPresented: $showingCookMode) {
                    CookModeView(recipe: recipe)
                }
                .sheet(isPresented: $showingEditor, onDismiss: load) {
                    RecipeEditorView(collectionId: collectionId, existing: baseRecipe)
                }
                .alert("Couldn't save", isPresented: Binding(
                    get: { actionError != nil },
                    set: { if !$0 { actionError = nil } }
                )) {
                    Button("OK", role: .cancel) {}
                } message: {
                    Text(actionError ?? "")
                }
            } else {
                ProgressView()
            }
        }
        .task(id: recipeId) {
            load()
            try? model.repository?.recordRecipeView(recipeId: recipeId, source: "detail")
        }
    }

    @ViewBuilder
    private func headerSection(_ recipe: Recipe) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let cover = recipe.coverImagePath, !cover.isEmpty {
                AsyncImage(url: model.supabaseClient.config.coverImageURL(path: cover, width: 800)) { img in
                    img.resizable().scaledToFill()
                } placeholder: {
                    Rectangle().fill(.secondary.opacity(0.1))
                }
                .frame(maxHeight: 240)
                .clipShape(RoundedRectangle(cornerRadius: 14))
            }

            HStack(spacing: 14) {
                if let servings = recipe.servings {
                    Label(servings.formatted, systemImage: "person.2")
                        .font(.subheadline)
                }
                if let time = recipe.timeEstimate, !time.isEmpty {
                    Label(time, systemImage: "clock")
                        .font(.subheadline)
                }
                if let book = recipe.bookTitle, !book.isEmpty {
                    Label(book, systemImage: "book.closed")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }

            if let desc = recipe.description, !desc.isEmpty {
                Text(desc).font(.body).foregroundStyle(.secondary)
            }
        }
    }

    private var controlsSection: some View {
        HStack(spacing: 12) {
            Picker("Scale", selection: $scaleFactor) {
                Text("½×").tag(0.5)
                Text("1×").tag(1.0)
                Text("2×").tag(2.0)
                Text("3×").tag(3.0)
            }
            .pickerStyle(.segmented)

            Picker("Units", selection: $unitSystem) {
                Text("Original").tag(Optional<UnitSystem>.none)
                Text("Metric").tag(Optional(UnitSystem.metric))
                Text("US").tag(Optional(UnitSystem.imperial))
            }
            .pickerStyle(.segmented)
        }
    }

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

    private func ingredientsSection(_ recipe: Recipe) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Ingredients").font(.title3.bold())
            ForEach(recipe.ingredients) { ing in
                HStack(alignment: .top, spacing: 10) {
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
                        HStack(spacing: 6) {
                            if ing.isMeasured, let qty = ing.quantity {
                                Text(qty.formatted).fontWeight(.semibold)
                            }
                            if let linkedId = ing.linkedRecipeId {
                                NavigationLink(ing.name) {
                                    RecipeDetailView(recipeId: linkedId)
                                }
                            } else {
                                Text(ing.name)
                            }
                            if let prep = ing.preparation, !prep.isEmpty {
                                Text(", \(prep)").foregroundStyle(.secondary)
                            }
                        }
                        .strikethrough(checkedIngredientIds.contains(ing.id))
                        if let desc = ing.description, !desc.isEmpty {
                            Text(desc).font(.caption).foregroundStyle(.secondary)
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
                    }
                    Text(step.text).font(.body)
                    if let subs = step.subInstructions, !subs.isEmpty {
                        ForEach(subs, id: \.self) { sub in
                            Text("• \(sub)").font(.callout).foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
            }
        }
    }

    private func load() {
        guard let repo = model.repository else { return }
        if let detail = try? repo.fetchRecipeDetail(id: recipeId) {
            baseRecipe = detail.recipe
            collectionId = detail.collectionId
            isHouseholdShared = detail.isHouseholdShared
            isBodyLoaded = detail.isBodyLoaded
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
        let adapted = recipe.adapted()
        perform { _ = try model.repository?.saveRecipe(adapted, collectionId: collectionId) }
    }
}
