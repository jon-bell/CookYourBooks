import CookYourBooksData
import CookYourBooksDomain
import CookYourBooksSync
import SwiftUI

/// AI tools card on the recipe page: "Simplify Steps" (rewrite job →
/// `simplifiedSteps` for Cook Mode) and "Remix Recipe" (remix job → a new
/// adapted recipe). Both run server-side in the `import-worker` with the
/// user's own LLM key; we start the job by RPC, kick the worker, and poll.
struct RecipeAIToolsView: View {
    @Environment(AppModel.self) private var model

    let recipe: Recipe
    let collectionId: String
    /// Owner can rewrite in place; anyone who can read can remix into their own library.
    let canEdit: Bool
    let onRecipeUpdated: () -> Void
    let onOpenRecipe: (String) -> Void

    @State private var showingSimplify = false
    @State private var showingRemix = false

    private var hasSimplified: Bool {
        recipe.instructions.contains { !($0.simplifiedSteps ?? []).isEmpty }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("AI Tools", systemImage: "sparkles")
                .font(.title3.bold())
            if model.isOnlineAccount {
                HStack(spacing: 10) {
                    Button {
                        showingSimplify = true
                    } label: {
                        Label(hasSimplified ? "Re-simplify Steps" : "Simplify Steps", systemImage: "list.bullet.rectangle")
                    }
                    .disabled(!canEdit || recipe.instructions.isEmpty)
                    Button {
                        showingRemix = true
                    } label: {
                        Label("Remix Recipe", systemImage: "wand.and.stars")
                    }
                    .disabled(!recipe.hasContent)
                }
                .buttonStyle(.bordered)
                .tint(.purple)
                Text("Uses the AI model and key from your import settings. Simplified steps appear in Cook Mode.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("Sign in to simplify or remix recipes with AI.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .sheet(isPresented: $showingSimplify) {
            SimplifyStepsSheet(recipeId: recipe.id, onApplied: onRecipeUpdated)
        }
        .sheet(isPresented: $showingRemix) {
            RemixRecipeSheet(recipe: recipe, sourceCollectionId: collectionId, onSaved: onOpenRecipe)
        }
    }
}

// MARK: - Simplify steps (rewrite job)

struct SimplifyStepsSheet: View {
    private enum Phase: Equatable {
        case idle
        case running(jobId: String?)
        case preview
        case failed(String)
    }

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    let recipeId: String
    let onApplied: () -> Void

    @State private var phase: Phase = .idle
    @State private var original: Recipe?
    @State private var preview: Recipe?
    @State private var runTask: Task<Void, Never>?
    @State private var isCancelling = false

    var body: some View {
        NavigationStack {
            List {
                switch phase {
                case .idle:
                    Section {
                        Text("Break each step into short, single-action lines with detected timers and temperatures — ideal for hands-free Cook Mode. Your original steps are kept.")
                    }
                    if let original {
                        Section("Current steps") {
                            ForEach(original.instructions) { step in
                                Text("\(step.stepNumber). \(step.text)").font(.callout)
                            }
                        }
                    }
                case .running:
                    Section {
                        HStack(spacing: 12) {
                            ProgressView()
                            Text("Simplifying steps… this usually takes 10–30 seconds.")
                        }
                    }
                case .failed(let msg):
                    Section {
                        Label(msg, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
                    }
                case .preview:
                    if let preview {
                        ForEach(preview.instructions) { step in
                            Section("Step \(step.stepNumber)") {
                                Text(step.text).font(.caption).foregroundStyle(.secondary)
                                ForEach(Array((step.simplifiedSteps ?? []).enumerated()), id: \.offset) { _, sub in
                                    HStack(alignment: .firstTextBaseline) {
                                        Text("→ \(sub.text)")
                                        Spacer()
                                        if let d = sub.durationSec, (1...CookingDurationParser.maximumSeconds).contains(d) {
                                            Label(CookingDurationParser.formatClock(d, style: .words), systemImage: "timer")
                                                .font(.caption)
                                                .foregroundStyle(.orange)
                                        }
                                        if let t = sub.temperature {
                                            Text(t.formatted).font(.caption.bold()).foregroundStyle(.red)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Simplify Steps")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    switch phase {
                    case .idle, .failed:
                        Button("Simplify") { start() }
                            .disabled(runTask != nil || isCancelling || (original?.instructions.isEmpty ?? true))
                    case .running(let jobId):
                        Button("Cancel Job") {
                            if let jobId { cancel(jobId: jobId) }
                        }
                        .disabled(jobId == nil || isCancelling)
                    case .preview:
                        Button("Done") { dismiss() }
                    }
                }
            }
            .onAppear {
                guard runTask == nil else { return }
                runTask = Task {
                    defer { runTask = nil }
                    await bootstrap()
                }
            }
            .onDisappear { runTask?.cancel() }
        }
        .cookingSheetSize(width: 520, height: 560)
    }

    private func bootstrap() async {
        do {
            original = try model.repository?.fetchRecipeDetail(id: recipeId)?.recipe
            let latest = try await model.supabaseClient.fetchLatestAIJob(.rewrite, recipeId: recipeId)
            try Task.checkCancellation()
            if let latest, !latest.status.isTerminal {
                try await wait(jobId: latest.id)
            } else if let latest, latest.status == .done, model.lastSyncError != nil {
                await model.syncNow()
                try Task.checkCancellation()
                onApplied()
            }
        } catch {
            if !Task.isCancelled { phase = .failed(error.localizedDescription) }
        }
    }

    private func start() {
        guard runTask == nil, !isCancelling else { return }
        phase = .running(jobId: nil)
        runTask = Task {
            defer { runTask = nil }
            let client = model.supabaseClient
            do {
                // The worker reads the server recipe. Push the latest local
                // changes before asking it to rewrite those instructions.
                await model.syncNow()
                try Task.checkCancellation()
                guard !model.isSyncing, model.lastSyncError == nil,
                      let detail = try model.repository?.fetchRecipeDetail(id: recipeId),
                      detail.isBodyLoaded, !detail.isHouseholdShared else {
                    throw AIJobError.failed(model.lastSyncError ?? "Sync this recipe before simplifying its steps.")
                }
                original = detail.recipe
                let prefs = try await client.fetchAIJobPrefs(.rewrite) ?? AIJobPrefs()
                try Task.checkCancellation()
                let jobId = try await client.startRewrite(recipeId: recipeId, prefs: prefs)
                try Task.checkCancellation()
                phase = .running(jobId: jobId)
                do {
                    try await client.kickAIJob(.rewrite, recipeId: recipeId)
                } catch let error as AIJobError {
                    throw error
                } catch {
                    try Task.checkCancellation()
                    // The scheduled worker can still pick up this job.
                }
                try await wait(jobId: jobId)
            } catch {
                if !Task.isCancelled { phase = .failed(error.localizedDescription) }
            }
        }
    }

    private func wait(jobId: String) async throws {
        phase = .running(jobId: jobId)
        let snap = try await model.supabaseClient.waitForAIJob(.rewrite, jobId: jobId)
        try Task.checkCancellation()
        if snap.status == .failed {
            phase = snap.wasCancelled ? .idle : .failed(snap.lastError ?? "Rewrite failed.")
            return
        }

        // rewrite_complete already updates instructions on the server.
        // Pull that update without enqueuing another full recipe save.
        await model.syncNow()
        try Task.checkCancellation()
        onApplied()
        guard let current = try model.repository?.fetchRecipe(id: recipeId)?.recipe else {
            throw AIJobError.failed("The recipe is no longer available.")
        }
        let steps = snap.rewrittenSteps
        if current.instructions.contains(where: { steps[$0.id] != nil }) {
            preview = RewriteResult.apply(steps, to: current)
        } else if steps.isEmpty && current.instructions.contains(where: { $0.simplifiedSteps?.isEmpty == false }) {
            preview = current
        } else {
            throw AIJobError.failed("The job did not return simplified steps for the current recipe.")
        }
        phase = .preview
    }

    private func cancel(jobId: String) {
        guard !isCancelling else { return }
        isCancelling = true
        Task {
            defer { isCancelling = false }
            do {
                try await model.supabaseClient.cancelAIJob(.rewrite, jobId: jobId)
                runTask?.cancel()
                if case .running = phase { phase = .idle }
            } catch {
                runTask?.cancel()
                phase = .failed(error.localizedDescription)
            }
        }
    }
}

// MARK: - Remix (remix job → new recipe)

struct RemixRecipeSheet: View {
    private struct Turn: Identifiable {
        let id = UUID()
        let instruction: String
        var status: Status
        var error: String?

        enum Status { case working, done, failed }
    }

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    let recipe: Recipe
    let sourceCollectionId: String
    let onSaved: (String) -> Void

    @State private var instruction = ""
    @State private var turns: [Turn] = []
    @State private var draft: RemixDraft?
    @State private var pendingJobId: String?
    @State private var activeTurnId: UUID?
    @State private var runTask: Task<Void, Never>?
    @State private var destinationId = ""
    @State private var errorMessage: String?

    private static let suggestions = [
        "Make it vegetarian",
        "Halve the sugar",
        "Make it dairy-free",
        "Turn it into a sheet-pan dinner",
        "Double the recipe",
        "Make it spicier",
    ]

    private var busy: Bool { runTask != nil }

    private var ownedCollections: [CollectionSummary] {
        model.collectionSummaries.filter { $0.ownerId == model.currentOwnerId && !$0.isHouseholdShared }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("How should we change it?", text: $instruction, axis: .vertical)
                        .lineLimit(1...4)
                        .onSubmit { run() }
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack {
                            ForEach(Self.suggestions, id: \.self) { s in
                                Button(s) { instruction = s }
                                    .buttonStyle(.bordered)
                                    .font(.caption)
                            }
                        }
                    }
                    Button {
                        run()
                    } label: {
                        Label(draft == nil ? "Remix" : "Refine Remix", systemImage: "wand.and.stars")
                    }
                    .disabled(busy || instruction.trimmedNonEmpty == nil)
                } header: {
                    Text(recipe.title)
                } footer: {
                    Text("Each request refines the previous result. Nothing is saved until you choose Save.")
                }

                if let errorMessage {
                    Section {
                        Label(errorMessage, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
                    }
                }

                if !turns.isEmpty {
                    Section("Requests") {
                        ForEach(turns) { turn in
                            HStack {
                                Text(turn.instruction)
                                Spacer()
                                switch turn.status {
                                case .working: ProgressView().controlSize(.small)
                                case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                                case .failed: Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
                                }
                            }
                            if let err = turn.error {
                                Text(err).font(.caption).foregroundStyle(.red)
                            }
                        }
                    }
                }

                if let draft {
                    Section("Preview: \(draft.title?.trimmedNonEmpty ?? "Untitled remix")") {
                        if let desc = draft.description { Text(desc).font(.callout).foregroundStyle(.secondary) }
                        if let s = draft.servings { Label(s.formatted, systemImage: "person.2") }
                        ForEach(Array(RemixInput(draft: draft).ingredients.enumerated()), id: \.offset) { _, line in
                            Text("• \(line)")
                        }
                    }
                    Section("Steps") {
                        ForEach(Array(draft.instructions.enumerated()), id: \.offset) { idx, step in
                            Text("\(idx + 1). \(step.text)")
                        }
                    }
                    Section("Save to") {
                        Picker("Collection", selection: $destinationId) {
                            ForEach(ownedCollections) { c in Text(c.title).tag(c.id) }
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Remix Recipe")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                        .disabled(busy && pendingJobId == nil)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save as New Recipe") { save() }
                        .disabled(draft == nil || busy || !ownedCollections.contains { $0.id == destinationId })
                }
                ToolbarItem(placement: .secondaryAction) {
                    Button("Start Over") {
                        reset()
                    }
                    .disabled(turns.isEmpty || (busy && pendingJobId == nil))
                }
            }
            .interactiveDismissDisabled(busy && pendingJobId == nil)
            .onDisappear { stop() }
            .onAppear {
                if destinationId.isEmpty {
                    destinationId = ownedCollections.first(where: { $0.id == sourceCollectionId })?.id
                        ?? ownedCollections.first?.id ?? ""
                }
            }
        }
        .cookingSheetSize(width: 560, height: 640)
    }

    private func run() {
        guard let text = instruction.trimmedNonEmpty, !busy else { return }
        instruction = ""
        errorMessage = nil
        let turn = Turn(instruction: text, status: .working)
        turns.append(turn)
        activeTurnId = turn.id
        let input = draft.map(RemixInput.init(draft:)) ?? RemixInput(recipe: recipe)
        let recipeId = recipe.id
        let client = model.supabaseClient
        runTask = Task {
            defer {
                if activeTurnId == turn.id {
                    activeTurnId = nil
                    pendingJobId = nil
                    runTask = nil
                }
            }
            do {
                let prefs = try await client.fetchAIJobPrefs(.remix) ?? AIJobPrefs()
                try Task.checkCancellation()
                let jobId = try await client.startRemix(recipeId: recipeId, instruction: text, input: input, prefs: prefs)
                try Task.checkCancellation()
                pendingJobId = jobId
                do {
                    try await client.kickAIJob(.remix, recipeId: recipeId)
                } catch let error as AIJobError {
                    throw error
                } catch {
                    try Task.checkCancellation()
                    // The scheduled worker can still pick up this job.
                }
                let snap = try await client.waitForAIJob(.remix, jobId: jobId)
                try Task.checkCancellation()
                if let d = snap.remixDraft {
                    draft = d
                    finishTurn(turn.id, .done, error: nil)
                } else if snap.wasCancelled {
                    finishTurn(turn.id, .failed, error: "Cancelled.")
                } else {
                    finishTurn(turn.id, .failed, error: snap.lastError ?? "The job did not return a usable remix.")
                }
            } catch {
                if !Task.isCancelled { finishTurn(turn.id, .failed, error: error.localizedDescription) }
            }
        }
    }

    private func finishTurn(_ id: UUID, _ status: Turn.Status, error: String?) {
        guard activeTurnId == id, let index = turns.firstIndex(where: { $0.id == id }) else { return }
        turns[index].status = status
        turns[index].error = error
        if status == .failed { errorMessage = error }
    }

    private func stop() {
        runTask?.cancel()
        runTask = nil
        activeTurnId = nil
        if let jobId = pendingJobId {
            let client = model.supabaseClient
            Task { try? await client.cancelAIJob(.remix, jobId: jobId) }
        }
        pendingJobId = nil
    }

    private func reset() {
        stop()
        turns = []
        draft = nil
        instruction = ""
        errorMessage = nil
    }

    private func save() {
        guard !busy, let draft, let repo = model.repository,
              ownedCollections.contains(where: { $0.id == destinationId }) else { return }
        let note = "Remixed: " + turns.filter { $0.status == .done }.map(\.instruction).joined(separator: "; ")
        let newRecipe = draft.toRecipe(parentRecipeId: recipe.id, notes: note)
        do {
            try repo.saveRecipe(newRecipe, collectionId: destinationId)
            model.syncCookingChanges()
            dismiss()
            onSaved(newRecipe.id)
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
