import CookYourBooksData
import CookYourBooksDomain
import CookYourBooksSync
import PhotosUI
import SwiftUI

struct RecipeDetailView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let recipeId: String
    /// Start "Generate AI Cover" as soon as the view appears — the screenshot
    /// driver's cover-flow shot. Everything else opens the view with `false`.
    var autoGenerateCover = false

    @State private var baseRecipe: Recipe?
    @State private var collectionId = ""
    @State private var scaleFactor: Double = 1.0
    @State private var unitSystem: UnitSystem?
    @State private var checkedIngredientIds: Set<String> = []
    @State private var tags: [RecipeTag] = []
    @State private var newTagText = ""
    @State private var houseRules: [ConversionRule] = []
    @State private var globalRules: [ConversionRule] = []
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
    /// Import items whose OCR produced this recipe (owner-scoped; online only).
    @State private var importItems: [ImportItem] = []
    @State private var showingScan = false
    /// Readable parent of an adaptation ("Adapted from …").
    @State private var parentEntry: RecipeLineageEntry?
    @State private var adaptations: [RecipeLineageEntry] = []
    /// Live ingredient → recipe link targets, keyed by ingredient id. Ingredients
    /// without an entry render as plain text (dead links are never shown).
    @State private var linkTargets: [String: IngredientLinkTarget] = [:]
    /// This recipe's own (and household co-members') cooking events.
    @State private var recipeEvents: [CookingEvent] = []
    @State private var attribution = HouseholdAttribution(currentUserId: "")
    @State private var editingEvent: RecipeCookEditTarget?
    @State private var sessionTarget: CookingTrackerView.SessionTarget?
    @State private var activeMulticookSessionId: String?
    @State private var showingCoverPicker = false
    @State private var showingRemoveCoverConfirm = false
    @State private var isGeneratingCover = false
    @State private var coverStatus: String?
    /// Set when an AI cover job is queued; drives a bounded sync poll.
    @State private var coverPollToken: UUID?
    @AppStorage(RecipeTextScale.storageKey) private var textScale: Double = 1.0

    private var canEdit: Bool { !isHouseholdShared && isBodyLoaded }

    private static let scalePresets: [(label: String, factor: Double)] = [
        ("½×", 0.5), ("1×", 1.0), ("1.5×", 1.5), ("2×", 2.0), ("3×", 3.0),
    ]

    private var displayedRecipe: Recipe? {
        baseRecipe?.forCooking(
            scale: scaleFactor, units: unitSystem,
            registry: .standard.withRules(houseRules + globalRules)
        )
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
            if autoGenerateCover { generateAICover() }
        }
        .onChange(of: model.lastSyncReport) { _, _ in load() }
        .task(id: model.isOnlineAccount) {
            guard model.isOnlineAccount else {
                globalRules = []
                return
            }
            if let rules = try? await model.supabaseClient.fetchGlobalConversionRules(), !Task.isCancelled {
                globalRules = rules
            }
        }
        .task(id: "\(recipeId)#\(model.currentOwnerId)#\(model.isOnlineAccount)") {
            await loadOnlineContext()
        }
        .task(id: CoverPollKey(token: coverPollToken, ownerId: model.currentOwnerId, recipeId: recipeId)) {
            await pollForGeneratedCover()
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
                cookingSection(base)
                if isBodyLoaded {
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
                adaptationsSection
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
        .sheet(item: $cookSheetMode, onDismiss: load) { mode in
            LogOrPlanCookSheet(mode: mode, recipeId: base.id)
        }
        .sheet(item: $editingEvent, onDismiss: load) { target in
            LogOrPlanCookSheet(mode: target.mode, existing: target.event)
        }
        .sheet(item: $sessionTarget, onDismiss: load) { target in
            CookSessionView(dateISO: target.dateISO)
        }
        .sheet(
            isPresented: Binding(
                get: { activeMulticookSessionId != nil },
                set: { if !$0 { activeMulticookSessionId = nil } }
            )
        ) {
            if let sessionId = activeMulticookSessionId {
                NavigationStack {
                    MulticookWorkspaceView(sessionId: sessionId, showCloseButton: true)
                }
                .cookingSheetSize(width: 720, height: 640)
            }
        }
        #if os(iOS)
        .fullScreenCover(isPresented: $showingScan) {
            RecipeScanSheet(items: importItems)
        }
        #else
        .sheet(isPresented: $showingScan) {
            RecipeScanSheet(items: importItems)
                .frame(minWidth: 640, idealWidth: 820, minHeight: 640, idealHeight: 900)
        }
        #endif
        .photosPicker(isPresented: $showingCoverPicker, selection: $coverItem, matching: .images)
        .confirmationDialog("Remove the cover photo?", isPresented: $showingRemoveCoverConfirm, titleVisibility: .visible) {
            Button("Remove Cover Photo", role: .destructive) { removeCover() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The recipe keeps everything else. You can add or generate a new cover any time.")
        }
        .confirmationDialog("Delete \"\(base.title)\"?", isPresented: $showingDeleteConfirm, titleVisibility: .visible) {
            Button("Delete Recipe", role: .destructive) { deleteRecipe() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes the recipe from your library on every device.")
        }
        .task(id: coverItem) {
            guard let item = coverItem else { return }
            await uploadCover(item, recipeId: base.id)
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
                        .disabled(!isBodyLoaded)
                    Button { cookSheetMode = .plan } label: { Label("Plan Meal…", systemImage: "calendar.badge.plus") }
                    Button {
                        if let created = model.quickAddToMulticook(
                            recipeId: base.id,
                            recipeTitle: base.title,
                            scaleFactor: scaleFactor
                        ) {
                            activeMulticookSessionId = created.id
                        }
                    } label: {
                        Label("Add to Multicook", systemImage: "square.stack.3d.up")
                    }
                    .disabled(!isBodyLoaded)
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
                    .disabled(!isBodyLoaded)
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

            if let source = recipe.sourceUrl, let url = URL(string: source),
               let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme), url.host() != nil {
                Link(destination: url) {
                    Label(url.host() ?? source, systemImage: "safari")
                        .font(.subheadline)
                }
            }

            if !importItems.isEmpty {
                let pageCount = importItems.reduce(0) { $0 + $1.pageCount }
                Button {
                    showingScan = true
                } label: {
                    Label(
                        "View Original Scan (\(pageCount) page\(pageCount == 1 ? "" : "s"))",
                        systemImage: "doc.viewfinder"
                    )
                    .font(.subheadline)
                }
                .buttonStyle(.borderless)
                .help("See the original photo(s) that this recipe was imported from")
            }

            if let parent = parentEntry {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.triangle.branch").foregroundStyle(.secondary)
                    Text("Adapted from").foregroundStyle(.secondary)
                    Button(parent.title) { openRecipeId = parent.id }
                        .buttonStyle(.borderless)
                        .lineLimit(1)
                }
                .font(.subheadline)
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
            RemoteCoverImage(path: cover, width: 900) {
                Rectangle().fill(.secondary.opacity(0.1))
            }
            .frame(maxWidth: .infinity, maxHeight: 260)
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .overlay(alignment: .bottomTrailing) {
                if canChangeCover { coverMenu(hasCover: true) }
            }
        } else if canChangeCover {
            coverMenu(hasCover: false)
        }
        if let coverStatus {
            Label(coverStatus, systemImage: "sparkles")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    /// Cover actions (web `RecipeCoverImageEditor`): upload / replace, remove,
    /// or generate one with AI (`cover_jobs_enqueue` + `cover_kick`).
    private func coverMenu(hasCover: Bool) -> some View {
        let busy = isUploadingCover || isGeneratingCover
        return Menu {
            Button {
                showingCoverPicker = true
            } label: {
                Label(hasCover ? "Change Cover Photo" : "Add Cover Photo", systemImage: "camera")
            }
            Button {
                generateAICover()
            } label: {
                Label("Generate AI Cover", systemImage: "sparkles")
            }
            if hasCover {
                Button(role: .destructive) {
                    showingRemoveCoverConfirm = true
                } label: {
                    Label("Remove Cover Photo", systemImage: "trash")
                }
            }
        } label: {
            if busy {
                ProgressView().padding(8)
            } else {
                Label(hasCover ? "Cover" : "Add Cover Photo", systemImage: hasCover ? "photo.badge.plus" : "camera")
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(.ultraThinMaterial, in: Capsule())
            }
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .fixedSize()
        .padding(10)
        .disabled(busy)
        .accessibilityLabel("Cover options")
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
                if let baseServings = base.servings?.amount,
                   baseServings.isFinite, baseServings > 0, (200 / baseServings).isFinite,
                   (baseServings * 3).isFinite {
                    let maxServings = max(200, baseServings * 3)
                    Stepper(value: Binding(
                        get: { min(maxServings, max(1, (baseServings * scaleFactor).rounded())) },
                        set: {
                            let factor = $0 / baseServings
                            if factor.isFinite, factor > 0 { scaleFactor = factor }
                        }
                    ), in: 1...maxServings, step: 1) {
                        Text("Servings: \(Quantity.formatNumber(displayedRecipe?.servings?.amount ?? baseServings))")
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
                            if let target = linkTargets[ing.id] {
                                RecipeIngredientLinkButton(name: ing.name, target: target) {
                                    openRecipeId = target.recipeId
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
                        ForEach(Array(subs.enumerated()), id: \.offset) { _, sub in
                            Text("• \(sub)").font(RecipeTextScale.font(textScale, relative: 0.9)).foregroundStyle(.secondary)
                        }
                    }
                    if expandedSimplified.contains(step.id), let simplified = step.simplifiedSteps {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(Array(simplified.enumerated()), id: \.offset) { _, sub in
                                HStack(alignment: .firstTextBaseline) {
                                    Text("→ \(sub.text)").font(RecipeTextScale.font(textScale, relative: 0.9))
                                    if let d = sub.durationSec, (1...CookingDurationParser.maximumSeconds).contains(d) {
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

    // MARK: Cooking (web `CookingPanel` + `CookingHistoryPanel`)

    private func cookingSection(_ base: Recipe) -> some View {
        let today = CookingDay.todayISO
        let upcoming = recipeEvents
            .filter { $0.status == .planned && $0.eventDate >= today }
            .sorted { $0.eventDate < $1.eventDate }
        let history = recipeEvents
            .filter { !($0.status == .planned && $0.eventDate >= today) }
            .sorted { $0.eventDate > $1.eventDate }
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text("Cooking").font(.title3.bold())
                Spacer()
                Button {
                    cookSheetMode = .log
                } label: {
                    Label("I Made This", systemImage: "checkmark.seal")
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
                .disabled(!isBodyLoaded)
                Button {
                    cookSheetMode = .plan
                } label: {
                    Label("Plan Meal", systemImage: "calendar.badge.plus")
                }
                .buttonStyle(.bordered)
            }
            .controlSize(.small)

            if recipeEvents.isEmpty {
                Text("No cooks logged yet. Use “I Made This” to start your record.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            if !upcoming.isEmpty {
                cookingGroup(title: "Upcoming (\(upcoming.count))", events: upcoming)
            }
            if !history.isEmpty {
                cookingGroup(title: "History (\(history.count))", events: history)
            }
        }
    }

    private func cookingGroup(title: String, events: [CookingEvent]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            VStack(spacing: 0) {
                ForEach(Array(events.enumerated()), id: \.element.id) { index, event in
                    if index > 0 { Divider() }
                    RecipeCookEntryRow(
                        event: event,
                        attributedTo: attribution.label(for: event.ownerId),
                        canEdit: isOwnedEvent(event),
                        onOpen: { openCookEntry(event) },
                        onEdit: { mode in editingEvent = RecipeCookEditTarget(event: event, mode: mode) },
                        onOpenSession: { sessionTarget = CookingTrackerView.SessionTarget(dateISO: event.eventDate) }
                    )
                }
            }
            .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
        }
    }

    private func isOwnedEvent(_ event: CookingEvent) -> Bool {
        event.ownerId == model.currentOwnerId && event.sharedWithHouseholdId == nil
    }

    /// Planned → the day's cook session; cooked → edit our own entry.
    private func openCookEntry(_ event: CookingEvent) {
        if event.status == .planned {
            sessionTarget = CookingTrackerView.SessionTarget(dateISO: event.eventDate)
        } else if isOwnedEvent(event) {
            editingEvent = RecipeCookEditTarget(event: event, mode: .log)
        }
    }

    // MARK: Adaptations

    @ViewBuilder
    private var adaptationsSection: some View {
        if !adaptations.isEmpty {
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                Text("Adaptations (\(adaptations.count))").font(.title3.bold())
                VStack(spacing: 0) {
                    ForEach(Array(adaptations.enumerated()), id: \.element.id) { index, child in
                        if index > 0 { Divider() }
                        Button {
                            openRecipeId = child.id
                        } label: {
                            HStack {
                                Label(child.title, systemImage: "arrow.triangle.branch")
                                    .foregroundStyle(Color.primary)
                                if !child.hasContent {
                                    Text("placeholder").font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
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
            baseRecipe = nil
            notFound = true
        }
        tags = (try? repo.listTags(forRecipeId: recipeId)) ?? []
        houseRules = (try? repo.listHouseConversionRules(ownerId: model.currentOwnerId)) ?? []
        loadRelated(repo)
    }

    /// Lineage, ingredient links and this recipe's cooking events (all local reads).
    private func loadRelated(_ repo: LibraryRepository) {
        let ownerId = model.currentOwnerId
        attribution.currentUserId = ownerId
        guard let base = baseRecipe else {
            parentEntry = nil
            adaptations = []
            linkTargets = [:]
            recipeEvents = []
            return
        }
        // Visibility is scoped to the *active* household so cached rows from
        // a previous household never surface as lineage or link targets.
        let householdId = model.session?.householdId
        parentEntry = base.parentRecipeId.flatMap {
            try? repo.fetchLineageEntry(recipeId: $0, ownerId: ownerId, householdId: householdId)
        }
        adaptations = (try? repo.listChildAdaptations(
            parentRecipeId: base.id, ownerId: ownerId, householdId: householdId
        )) ?? []
        // Dynamic resolution on load: fills same-collection auto-links, drops dead
        // targets, flags placeholders. Display-only — never written here (the
        // editor's save path persists links; co-members' recipes are read-only).
        linkTargets = (try? repo.resolveRecipeIngredientLinks(
            recipe: base, collectionId: collectionId, ownerId: ownerId, householdId: householdId
        ))?.targets ?? [:]
        recipeEvents = ((try? repo.listCookingEvents(ownerId: ownerId)) ?? []).filter { $0.recipeId == base.id }
    }

    /// Online-only context: original scan pages + household member names.
    private func loadOnlineContext() async {
        guard model.isOnlineAccount else {
            importItems = []
            attribution.memberNames = [:]
            return
        }
        let fetchedItems = try? await model.supabaseClient.fetchImportItemsForRecipe(recipeId: recipeId)
        guard !Task.isCancelled else { return }
        importItems = fetchedItems ?? []
        let names = await model.loadHouseholdMemberNames()
        guard !Task.isCancelled else { return }
        attribution.memberNames = names
    }

    private func generateAICover() {
        guard model.isOnlineAccount, !isGeneratingCover else { return }
        isGeneratingCover = true
        coverStatus = nil
        let client = model.supabaseClient
        let id = recipeId
        let ownerId = model.currentOwnerId
        Task {
            defer { isGeneratingCover = false }
            do {
                let queued = try await client.generateRecipeCover(recipeId: id)
                // The account or recipe may have changed while the enqueue
                // was in flight; don't start polling on someone else's view.
                guard model.currentOwnerId == ownerId, recipeId == id else { return }
                coverStatus = queued > 0
                    ? "Generating cover… it will appear here once the worker finishes."
                    : "A cover is already being generated for this recipe."
                coverPollToken = UUID()
            } catch {
                actionError = error.localizedDescription
            }
        }
    }

    /// The worker stamps `cover_image_path` server-side; pull a few times
    /// (bounded, cancelled when the view goes away) until it lands.
    /// Keyed by job token + account + recipe so an account switch or
    /// navigation cancels the loop, and a finished loop (token cleared)
    /// never restarts on the next appearance.
    private func pollForGeneratedCover() async {
        guard let token = coverPollToken else { return }
        let ownerId = model.currentOwnerId
        let id = recipeId
        let before = baseRecipe?.coverImagePath
        defer {
            // Clear only our own token — a newer enqueue owns a newer one.
            if coverPollToken == token { coverPollToken = nil }
        }
        for _ in 0..<8 {
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            guard !Task.isCancelled, model.currentOwnerId == ownerId, recipeId == id else { return }
            await model.syncNow()
            guard !Task.isCancelled, model.currentOwnerId == ownerId, recipeId == id else { return }
            load()
            if baseRecipe?.coverImagePath != before {
                coverStatus = nil
                return
            }
        }
        coverStatus = nil
    }

    /// Clear the cover (local-first save + push). The storage object is
    /// deliberately NOT deleted here: the push may still fail (leaving the
    /// server pointing at a deleted object), and this device can't see every
    /// fork/copy that might reference the same path. Orphan cleanup belongs
    /// server-side after the recipe update commits.
    private func removeCover() {
        guard canEdit, let repo = model.repository else { return }
        do {
            guard let current = try repo.fetchRecipeDetail(id: recipeId),
                  current.isBodyLoaded, !current.isHouseholdShared else {
                actionError = "This recipe is no longer available to edit."
                return
            }
            guard let path = current.recipe.coverImagePath, !path.isEmpty else { return }
            var fields = RecipeFields(current.recipe)
            fields.coverImagePath = nil
            try repo.saveRecipe(fields.recipe, collectionId: current.collectionId)
            model.syncCookingChanges()
            load()
        } catch {
            actionError = error.localizedDescription
        }
    }

    /// Runs a local write, surfacing repository refusals (read-only household content,
    /// body still downloading) instead of silently swallowing them.
    private func perform(_ write: () throws -> Void) {
        do {
            try write()
        } catch {
            actionError = error.localizedDescription
        }
        model.syncCookingChanges()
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
        var fields = RecipeFields(recipe.duplicatedForCopy())
        fields.title = "\(recipe.title) (adaptation)"
        fields.parentRecipeId = recipe.id
        fields.notes = nil
        fields.coverImagePath = nil
        let adapted = fields.recipe
        do {
            try repo.saveRecipe(adapted, collectionId: collectionId)
            model.syncCookingChanges()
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
            model.syncCookingChanges()
            dismiss()
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func uploadCover(_ item: PhotosPickerItem, recipeId: String) async {
        guard canEdit, !isUploadingCover, let repo = model.repository else { return }
        isUploadingCover = true
        let ownerId = model.currentOwnerId
        defer {
            isUploadingCover = false
            if coverItem == item { coverItem = nil }
        }
        do {
            guard let raw = try await item.loadTransferable(type: Data.self),
                  let full = RecipeImageEncoding.jpeg(from: raw, maxPixelSize: RecipeImageEncoding.coverMaxEdge)
            else {
                actionError = "That image couldn't be read."
                return
            }
            try Task.checkCancellation()
            let thumb = RecipeImageEncoding.jpeg(from: raw, maxPixelSize: RecipeImageEncoding.thumbMaxEdge)
            let path = try await model.supabaseClient.uploadRecipeCover(
                recipeId: recipeId, imageData: full, thumbnailData: thumb
            )
            try Task.checkCancellation()
            guard ownerId == model.currentOwnerId,
                  let current = try repo.fetchRecipeDetail(id: recipeId),
                  current.isBodyLoaded, !current.isHouseholdShared else {
                actionError = "This recipe is no longer available to edit."
                return
            }
            var fields = RecipeFields(current.recipe)
            fields.coverImagePath = path
            try repo.saveRecipe(fields.recipe, collectionId: current.collectionId)
            model.syncCookingChanges()
            load()
        } catch {
            if !Task.isCancelled { actionError = "Cover upload failed: \(error.localizedDescription)" }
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
        .cookingSheetSize(width: 420, height: 440)
    }

    private func commit() {
        guard let repo = model.repository, let destinationId,
              destinations.contains(where: { $0.id == destinationId }) else { return }
        do {
            guard let source = try repo.fetchRecipeDetail(id: recipe.id), source.isBodyLoaded else {
                errorMessage = "The recipe is no longer available."
                return
            }
            switch action {
            case .move:
                guard canMove, !source.isHouseholdShared else { return }
                try repo.moveRecipe(recipeId: recipe.id, toCollectionId: destinationId)
                model.syncCookingChanges()
                dismiss()
                onDone(nil)
            case .copy:
                let copy = source.recipe.duplicatedForCopy()
                try repo.saveRecipe(copy, collectionId: destinationId)
                model.syncCookingChanges()
                dismiss()
                onDone(copy.id)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

// MARK: - Ingredient cross-reference link

/// An ingredient linked to another recipe. Placeholder targets (a TOC stub with
/// no ingredients/steps yet) render muted with a dashed underline so they read
/// as "not imported yet" rather than as a full recipe.
private struct RecipeIngredientLinkButton: View {
    let name: String
    let target: IngredientLinkTarget
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(name)
                    .underline(target.isPlaceholder, pattern: .dash, color: Color.secondary)
                Image(systemName: target.isPlaceholder ? "doc.badge.ellipsis" : "link")
                    .font(.caption)
            }
            .foregroundStyle(target.isPlaceholder ? Color.secondary : Color.orange)
        }
        .buttonStyle(.plain)
        .help(target.isPlaceholder
            ? "\(target.title) — placeholder, not imported yet"
            : "Open \(target.title)")
        .accessibilityLabel(name)
        .accessibilityHint(target.isPlaceholder
            ? "Opens \(target.title), a placeholder recipe that hasn't been imported yet"
            : "Opens \(target.title)")
    }
}

// MARK: - Cooking history row

struct RecipeCookEditTarget: Identifiable {
    let event: CookingEvent
    let mode: LogOrPlanCookSheet.Mode
    var id: String { event.id + mode.rawValue }
}

/// One past or planned cook on the recipe page (web `CookEntryCard`): date,
/// meal slot, who, notes, adjustments and photos.
private struct RecipeCookEntryRow: View {
    let event: CookingEvent
    let attributedTo: String
    let canEdit: Bool
    let onOpen: () -> Void
    let onEdit: (LogOrPlanCookSheet.Mode) -> Void
    let onOpenSession: () -> Void

    private var isPlanned: Bool { event.status == .planned }

    var body: some View {
        Button(action: onOpen) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Image(systemName: isPlanned ? "calendar" : "checkmark.seal.fill")
                        .foregroundStyle(isPlanned ? Color.blue : Color.orange)
                    Text(CookingDay.display(event.eventDate)).font(.subheadline.weight(.semibold))
                    if let slot = event.mealSlot {
                        Label(slot.label, systemImage: slot.symbol)
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    Spacer(minLength: 0)
                    Label(attributedTo, systemImage: attributedTo == "You" ? "person" : "person.2")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if let note = event.occasionNote, !note.isEmpty {
                    Text(note).font(.callout)
                }
                if let notes = event.notes, !notes.isEmpty {
                    Text(notes).font(.callout).foregroundStyle(.secondary).lineLimit(4)
                }
                if !event.adjustments.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(event.adjustments.prefix(4).enumerated()), id: \.offset) { _, adj in
                            Label(adj.summary, systemImage: adj.symbol)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        if event.adjustments.count > 4 {
                            Text("+\(event.adjustments.count - 4) more adjustments")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                    }
                }
                if !event.photoPaths.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(event.photoPaths, id: \.self) { path in
                                CookingPhotoThumb(path: path, size: 64)
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            if isPlanned {
                Button("Open Cook Session", systemImage: "flame", action: onOpenSession)
            }
            if canEdit {
                if isPlanned {
                    Button("Mark as Cooked…", systemImage: "checkmark.seal") { onEdit(.log) }
                    Button("Edit Plan…", systemImage: "pencil") { onEdit(.plan) }
                } else {
                    Button("Edit Entry…", systemImage: "pencil") { onEdit(.log) }
                }
            }
        }
    }
}

// MARK: - Original scan viewer (web `RecipeScanDialog`)

/// Full-screen, zoomable view of every scanned page (primary + merged-in
/// extras, in page order) that produced this recipe.
struct RecipeScanSheet: View {
    @Environment(\.dismiss) private var dismiss
    let items: [ImportItem]

    @State private var index = 0

    private struct Page: Hashable {
        let path: String
        let thumbPath: String?
        let pageIndex: Int
        let itemId: String
        let sub: Int
    }

    private var pages: [Page] {
        items.flatMap { item in
            ([item.storagePath] + item.extraStoragePaths).enumerated().compactMap { sub, path -> Page? in
                guard !path.isEmpty else { return nil }
                return Page(path: path, thumbPath: sub == 0 ? item.thumbPath : nil,
                            pageIndex: item.pageIndex, itemId: item.id, sub: sub)
            }
        }
    }

    var body: some View {
        let pages = pages
        NavigationStack {
            VStack(spacing: 0) {
                if pages.isEmpty {
                    ContentUnavailableView("No scanned pages", systemImage: "doc.viewfinder")
                } else {
                    let current = pages[min(max(index, 0), pages.count - 1)]
                    ImportZoomableContainer(resetID: current) {
                        ImportStorageThumbnail(path: current.path, fits: true)
                    }
                    .background(Color.black)
                    .clipped()

                    pager(pages: pages, current: current)
                }
            }
            .navigationTitle("Original Scan (\(pages.count) page\(pages.count == 1 ? "" : "s"))")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private func pager(pages: [Page], current: Page) -> some View {
        VStack(spacing: 8) {
            HStack {
                Button {
                    index = max(0, index - 1)
                } label: {
                    Label("Previous Page", systemImage: "chevron.left").labelStyle(.iconOnly)
                }
                .disabled(index <= 0)
                .keyboardShortcut(.leftArrow, modifiers: [])
                Spacer()
                VStack(spacing: 2) {
                    Text("Page \(index + 1) of \(pages.count)").font(.subheadline.weight(.semibold))
                    Text("Scan page \(current.pageIndex + 1)\(current.sub > 0 ? " · part \(current.sub + 1)" : "") · pinch or double-tap to zoom")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    index = min(pages.count - 1, index + 1)
                } label: {
                    Label("Next Page", systemImage: "chevron.right").labelStyle(.iconOnly)
                }
                .disabled(index >= pages.count - 1)
                .keyboardShortcut(.rightArrow, modifiers: [])
            }
            .buttonStyle(.bordered)

            if pages.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(Array(pages.enumerated()), id: \.element) { i, page in
                            Button {
                                index = i
                            } label: {
                                ImportStorageThumbnail(path: page.thumbPath ?? page.path)
                                    .frame(width: 48, height: 64)
                                    .clipShape(RoundedRectangle(cornerRadius: 6))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 6)
                                            .stroke(i == index ? Color.orange : Color.clear, lineWidth: 2)
                                    )
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Page \(i + 1)")
                        }
                    }
                    .padding(.horizontal, 2)
                }
            }
        }
        .padding()
        .background(.bar)
    }
}

/// `.task(id:)` identity for recipe-cover polling: job token + account + recipe.
private struct CoverPollKey: Hashable {
    let token: UUID?
    let ownerId: String
    let recipeId: String
}
