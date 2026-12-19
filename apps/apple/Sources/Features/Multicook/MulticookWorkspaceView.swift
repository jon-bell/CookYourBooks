import CookYourBooksData
import CookYourBooksDomain
import CookYourBooksSync
import SwiftUI

enum MulticookColors {
    static let palette: [Color] = [.orange, .blue, .green, .purple, .pink, .teal]

    static func color(for index: Int) -> Color {
        let safe = ((index % palette.count) + palette.count) % palette.count
        return palette[safe]
    }
}

/// Full native SwiftUI Multicook workspace (iOS 17+ & macOS 14+):
/// - Prep & Overlay (shared-first consolidated ingredients, bowls & equipment counts, oven conflicts)
/// - Overlaid Steps (phase-interleaved timeline OR optional AI Master Plan, inline timers, shared ingredient refs)
/// - By Recipe (per-recipe checklists + 1-tap Cook Mode sharing the same `CookTimerStore`)
struct MulticookWorkspaceView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    let sessionId: String
    var showCloseButton: Bool = false

    private enum WorkspaceTab: String, CaseIterable, Identifiable {
        case prep = "Prep & Overlay"
        case steps = "Overlaid Steps"
        case recipes = "By Recipe"
        var id: String { rawValue }
    }

    @State private var session: MulticookSession?
    @State private var recipesById: [String: Recipe] = [:]
    @State private var linkedTitlesById: [String: String] = [:]
    @State private var houseRules: [ConversionRule] = []
    @State private var globalRules: [ConversionRule] = []

    @State private var tab: WorkspaceTab = .prep
    @State private var onlySharedIngredients = false
    @State private var useAIPlan = false
    @State private var timers = CookTimerStore()

    @State private var showingRecipePicker = false
    @State private var showingAddTimer = false
    @State private var showingPlanDetails = false
    @State private var showingAIGenerator = false
    @State private var showingMarkAll = false
    @State private var cookModeRecipe: Recipe?

    @State private var aiNote = ""
    @State private var aiJobId: String?
    @State private var isGeneratingAI = false
    @State private var aiTask: Task<Void, Never>?
    @State private var errorMessage: String?

    @AppStorage(RecipeTextScale.storageKey) private var textScale: Double = 1.0

    private var isReadOnly: Bool {
        guard let session else { return true }
        return session.ownerId != model.currentOwnerId || session.sharedWithHouseholdId != nil
    }

    private var registry: ConversionRegistry {
        ConversionRegistry.standard.withRules(houseRules + globalRules)
    }

    private var overlay: MulticookOverlayResult {
        guard let session else {
            return MulticookEngine.buildOverlay(entries: [], recipesById: [:], registry: registry)
        }
        return MulticookEngine.buildOverlay(
            entries: session.recipes,
            recipesById: recipesById,
            registry: registry
        )
    }

    private var unavailableRecipeIds: [String] {
        guard let session else { return [] }
        return session.recipes.map(\.recipeId).filter { recipesById[$0] == nil }
    }

    private var pendingFinishCount: Int {
        overlay.preparedRecipes.filter { $0.entry.alreadyCooked != true && $0.entry.loggedCooked != true }.count
    }

    private struct PhaseRun: Identifiable {
        let id: String
        let phase: MulticookPhase
        let steps: [OverlayStep]
    }

    private var deterministicPhaseRuns: [PhaseRun] {
        var runs: [(phase: MulticookPhase, steps: [OverlayStep])] = []
        for step in overlay.timeline {
            if let last = runs.last, last.phase == step.phase {
                runs[runs.count - 1].steps.append(step)
            } else {
                runs.append((phase: step.phase, steps: [step]))
            }
        }
        return runs.enumerated().map { idx, run in
            PhaseRun(id: "\(run.phase.rawValue)-\(idx)", phase: run.phase, steps: run.steps)
        }
    }

    private var aiPlanStale: Bool {
        guard let session, session.aiPlan != nil, let fp = session.aiPlanFingerprint, !fp.isEmpty else {
            return false
        }
        return fp != overlay.fingerprint
    }

    private var displayTitle: String {
        if let t = session?.title, !t.isEmpty { return t }
        let titles = overlay.preparedRecipes.prefix(2).map(\.recipe.title)
        return titles.isEmpty ? "Multicook" : titles.joined(separator: " + ")
    }

    var body: some View {
        VStack(spacing: 12) {
            if let session {
                if overlay.preparedRecipes.isEmpty {
                    VStack(spacing: 12) {
                        unavailableRecipesBanner(session)
                            .padding(.horizontal)
                        ContentUnavailableView(
                            unavailableRecipeIds.isEmpty ? "No Recipes Selected" : "Recipes Unavailable",
                            systemImage: "fork.knife.circle",
                            description: Text(
                                unavailableRecipeIds.isEmpty
                                    ? "Pick 2 or more recipes to overlay shared ingredients, bowls, and cooking steps."
                                    : "Selected recipes could not be loaded yet. Remove them or pick other recipes."
                            )
                        )
                        if !isReadOnly {
                            Button {
                                showingRecipePicker = true
                            } label: {
                                Label("Pick Recipes", systemImage: "plus.circle.fill")
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.orange)
                        }
                    }
                } else {
                    Picker("View", selection: $tab) {
                        ForEach(WorkspaceTab.allCases) { item in
                            Text(item.rawValue).tag(item)
                        }
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal)

                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            sessionHeaderBar(session)
                            unavailableRecipesBanner(session)
                            linkedSuggestionsBar(session)
                            conflictsSection
                            aiStatusBanner(session)

                            switch tab {
                            case .prep:
                                prepOverlaySection(session)
                            case .steps:
                                overlaidStepsSection(session)
                            case .recipes:
                                byRecipeSection(session)
                            }
                        }
                        .padding(.horizontal)
                        .padding(.bottom, 12)
                    }
                }
            } else {
                ProgressView("Loading Multicook…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            CookTimersBar(store: timers)
                .padding(.horizontal)
        }
        .padding(.vertical, 8)
        .navigationTitle(displayTitle)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar { toolbarContent }
        .sheet(isPresented: $showingRecipePicker) {
            RecipeLinkPickerSheet(
                title: "Multicook Recipes",
                preselectedIds: Set(session?.recipes.map(\.recipeId) ?? [])
            ) { picked in
                applyPickedRecipes(picked)
            }
        }
        .sheet(isPresented: $showingAddTimer) {
            AddCookTimerSheet { label, secs in timers.add(label: label, seconds: secs) }
        }
        .sheet(isPresented: $showingPlanDetails) {
            if let session {
                MulticookDetailsSheet(session: session) { updated in
                    persist(updated)
                }
            }
        }
        .sheet(isPresented: $showingAIGenerator) {
            aiGeneratorSheet
        }
        .sheet(item: $cookModeRecipe) { recipe in
            CookModeView(recipe: recipe, timerStore: timers, allowsLogging: false)
        }
        .confirmationDialog(
            pendingFinishCount > 0
                ? "Finish & log \(pendingFinishCount) recipe\(pendingFinishCount == 1 ? "" : "s") as cooked?"
                : "Mark this Multicook session completed?",
            isPresented: $showingMarkAll,
            titleVisibility: .visible
        ) {
            Button(pendingFinishCount > 0 ? "Finish & Log All Cooked" : "Complete Session") {
                finishAndLogAllCooked()
            }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Multicook", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
        .modifier(CookIdleTimerModifier())
        .task(id: sessionId) {
            load()
            if session?.aiPlan != nil { useAIPlan = true }
        }
        .task(id: model.isOnlineAccount) {
            guard model.isOnlineAccount else { globalRules = []; return }
            if let rules = try? await model.supabaseClient.fetchGlobalConversionRules(), !Task.isCancelled {
                globalRules = rules
            }
        }
        .onChange(of: model.lastSyncReport) { _, _ in load() }
        .onDisappear {
            timers.stop()
            aiTask?.cancel()
        }
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        if showCloseButton {
            ToolbarItem(placement: .cancellationAction) {
                Button("Close") { dismiss() }
            }
        }
        ToolbarItemGroup(placement: .primaryAction) {
            if !isReadOnly {
                Button {
                    showingRecipePicker = true
                } label: {
                    Label("Add Recipes", systemImage: "plus")
                }
            }
            Button {
                showingAddTimer = true
            } label: {
                Label("Add Timer", systemImage: "timer")
            }
            Menu {
                if !isReadOnly {
                    Button {
                        showingPlanDetails = true
                    } label: {
                        Label("Plan Details…", systemImage: "calendar.badge.clock")
                    }
                    if model.isOnlineAccount && !overlay.preparedRecipes.isEmpty {
                        Button {
                            showingAIGenerator = true
                        } label: {
                            Label(
                                session?.aiPlan == nil ? "Generate AI Cook Plan…" : "Regenerate AI Cook Plan…",
                                systemImage: "sparkles"
                            )
                        }
                        .disabled(isGeneratingAI)
                    }
                    if session?.status != .completed && !overlay.preparedRecipes.isEmpty {
                        Divider()
                        Button {
                            showingMarkAll = true
                        } label: {
                            Label(
                                pendingFinishCount > 0 ? "Finish & Log All Cooked" : "Complete Session",
                                systemImage: "checkmark.seal.fill"
                            )
                        }
                        .disabled(!unavailableRecipeIds.isEmpty)
                    } else if session?.status == .completed {
                        Divider()
                        Button {
                            if let s = session {
                                let resetEntries = s.recipes.map {
                                    MulticookRecipeEntry(
                                        recipeId: $0.recipeId,
                                        scaleFactor: $0.scaleFactor,
                                        unitSystem: $0.unitSystem,
                                        colorIndex: $0.colorIndex
                                    )
                                }
                                persist(s.updating(status: .active, recipes: resetEntries, progressState: .empty))
                            }
                        } label: {
                            Label("Cook Again", systemImage: "arrow.counterclockwise")
                        }
                    }
                }
                Divider()
                Button("Larger Text") { textScale = RecipeTextScale.larger(textScale) }
                Button("Smaller Text") { textScale = RecipeTextScale.smaller(textScale) }
            } label: {
                Label("Options", systemImage: "ellipsis.circle")
            }
        }
    }

    // MARK: - Header & Banners

    private func sessionHeaderBar(_ session: MulticookSession) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Label("\(overlay.preparedRecipes.count) recipes", systemImage: "fork.knife")
                Text("·")
                Label("\(overlay.sharedIngredientCount) shared", systemImage: "square.stack.3d.up")
                if overlay.totalBowlCount > 0 {
                    Text("·")
                    Label("\(overlay.totalBowlCount) bowls", systemImage: "tray.full")
                }
                Text("·")
                Text("~\(overlay.totalEstimatedMinutes)m")
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            if let date = session.plannedDate {
                HStack(spacing: 6) {
                    Label(CookingDay.display(date), systemImage: "calendar")
                    if let slot = session.mealSlot {
                        Label(slot.label, systemImage: slot.symbol)
                    }
                    if let serve = session.targetServeTime, !serve.isEmpty {
                        Label("Serve \(serve)", systemImage: "clock")
                    }
                }
                .font(.caption)
                .foregroundStyle(.orange)
            }

            // Recipe chips with per-recipe scale picker
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(overlay.preparedRecipes) { item in
                        let c = MulticookColors.color(for: item.entry.colorIndex)
                        HStack(spacing: 6) {
                            Circle().fill(c).frame(width: 8, height: 8)
                            Text(item.recipe.title)
                                .font(.caption.weight(.medium))
                                .lineLimit(1)
                            if !isReadOnly {
                                Menu {
                                    ForEach([0.5, 1.0, 1.5, 2.0, 3.0], id: \.self) { factor in
                                        Button("\(Quantity.formatNumber(factor))×") {
                                            persist(session.updatingRecipe(item.recipe.id, scaleFactor: factor))
                                        }
                                    }
                                    Divider()
                                    Button("Original Units") {
                                        persist(session.updatingRecipe(item.recipe.id, unitSystem: .some(nil)))
                                    }
                                    Button("US / Imperial") {
                                        persist(session.updatingRecipe(item.recipe.id, unitSystem: .some(.imperial)))
                                    }
                                    Button("Metric") {
                                        persist(session.updatingRecipe(item.recipe.id, unitSystem: .some(.metric)))
                                    }
                                    Divider()
                                    Button("Remove", role: .destructive) {
                                        persist(session.removingRecipe(item.recipe.id))
                                    }
                                } label: {
                                    Text("\(Quantity.formatNumber(item.entry.scaleFactor))×")
                                        .font(.caption2.bold())
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 2)
                                        .background(c.opacity(0.18), in: Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color.secondary.opacity(0.1), in: Capsule())
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func unavailableRecipesBanner(_ session: MulticookSession) -> some View {
        if !unavailableRecipeIds.isEmpty {
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Text("\(unavailableRecipeIds.count) selected recipe\(unavailableRecipeIds.count == 1 ? " is" : "s are") unavailable or not downloaded yet.")
                    .font(.caption)
                Spacer()
                if !isReadOnly {
                    Button("Remove") {
                        var next = session
                        for id in unavailableRecipeIds {
                            next = next.removingRecipe(id)
                        }
                        persist(next)
                    }
                    .font(.caption)
                    .buttonStyle(.bordered)
                    .tint(.orange)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
        }
    }

    @ViewBuilder
    private func linkedSuggestionsBar(_ session: MulticookSession) -> some View {
        if !isReadOnly && !overlay.linkedSuggestions.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text("Linked sub-recipes").font(.caption.bold()).foregroundStyle(.orange)
                CookChipFlow(items: overlay.linkedSuggestions) { s in
                    Button {
                        persist(session.addingRecipe(s.linkedRecipeId))
                    } label: {
                        Label(
                            "Add \(linkedTitlesById[s.linkedRecipeId] ?? s.ingredientName)",
                            systemImage: "plus.circle"
                        )
                        .font(.caption)
                    }
                    .buttonStyle(.bordered)
                    .tint(.orange)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
        }
    }

    @ViewBuilder
    private var conflictsSection: some View {
        if !overlay.conflicts.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(overlay.conflicts) { conflict in
                    let tint: Color = conflict.severity == .warning ? .orange : .green
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: conflict.severity == .warning ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                            .foregroundStyle(tint)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(conflict.title).font(.subheadline.bold())
                            Text(conflict.detail).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                }
            }
        }
    }

    @ViewBuilder
    private func aiStatusBanner(_ session: MulticookSession) -> some View {
        if isGeneratingAI {
            HStack(spacing: 10) {
                ProgressView()
                Text("Generating AI Cook Plan…")
                    .font(.caption.weight(.medium))
                Spacer()
                if let jobId = aiJobId {
                    Button("Cancel") { cancelAIPlan(jobId: jobId) }
                        .font(.caption)
                        .buttonStyle(.borderless)
                }
            }
            .padding(10)
            .background(Color.purple.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
        } else if aiPlanStale {
            HStack {
                Label("Recipes or scales changed since AI plan was generated.", systemImage: "sparkles")
                    .font(.caption)
                Spacer()
                if !isReadOnly && model.isOnlineAccount {
                    Button("Refresh") { showingAIGenerator = true }
                        .font(.caption)
                        .buttonStyle(.bordered)
                        .tint(.purple)
                }
            }
            .padding(10)
            .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
        }
    }

    // MARK: - Tab 1: Prep & Overlay

    private func prepOverlaySection(_ session: MulticookSession) -> some View {
        let checkedMise = Set(session.progressState.checkedMiseKeys)
        let checkedEquip = Set(session.progressState.checkedEquipmentKeys)
        let displayedIngredients = onlySharedIngredients
            ? overlay.ingredients.filter(\.isShared)
            : overlay.ingredients

        return VStack(alignment: .leading, spacing: 18) {
            // Bowls & Equipment Rollup
            if !overlay.equipment.isEmpty || !(session.aiPlan?.vesselPlan.isEmpty ?? true) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Bowls & Equipment")
                        .font(.headline)
                    if let aiVessels = session.aiPlan?.vesselPlan, !aiVessels.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Label("AI Vessel & Reuse Plan", systemImage: "sparkles")
                                .font(.caption.bold())
                                .foregroundStyle(.purple)
                            ForEach(aiVessels) { v in
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("\(v.count)× \(v.size.map { "\($0) " } ?? "")\(v.name)")
                                        .font(.subheadline.weight(.medium))
                                    if let note = v.reuseNote {
                                        Text(note).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.purple.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                    }

                    ForEach(overlay.equipment) { item in
                        let checked = checkedEquip.contains(item.key)
                        Button {
                            if !isReadOnly { persist(session.togglingProgress(.equipment, key: item.key)) }
                        } label: {
                            HStack(alignment: .top, spacing: 10) {
                                Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(checked ? .orange : .secondary)
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 6) {
                                        Text("\(item.recommendedCount > 1 ? "\(item.recommendedCount)× " : "")\(item.name)")
                                            .font(RecipeTextScale.font(textScale, weight: .medium))
                                            .strikethrough(checked)
                                            .foregroundStyle(checked ? .secondary : .primary)
                                        if item.isShared {
                                            Text("\(item.recipeIds.count) recipes")
                                                .font(.caption2)
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(Color.secondary.opacity(0.15), in: Capsule())
                                        }
                                    }
                                    if !item.sizeBreakdown.isEmpty {
                                        Text(item.sizeBreakdown.map { "\($0.count) \($0.size)" }.joined(separator: " · "))
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    if let notes = item.notes {
                                        Text(notes).font(.caption).foregroundStyle(.orange)
                                    }
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(10)
                            .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            // Shared-First Ingredient Overlay
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Mise en Place · Ingredients Overlay")
                        .font(.headline)
                    Spacer()
                    Toggle("Shared only (\(overlay.sharedIngredientCount))", isOn: $onlySharedIngredients)
                        .toggleStyle(.button)
                        .font(.caption)
                }

                if let callouts = session.aiPlan?.sharedPrepCallouts, !callouts.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Label("AI Shared Prep Callouts", systemImage: "sparkles")
                            .font(.caption.bold())
                            .foregroundStyle(.purple)
                        ForEach(callouts) { c in
                            Text("• **\(c.ingredient)**\(c.totalText.isEmpty ? "" : " (\(c.totalText))"): \(c.tip)")
                                .font(.caption)
                        }
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.purple.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                }

                ForEach(displayedIngredients) { group in
                    let checked = checkedMise.contains(group.key)
                    Button {
                        if !isReadOnly { persist(session.togglingProgress(.mise, key: group.key)) }
                    } label: {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(checked ? .orange : .secondary)
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 6) {
                                    Text(
                                        group.combinedQuantityText == "as needed"
                                            ? group.displayName
                                            : "\(group.combinedQuantityText) \(group.displayName)"
                                    )
                                    .font(RecipeTextScale.font(textScale, weight: .semibold))
                                    .strikethrough(checked)
                                    .foregroundStyle(checked ? .secondary : .primary)
                                    if group.isShared {
                                        Text("Shared ×\(group.recipeIds.count)")
                                            .font(.caption2.bold())
                                            .foregroundStyle(.orange)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(Color.orange.opacity(0.16), in: Capsule())
                                    }
                                }
                                CookChipFlow(items: group.contributions) { c in
                                    let col = MulticookColors.color(for: c.colorIndex)
                                    HStack(spacing: 4) {
                                        Circle().fill(col).frame(width: 6, height: 6)
                                        Text("\(c.recipeTitle): \(c.quantityText)\(c.preparation.map { " (\($0))" } ?? "")")
                                            .font(.caption)
                                    }
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(col.opacity(0.12), in: Capsule())
                                }
                                if let hint = group.batchPrepHint {
                                    Text(hint).font(.caption).foregroundStyle(.green)
                                }
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(10)
                        .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    // MARK: - Tab 2: Overlaid Steps Timeline

    private func overlaidStepsSection(_ session: MulticookSession) -> some View {
        let completed = Set(session.progressState.completedStepKeys)
        let colorById = Dictionary(uniqueKeysWithValues: session.recipes.map { ($0.recipeId, $0.colorIndex) })
        let titleById = Dictionary(uniqueKeysWithValues: overlay.preparedRecipes.map { ($0.recipe.id, $0.recipe.title) })

        return VStack(alignment: .leading, spacing: 14) {
            if let aiPlan = session.aiPlan {
                Picker("Timeline Mode", selection: $useAIPlan) {
                    Text("✨ AI Master Plan").tag(true)
                    Text("Offline Overlay").tag(false)
                }
                .pickerStyle(.segmented)

                if useAIPlan {
                    if !aiPlan.summary.isEmpty {
                        Text(aiPlan.summary).font(.callout).foregroundStyle(.secondary)
                    }
                    if let oven = aiPlan.ovenStrategy, !oven.isEmpty {
                        Label(oven, systemImage: "oven")
                            .font(.caption)
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.purple.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
                    }

                    ForEach(Array(aiPlan.steps.enumerated()), id: \.element.id) { idx, step in
                        let key = "ai:\(step.id)"
                        let done = completed.contains(key)
                        let accent = MulticookColors.color(for: colorById[step.recipeIds.first ?? ""] ?? 0)
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(alignment: .top, spacing: 10) {
                                Button {
                                    if !isReadOnly { persist(session.togglingProgress(.step, key: key)) }
                                } label: {
                                    Image(systemName: done ? "checkmark.square.fill" : "square")
                                        .foregroundStyle(done ? .orange : .secondary)
                                }
                                .buttonStyle(.plain)
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 6) {
                                        Text("#\(idx + 1)").font(.caption.bold()).foregroundStyle(.secondary)
                                        if let offset = step.offsetMinutes {
                                            Text("T+\(offset)m").font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                                        }
                                        ForEach(step.recipeIds, id: \.self) { rid in
                                            let c = MulticookColors.color(for: colorById[rid] ?? 0)
                                            Text(titleById[rid] ?? "Recipe")
                                                .font(.caption2.bold())
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(c.opacity(0.16), in: Capsule())
                                        }
                                        if let t = step.temperature {
                                            Text(t.formatted).font(.caption.bold()).foregroundStyle(.red)
                                        }
                                    }
                                    Text(step.title)
                                        .font(RecipeTextScale.font(textScale, weight: .semibold))
                                        .strikethrough(done)
                                    Text(step.instruction)
                                        .font(RecipeTextScale.font(textScale))
                                        .foregroundStyle(done ? .secondary : .primary)
                                        .strikethrough(done)
                                    if let why = step.whyNow, !why.isEmpty {
                                        Text("Why now: \(why)").font(.caption).foregroundStyle(.secondary)
                                    }
                                    if let dur = step.durationSec, dur > 0 {
                                        Button {
                                            timers.add(label: step.title, seconds: dur)
                                            CookTimerAlert.tick()
                                        } label: {
                                            Label(MulticookEngine.formatDurationClock(dur), systemImage: "timer")
                                                .font(.caption)
                                        }
                                        .buttonStyle(.bordered)
                                        .tint(.orange)
                                    }
                                }
                            }
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(accent.opacity(0.07), in: RoundedRectangle(cornerRadius: 12))
                        .opacity(done ? 0.6 : 1.0)
                    }
                }
            }

            if !useAIPlan || session.aiPlan == nil {
                ForEach(deterministicPhaseRuns) { run in
                    VStack(alignment: .leading, spacing: 8) {
                        Text(run.phase.label)
                            .font(.headline)
                            .foregroundStyle(.orange)
                        ForEach(run.steps) { step in
                            deterministicStepCard(step, session: session, done: completed.contains(step.id))
                        }
                    }
                }
            }
        }
    }

    private func deterministicStepCard(_ step: OverlayStep, session: MulticookSession, done: Bool) -> some View {
        let accent = MulticookColors.color(for: step.colorIndex)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                Button {
                    if !isReadOnly { persist(session.togglingProgress(.step, key: step.id)) }
                } label: {
                    Image(systemName: done ? "checkmark.square.fill" : "square")
                        .foregroundStyle(done ? .orange : .secondary)
                }
                .buttonStyle(.plain)

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        HStack(spacing: 4) {
                            Circle().fill(accent).frame(width: 7, height: 7)
                            Text("\(step.recipeTitle) · Step \(step.stepNumber)/\(step.totalStepsInRecipe)")
                                .font(.caption.bold())
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(accent.opacity(0.15), in: Capsule())

                        Text("~T+\(step.suggestedStartMinutes)m")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)

                        if let t = step.temperature {
                            Text(t.formatted)
                                .font(.caption.bold())
                                .foregroundStyle(.red)
                        }
                    }

                    Text(step.text)
                        .font(RecipeTextScale.font(textScale))
                        .foregroundStyle(done ? .secondary : .primary)
                        .strikethrough(done)

                    if !step.ingredientRefs.isEmpty {
                        CookChipFlow(items: step.ingredientRefs) { ref in
                            HStack(spacing: 4) {
                                Text([ref.quantityText, ref.name].compactMap { $0 }.joined(separator: " "))
                                if ref.isShared {
                                    Text("shared").font(.caption2.bold()).foregroundStyle(.orange)
                                }
                            }
                            .font(.caption)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(
                                (ref.isShared ? Color.orange.opacity(0.16) : Color.secondary.opacity(0.12)),
                                in: Capsule()
                            )
                        }
                    }

                    if !step.durations.isEmpty {
                        CookChipFlow(items: step.durations) { d in
                            Button {
                                timers.add(label: "\(step.recipeTitle) · \(d.label)", seconds: d.seconds)
                                CookTimerAlert.tick()
                            } label: {
                                Label(d.label, systemImage: "timer")
                                    .font(.caption)
                            }
                            .buttonStyle(.bordered)
                            .tint(.orange)
                        }
                    }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(accent.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
        .opacity(done ? 0.6 : 1.0)
    }

    // MARK: - Tab 3: By Recipe

    private func byRecipeSection(_ session: MulticookSession) -> some View {
        let completedSteps = Set(session.progressState.completedStepKeys)
        return VStack(alignment: .leading, spacing: 18) {
            ForEach(overlay.preparedRecipes) { item in
                let recipe = item.recipe
                let accent = MulticookColors.color(for: item.entry.colorIndex)
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Circle().fill(accent).frame(width: 10, height: 10)
                        Text(recipe.title).font(.title3.bold())
                        Spacer()
                        Button {
                            cookModeRecipe = recipe
                        } label: {
                            Label("Step-by-Step", systemImage: "flame.fill")
                                .font(.caption)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.orange)
                        .disabled(recipe.instructions.isEmpty)
                    }

                    Text("Ingredients").font(.subheadline.bold()).foregroundStyle(.secondary)
                    ForEach(recipe.ingredients) { ing in
                        let key = "\(recipe.id):\(ing.id)"
                        let checked = session.progressState.checkedIngredientKeys.contains(key)
                        Button {
                            if !isReadOnly { persist(session.togglingProgress(.ingredient, key: key)) }
                        } label: {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(checked ? .orange : .secondary)
                                Text(RecipeIngredientText.line(ing))
                                    .font(RecipeTextScale.font(textScale))
                                    .strikethrough(checked)
                                    .foregroundStyle(checked ? .secondary : .primary)
                                Spacer(minLength: 0)
                            }
                        }
                        .buttonStyle(.plain)
                    }

                    Text("Steps").font(.subheadline.bold()).foregroundStyle(.secondary)
                    ForEach(recipe.instructions) { step in
                        let key = "\(recipe.id):\(step.id)"
                        let done = completedSteps.contains(key)
                        Button {
                            if !isReadOnly { persist(session.togglingProgress(.step, key: key)) }
                        } label: {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Image(systemName: done ? "checkmark.square.fill" : "square")
                                    .foregroundStyle(done ? .orange : .secondary)
                                Text("\(step.stepNumber). \(step.text)")
                                    .font(RecipeTextScale.font(textScale))
                                    .strikethrough(done)
                                    .foregroundStyle(done ? .secondary : .primary)
                                    .multilineTextAlignment(.leading)
                                Spacer(minLength: 0)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(14)
                .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
            }
        }
    }

    // MARK: - AI Generator Sheet

    private var aiGeneratorSheet: some View {
        NavigationStack {
            Form {
                Section("Kitchen Constraints (Optional)") {
                    TextField("e.g. 1 oven, 2 large bowls, serve at 7:00 PM", text: $aiNote, axis: .vertical)
                        .lineLimit(2...4)
                }
                Section {
                    Text("Uses your configured AI model and key to generate an exact bowl/vessel reuse plan, shared prep callouts, oven strategy, and an interleaved step timeline.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("AI Cook Plan")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { showingAIGenerator = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Generate") {
                        showingAIGenerator = false
                        startAIPlan()
                    }
                }
            }
        }
        .cookingSheetSize(width: 420, height: 300)
    }

    // MARK: - Data & Actions

    private func load() {
        guard let repo = model.repository else { return }
        session = try? repo.fetchMulticookSession(id: sessionId)
        houseRules = (try? repo.listHouseConversionRules(ownerId: model.currentOwnerId)) ?? []
        var loaded: [String: Recipe] = [:]
        for entry in session?.recipes ?? [] {
            if let detail = try? repo.fetchRecipeDetail(id: entry.recipeId), detail.isBodyLoaded {
                loaded[entry.recipeId] = detail.recipe
            }
        }
        recipesById = loaded

        var linked: [String: String] = [:]
        for r in loaded.values {
            for ing in r.ingredients {
                if let lid = ing.linkedRecipeId, linked[lid] == nil,
                   let detail = try? repo.fetchRecipeDetail(id: lid) {
                    linked[lid] = detail.recipe.title
                }
            }
        }
        linkedTitlesById = linked
    }

    private func persist(_ updated: MulticookSession) {
        guard let repo = model.repository else { return }
        session = updated
        do {
            try repo.saveMulticookSession(updated, ownerId: model.currentOwnerId)
            model.syncCookingChanges()
            load()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func applyPickedRecipes(_ picked: Set<String>) {
        guard var s = session else { return }
        for entry in s.recipes where !picked.contains(entry.recipeId) {
            s = s.removingRecipe(entry.recipeId)
        }
        for id in picked.sorted() {
            s = s.addingRecipe(id)
        }
        persist(s)
    }

    private func startAIPlan() {
        guard let session, !isGeneratingAI else { return }
        isGeneratingAI = true
        let currentOverlay = overlay
        let note = aiNote.trimmedNonEmpty ?? session.notes ?? ""
        aiTask = Task {
            defer { isGeneratingAI = false; aiJobId = nil }
            do {
                if let repo = model.repository {
                    try repo.saveMulticookSession(session, ownerId: model.currentOwnerId)
                }
                await model.syncNow()
                if let syncErr = model.lastSyncError {
                    errorMessage = syncErr
                    return
                }
                let prefs = (try? await model.supabaseClient.fetchAIJobPrefs(.rewrite)) ?? AIJobPrefs()
                let payloadData = try MulticookEngine.buildAIPayloadData(session: session, overlay: currentOverlay)
                let jobId = try await model.supabaseClient.startMulticookPlan(
                    sessionId: session.id,
                    userNote: note,
                    fingerprint: currentOverlay.fingerprint,
                    payloadData: payloadData,
                    prefs: prefs
                )
                aiJobId = jobId
                try? await model.supabaseClient.kickMulticookPlan(sessionId: session.id)
                let final = try await model.supabaseClient.waitForMulticookPlanJob(jobId: jobId)
                if final.wasCancelled { return }
                guard final.status == .done, let plan = final.multicookAIPlan else {
                    errorMessage = final.lastError ?? "AI Cook Plan failed."
                    return
                }
                let updated = (self.session ?? session).updating(
                    aiPlan: .some(plan),
                    aiPlanFingerprint: .some(currentOverlay.fingerprint)
                )
                persist(updated)
                useAIPlan = true
            } catch {
                if !Task.isCancelled {
                    errorMessage = error.localizedDescription
                }
            }
        }
    }

    private func cancelAIPlan(jobId: String) {
        aiTask?.cancel()
        Task {
            _ = try? await model.supabaseClient.cancelMulticookPlan(jobId: jobId)
        }
    }

    private func finishAndLogAllCooked() {
        guard let repo = model.repository, let session, unavailableRecipeIds.isEmpty else { return }
        let ownerId = model.currentOwnerId
        let dateISO = session.plannedDate ?? CookingDay.todayISO
        var failures: [String] = []
        let allOwnedEvents = ((try? repo.listCookingEvents(ownerId: ownerId)) ?? [])
            .filter { $0.ownerId == ownerId && $0.sharedWithHouseholdId == nil }
        let plannedById = Dictionary(
            allOwnedEvents.filter { $0.status == .planned }.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let cookedIds = Set(allOwnedEvents.filter { $0.status == .cooked }.map(\.id))
        var updatedRecipes = session.recipes

        for item in overlay.preparedRecipes {
            if item.entry.alreadyCooked == true || item.entry.loggedCooked == true {
                continue
            }
            do {
                let linkedIds = item.entry.effectiveCookingEventIds
                let matchingPlanned = linkedIds.compactMap { plannedById[$0] }
                if !matchingPlanned.isEmpty {
                    for ev in matchingPlanned {
                        try repo.saveCookingEvent(ev.markedCooked(snapshot: .of(item.recipe)), ownerId: ownerId)
                    }
                } else if !linkedIds.contains(where: { cookedIds.contains($0) }) {
                    let logged = CookingEvent.logCooked(
                        ownerId: ownerId,
                        recipe: item.recipe,
                        eventDate: dateISO,
                        mealSlot: session.mealSlot,
                        occasionNote: session.title.trimmedNonEmpty
                    )
                    try repo.saveCookingEvent(logged, ownerId: ownerId)
                }
                if let idx = updatedRecipes.firstIndex(where: { $0.recipeId == item.entry.recipeId }) {
                    let cur = updatedRecipes[idx]
                    updatedRecipes[idx] = MulticookRecipeEntry(
                        recipeId: cur.recipeId,
                        scaleFactor: cur.scaleFactor,
                        unitSystem: cur.unitSystem,
                        colorIndex: cur.colorIndex,
                        cookingEventId: cur.cookingEventId,
                        cookingEventIds: cur.cookingEventIds,
                        alreadyCooked: cur.alreadyCooked,
                        loggedCooked: true
                    )
                }
            } catch {
                failures.append("\(item.recipe.title): \(error.localizedDescription)")
            }
        }

        if failures.isEmpty {
            persist(session.updating(status: .completed, recipes: updatedRecipes))
        } else {
            persist(session.updating(recipes: updatedRecipes))
            errorMessage = failures.joined(separator: "\n")
        }
    }
}

private struct MulticookDetailsSheet: View {
    @Environment(\.dismiss) private var dismiss
    let session: MulticookSession
    let onSave: (MulticookSession) -> Void

    @State private var title: String
    @State private var status: MulticookSessionStatus
    @State private var hasDate: Bool
    @State private var date: Date
    @State private var mealSlot: MealSlot?
    @State private var targetServeTime: String
    @State private var notes: String

    init(session: MulticookSession, onSave: @escaping (MulticookSession) -> Void) {
        self.session = session
        self.onSave = onSave
        _title = State(initialValue: session.title)
        _status = State(initialValue: session.status)
        _hasDate = State(initialValue: session.plannedDate != nil)
        _date = State(initialValue: session.plannedDate.flatMap { CookingDay.date($0) } ?? Date())
        _mealSlot = State(initialValue: session.mealSlot)
        _targetServeTime = State(initialValue: session.targetServeTime ?? "")
        _notes = State(initialValue: session.notes ?? "")
    }

    var body: some View {
        NavigationStack {
            Form {
                TextField("Session Title", text: $title)
                Picker("Status", selection: $status) {
                    Text("Planned").tag(MulticookSessionStatus.planned)
                    Text("Cooking").tag(MulticookSessionStatus.active)
                    Text("Completed").tag(MulticookSessionStatus.completed)
                }
                Toggle("Schedule on Date", isOn: $hasDate)
                if hasDate {
                    DatePicker("Date", selection: $date, displayedComponents: .date)
                    Picker("Meal Slot", selection: $mealSlot) {
                        Text("Anytime").tag(MealSlot?.none)
                        ForEach(MealSlot.allCases, id: \.self) { slot in
                            Text(slot.label).tag(MealSlot?.some(slot))
                        }
                    }
                }
                TextField("Target Serve Time (e.g. 19:00)", text: $targetServeTime)
                TextField("Notes / Kitchen Constraints", text: $notes, axis: .vertical)
                    .lineLimit(2...4)
            }
            .navigationTitle("Plan Details")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        let updated = session.updating(
                            title: title.trimmedNonEmpty ?? "",
                            status: status,
                            plannedDate: .some(hasDate ? CookingDay.iso(date) : nil),
                            mealSlot: .some(hasDate ? mealSlot : nil),
                            targetServeTime: .some(targetServeTime.trimmedNonEmpty),
                            notes: .some(notes.trimmedNonEmpty)
                        )
                        onSave(updated)
                        dismiss()
                    }
                }
            }
        }
        .cookingSheetSize(width: 420, height: 420)
    }
}
