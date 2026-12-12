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
            SimplifyStepsSheet(recipeId: recipe.id, collectionId: collectionId, onApplied: onRecipeUpdated)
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
    let collectionId: String
    let onApplied: () -> Void

    @State private var phase: Phase = .idle
    @State private var original: Recipe?
    @State private var preview: Recipe?
    @State private var runTask: Task<Void, Never>?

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
                                        if let d = sub.durationSec, d > 0 {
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
                    Button(phase == .preview ? "Discard" : "Close") {
                        runTask?.cancel()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    switch phase {
                    case .idle, .failed:
                        Button("Simplify") { start() }
                            .disabled(original?.instructions.isEmpty ?? true)
                    case .running(let jobId):
                        Button("Cancel Job") { cancel(jobId: jobId) }
                    case .preview:
                        Button("Save Steps") { apply() }
                    }
                }
            }
            .task { await bootstrap() }
        }
        .frame(minWidth: 520, minHeight: 560)
    }

    private func bootstrap() async {
        original = try? model.repository?.fetchRecipe(id: recipeId)?.recipe
        // Resume a job that's still running (e.g. the sheet was closed mid-run).
        if let latest = try? await model.supabaseClient.fetchLatestAIJob(.rewrite, recipeId: recipeId),
           !latest.status.isTerminal {
            await wait(jobId: latest.id)
        }
    }

    private func start() {
        runTask = Task {
            phase = .running(jobId: nil)
            let client = model.supabaseClient
            do {
                let prefs = (try? await client.fetchAIJobPrefs(.rewrite)) ?? AIJobPrefs()
                let jobId = try await client.startRewrite(recipeId: recipeId, prefs: prefs)
                phase = .running(jobId: jobId)
                do {
                    try await client.kickAIJob(.rewrite, recipeId: recipeId)
                } catch let err as AIJobError {
                    phase = .failed(err.localizedDescription)
                    return
                } catch {
                    // Non-fatal: the cron tick drains the queue within ~30s.
                }
                await wait(jobId: jobId)
            } catch {
                if !Task.isCancelled { phase = .failed(error.localizedDescription) }
            }
        }
    }

    private func wait(jobId: String) async {
        phase = .running(jobId: jobId)
        let client = model.supabaseClient
        do {
            let snap = try await client.waitForAIJob(.rewrite, jobId: jobId)
            if snap.status == .failed {
                phase = snap.wasCancelled ? .idle : .failed(snap.lastError ?? "Rewrite failed.")
                return
            }
            var steps = snap.rewrittenSteps
            let current = (try? model.repository?.fetchRecipe(id: recipeId)?.recipe) ?? original
            if steps.isEmpty {
                // Older workers don't echo the payload: pull the patched recipe instead.
                await model.syncNow()
                let synced = try? model.repository?.fetchRecipe(id: recipeId)?.recipe
                for step in synced?.instructions ?? [] {
                    if let s = step.simplifiedSteps, !s.isEmpty { steps[step.id] = s }
                }
            }
            guard let current, !steps.isEmpty else {
                phase = .failed("The model didn't return any simplified steps.")
                return
            }
            preview = RewriteResult.apply(steps, to: current)
            phase = .preview
        } catch {
            if !Task.isCancelled { phase = .failed(error.localizedDescription) }
        }
    }

    private func cancel(jobId: String?) {
        runTask?.cancel()
        phase = .idle
        guard let jobId else { return }
        let client = model.supabaseClient
        Task { try? await client.cancelAIJob(.rewrite, jobId: jobId) }
    }

    private func apply() {
        guard let preview, let repo = model.repository else { return }
        do {
            try repo.saveRecipe(preview, collectionId: collectionId)
            model.refreshOutboxCount()
            onApplied()
            dismiss()
        } catch {
            phase = .failed(error.localizedDescription)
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
                    Button("Close") {
                        stop()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save as New Recipe") { save() }
                        .disabled(draft == nil || busy || destinationId.isEmpty)
                }
                ToolbarItem(placement: .secondaryAction) {
                    Button("Start Over") {
                        stop()
                        turns = []
                        draft = nil
                        errorMessage = nil
                    }
                    .disabled(turns.isEmpty)
                }
            }
            .onAppear {
                if destinationId.isEmpty {
                    destinationId = ownedCollections.first(where: { $0.id == sourceCollectionId })?.id
                        ?? ownedCollections.first?.id ?? ""
                }
            }
        }
        .frame(minWidth: 560, minHeight: 640)
    }

    private func run() {
        guard let text = instruction.trimmedNonEmpty, !busy else { return }
        instruction = ""
        errorMessage = nil
        turns.append(Turn(instruction: text, status: .working))
        let input = draft.map(RemixInput.init(draft:)) ?? RemixInput(recipe: recipe)
        let recipeId = recipe.id
        let client = model.supabaseClient
        runTask = Task {
            defer { runTask = nil }
            do {
                let prefs = (try? await client.fetchAIJobPrefs(.remix)) ?? AIJobPrefs()
                let jobId = try await client.startRemix(recipeId: recipeId, instruction: text, input: input, prefs: prefs)
                pendingJobId = jobId
                do {
                    try await client.kickAIJob(.remix, recipeId: recipeId)
                } catch let err as AIJobError {
                    finishTurn(.failed, error: err.localizedDescription)
                    return
                } catch {
                    // Non-fatal: the cron tick drains the queue.
                }
                let snap = try await client.waitForAIJob(.remix, jobId: jobId)
                pendingJobId = nil
                if let d = snap.remixDraft {
                    draft = d
                    finishTurn(.done, error: nil)
                } else if snap.wasCancelled {
                    finishTurn(.failed, error: "Cancelled.")
                } else {
                    finishTurn(.failed, error: snap.lastError ?? "Remix failed.")
                }
            } catch {
                pendingJobId = nil
                if !Task.isCancelled { finishTurn(.failed, error: error.localizedDescription) }
            }
        }
    }

    private func finishTurn(_ status: Turn.Status, error: String?) {
        guard !turns.isEmpty else { return }
        turns[turns.count - 1].status = status
        turns[turns.count - 1].error = error
        if status == .failed { errorMessage = error }
    }

    private func stop() {
        runTask?.cancel()
        runTask = nil
        if let jobId = pendingJobId {
            let client = model.supabaseClient
            Task { try? await client.cancelAIJob(.remix, jobId: jobId) }
        }
        pendingJobId = nil
    }

    private func save() {
        guard let draft, let repo = model.repository, !destinationId.isEmpty else { return }
        let note = "Remixed: " + turns.filter { $0.status == .done }.map(\.instruction).joined(separator: "; ")
        let newRecipe = draft.toRecipe(parentRecipeId: recipe.id, notes: note)
        do {
            try repo.saveRecipe(newRecipe, collectionId: destinationId)
            model.refreshOutboxCount()
            dismiss()
            onSaved(newRecipe.id)
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
