import CookYourBooksSync
import Foundation
import SwiftUI

/// AI / OCR settings — native port of `OcrKeysSection`, `SavedModelsSection`
/// and `OcrModelPromptSection`. Keys live in Supabase Vault (we only ever see
/// the fingerprint); saved models and the default model/prompt are plain rows.
struct LlmSettingsView: View {
    @Environment(AppModel.self) private var model

    @State private var keys: [OcrKeySummary] = []
    @State private var savedModels: [SavedOcrModel] = []
    @State private var loaded = false
    @State private var error: String?
    @State private var notice: String?
    @State private var busy = false

    // Key drafts
    @State private var geminiKey = ""
    @State private var oaiEndpoint = "default"
    @State private var oaiBaseURL = ""
    @State private var oaiKey = ""
    @State private var keyTestResult: (label: String, result: OcrKeyTestResult)?
    @State private var keyToDelete: OcrKeySummary?
    @State private var confirmKeyDelete = false

    // Saved model draft
    @State private var newModelProvider: OcrProvider = .gemini
    @State private var newModelEndpoint = "default"
    @State private var newModelName = ""
    @State private var newModelLabel = ""

    // Default prefs
    @State private var prefProvider: OcrProvider = .gemini
    @State private var prefModel = OcrProvider.gemini.defaultModel
    @State private var prefPrompt = OcrDefaults.prompt
    @State private var savedPrefs: UserOcrPrefs?
    @State private var prefsAvailable = false

    private var draftPrefs: UserOcrPrefs {
        UserOcrPrefs(provider: prefProvider, model: prefModel.trimmingCharacters(in: .whitespacesAndNewlines), prompt: prefPrompt)
    }

    private var geminiKeyRow: OcrKeySummary? {
        keys.first { $0.ocrProvider == .gemini }
    }

    private var oaiKeys: [OcrKeySummary] {
        keys.filter { $0.ocrProvider == .openaiCompatible }.sorted { $0.endpoint < $1.endpoint }
    }

    private var isOffline: Bool { model.session?.accessToken.isEmpty != false }

    var body: some View {
        Form {
            if isOffline {
                Section {
                    SettingsMessage(text: "AI settings are stored on your account. Sign in to manage keys and models.", kind: .info)
                }
            } else {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Saved keys are encrypted in Supabase Vault. The app displays a fingerprint for each key. AI requests bill your provider account directly.")
                        Text("When you use AI import, rewrite/remix, or cover generation, uploaded page photos, PDFs, or recipe text are sent to the third-party AI provider you configure (Google Gemini or your chosen OpenAI-compatible endpoint).")
                    }
                    .font(.callout)
                    .foregroundStyle(.secondary)
                }
                if let error { Section { SettingsMessage(text: error) } }
                if let notice { Section { SettingsMessage(text: notice, kind: .success) } }
                if loaded {
                    geminiSection
                    openAISection
                    savedModelsSection
                    if prefsAvailable {
                        defaultsSection
                    } else {
                        Section("Default OCR model & prompt") {
                            Button("Load Defaults") { Task { await run { await loadPrefs() } } }
                        }
                    }
                    FallbackModelSection(savedModels: savedModels, endpoints: oaiKeys.map(\.endpoint))
                    AIJobPrefsSection(kind: .rewrite)
                    AIJobPrefsSection(kind: .remix)
                    CoverPrefsSection()
                } else {
                    Section { ProgressView() }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("AI / OCR")
        .settingsInlineTitle()
        .disabled(busy)
        .task {
            guard !loaded, !isOffline else { return }
            await reload()
            await loadPrefs()
            loaded = true
        }
        .refreshable {
            guard loaded else { return }
            await run {
                await reload()
                if !prefsAvailable { await loadPrefs() }
            }
        }
        .onChange(of: geminiKey) { _, _ in clearTestResult(for: "Gemini") }
        .onChange(of: oaiKey) { _, _ in clearTestResult(for: "openai") }
        .onChange(of: oaiBaseURL) { _, _ in clearTestResult(for: "openai") }
        .confirmationDialog(
            "Delete this key?",
            isPresented: $confirmKeyDelete,
            titleVisibility: .visible,
            presenting: keyToDelete
        ) { key in
            Button("Delete Key", role: .destructive) { Task { await deleteKey(key) } }
        } message: { _ in
            Text("Imports that rely on this key will fail until you add a new one.")
        }
    }

    // MARK: - Gemini

    @ViewBuilder
    private var geminiSection: some View {
        Section {
            if let row = geminiKeyRow {
                keyRow(row, title: "Gemini key")
            } else {
                Text("No Gemini key saved.").foregroundStyle(.secondary)
            }
            SecureField(geminiKeyRow == nil ? "Paste Gemini API key" : "Paste a new key to rotate", text: $geminiKey)
                .settingsPlainInput()
            HStack {
                Button("Test") {
                    Task { await testKey(label: "Gemini", provider: .gemini, raw: geminiKey, baseURL: nil) }
                }
                .disabled(geminiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Spacer()
                Button("Save Key") {
                    Task { await saveKey(provider: .gemini, raw: geminiKey, baseURL: nil, endpoint: "default") }
                }
                .buttonStyle(.borderedProminent)
                .disabled(geminiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if let t = keyTestResult, t.label == "Gemini" {
                SettingsMessage(text: t.result.friendlyMessage, kind: t.result.ok ? .success : .error)
            }
        } header: {
            Text("Google Gemini")
        } footer: {
            Text("Get a key at aistudio.google.com. Gemini uses a single default endpoint.")
        }
    }

    // MARK: - OpenAI-compatible

    @ViewBuilder
    private var openAISection: some View {
        Section {
            if oaiKeys.isEmpty {
                Text("No endpoints yet.").foregroundStyle(.secondary)
            }
            ForEach(oaiKeys) { row in
                keyRow(row, title: row.endpoint)
            }
            TextField("Endpoint name (e.g. openrouter)", text: $oaiEndpoint)
                .settingsPlainInput()
            TextField("Base URL (blank = api.openai.com)", text: $oaiBaseURL)
                .settingsPlainInput()
                #if os(iOS)
                .keyboardType(.URL)
                #endif
            SecureField("API key", text: $oaiKey)
                .settingsPlainInput()
            if !normalizedEndpoint.isEmpty && !OcrProvider.isValidEndpointSlug(normalizedEndpoint) {
                SettingsMessage(text: "Endpoint names use lowercase letters, digits, - and _ (max 32).")
            }
            if !validBaseURL {
                SettingsMessage(text: "Enter an HTTP or HTTPS API base URL without credentials, a query, or a fragment.")
            }
            HStack {
                Button("Test") {
                    Task { await testKey(label: "openai", provider: .openaiCompatible, raw: oaiKey, baseURL: trimmedBaseURL) }
                }
                .disabled(oaiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !validBaseURL)
                Spacer()
                Button("Save Endpoint") {
                    Task {
                        await saveKey(provider: .openaiCompatible, raw: oaiKey, baseURL: trimmedBaseURL, endpoint: normalizedEndpoint)
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(oaiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !validBaseURL || !OcrProvider.isValidEndpointSlug(normalizedEndpoint))
            }
            if let t = keyTestResult, t.label == "openai" {
                SettingsMessage(text: t.result.friendlyMessage, kind: t.result.ok ? .success : .error)
            }
        } header: {
            Text("OpenAI-compatible endpoints")
        } footer: {
            Text("Add any number of OpenAI-compatible endpoints (OpenAI, OpenRouter, Groq, Together…). Each keeps its own key and base URL; saving to an existing name rotates its key.")
        }
    }

    private var normalizedEndpoint: String {
        let s = oaiEndpoint.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return s.isEmpty ? "default" : s
    }

    private var trimmedBaseURL: String? {
        let s = oaiBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? nil : s
    }

    private var validBaseURL: Bool {
        guard let trimmedBaseURL else { return true }
        return (try? OcrProvider.normalizedBaseURL(trimmedBaseURL)) != nil
    }

    private func clearTestResult(for label: String) {
        if keyTestResult?.label == label { keyTestResult = nil }
    }

    @ViewBuilder
    private func keyRow(_ row: OcrKeySummary, title: String) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body.weight(.medium))
                Text("Key \(row.keyFingerprint)").font(.caption.monospaced()).foregroundStyle(.secondary)
                if let base = row.baseUrl, !base.isEmpty {
                    Text(base).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                if !row.rotatedAt.isEmpty {
                    Text("Saved \(SettingsFormat.relative(row.rotatedAt))").font(.caption2).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if row.ocrProvider == .openaiCompatible {
                Button("Rotate") {
                    oaiEndpoint = row.endpoint
                    oaiBaseURL = row.baseUrl ?? ""
                    oaiKey = ""
                }
                .buttonStyle(.borderless)
            }
            Button(role: .destructive) {
                keyToDelete = row
                confirmKeyDelete = true
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Delete \(title) key")
        }
    }

    // MARK: - Saved models

    @ViewBuilder
    private var savedModelsSection: some View {
        Section {
            if savedModels.isEmpty {
                Text("No saved models yet.").foregroundStyle(.secondary)
            }
            ForEach(savedModels) { saved in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(saved.label ?? saved.model)
                        Text("\(saved.provider.label) · \(saved.endpoint)")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(role: .destructive) {
                        Task { await deleteSavedModel(saved) }
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Delete \(saved.displayName)")
                }
            }

            Picker("Provider", selection: $newModelProvider) {
                ForEach(OcrProvider.allCases) { p in Text(p.label).tag(p) }
            }
            .onChange(of: newModelProvider) { _, p in
                newModelEndpoint = p == .gemini ? "default" : (availableEndpoints.first ?? "default")
            }
            if newModelProvider == .openaiCompatible {
                Picker("Endpoint", selection: $newModelEndpoint) {
                    ForEach(availableEndpoints, id: \.self) { ep in
                        Text(ep).tag(ep)
                    }
                }
            }
            TextField("Model id (e.g. \(newModelProvider.defaultModel))", text: $newModelName)
                .settingsPlainInput()
            TextField("Label (optional)", text: $newModelLabel)
            Button("Add Saved Model") { Task { await addSavedModel() } }
                .disabled(newModelName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        } header: {
            Text("Saved models")
        } footer: {
            Text("Saved models appear in the retry picker when a page is refused (e.g. a recitation block), so you can hop model, endpoint, or provider in one tap.")
        }
    }

    private var availableEndpoints: [String] {
        let endpoints = oaiKeys.map(\.endpoint)
        return endpoints.isEmpty ? ["default"] : endpoints
    }

    // MARK: - Defaults

    @ViewBuilder
    private var defaultsSection: some View {
        Section {
            Picker("Provider", selection: Binding(
                get: { prefProvider },
                set: { provider in
                    if prefModel == prefProvider.defaultModel || prefModel.isEmpty {
                        prefModel = provider.defaultModel
                    }
                    prefProvider = provider
                }
            )) {
                ForEach(OcrProvider.allCases) { p in Text(p.label).tag(p) }
            }
            TextField("Model", text: $prefModel)
                .settingsPlainInput()
            VStack(alignment: .leading, spacing: 6) {
                Text("Prompt").font(.caption).foregroundStyle(.secondary)
                TextEditor(text: $prefPrompt)
                    .font(.caption.monospaced())
                    .frame(minHeight: 200)
            }
            HStack {
                Button("Reset Prompt") { prefPrompt = OcrDefaults.prompt }
                    .disabled(prefPrompt == OcrDefaults.prompt)
                Spacer()
                Button(savedPrefs == draftPrefs ? "Saved" : "Save Defaults") { Task { await savePrefs() } }
                    .buttonStyle(.borderedProminent)
                    .disabled(draftPrefs.model.isEmpty || savedPrefs == draftPrefs)
            }
        } header: {
            Text("Default OCR model & prompt")
        } footer: {
            Text("Used as the starting values for new bulk imports.")
        }
    }

    // MARK: - Actions

    private func reload() async {
        do {
            let client = model.supabaseClient
            async let k = client.listOcrKeys()
            async let m = client.listSavedOcrModels()
            let (keyRows, modelRows) = try await (k, m)
            guard !Task.isCancelled else { return }
            keys = keyRows
            savedModels = modelRows
            if newModelProvider == .openaiCompatible, !availableEndpoints.contains(newModelEndpoint) {
                newModelEndpoint = availableEndpoints.first ?? "default"
            }
            error = nil
        } catch {
            self.error = supabaseUserMessage(error)
        }
    }

    private func loadPrefs() async {
        do {
            let prefs = try await model.supabaseClient.fetchUserOcrPrefs()
            guard !Task.isCancelled else { return }
            if let p = prefs {
                prefProvider = p.provider
                prefModel = p.model.isEmpty ? p.provider.defaultModel : p.model
                prefPrompt = p.prompt.isEmpty ? OcrDefaults.prompt : p.prompt
                savedPrefs = draftPrefs
            }
            prefsAvailable = true
        } catch {
            self.error = supabaseUserMessage(error)
        }
    }

    private func run(_ work: @MainActor () async throws -> Void) async {
        guard !busy, !isOffline else { return }
        busy = true
        error = nil
        notice = nil
        defer { busy = false }
        do {
            try await work()
        } catch {
            self.error = supabaseUserMessage(error)
        }
    }

    private func testKey(label: String, provider: OcrProvider, raw: String, baseURL: String?) async {
        guard !busy, !isOffline else { return }
        busy = true
        error = nil
        notice = nil
        defer { busy = false }
        let result = await model.supabaseClient.testOcrKey(
            provider: provider,
            rawKey: raw,
            baseUrl: baseURL
        )
        keyTestResult = (label, result)
    }

    private func saveKey(provider: OcrProvider, raw: String, baseURL: String?, endpoint: String) async {
        await run {
            try await model.supabaseClient.setOcrKey(
                provider: provider,
                rawKey: raw,
                baseUrl: baseURL,
                endpoint: endpoint
            )
            if provider == .gemini {
                geminiKey = ""
            } else {
                oaiKey = ""
                oaiBaseURL = ""
                oaiEndpoint = "default"
            }
            keyTestResult = nil
            await reload()
            notice = "Key saved."
        }
    }

    private func deleteKey(_ row: OcrKeySummary) async {
        guard let provider = row.ocrProvider else { return }
        await run {
            try await model.supabaseClient.deleteOcrKey(provider: provider, endpoint: row.endpoint)
            await reload()
            notice = "Key deleted."
        }
    }

    private func addSavedModel() async {
        await run {
            try await model.supabaseClient.addSavedOcrModel(
                provider: newModelProvider,
                endpoint: newModelProvider == .gemini ? "default" : newModelEndpoint,
                model: newModelName,
                label: newModelLabel
            )
            newModelName = ""
            newModelLabel = ""
            await reload()
        }
    }

    private func deleteSavedModel(_ target: SavedOcrModel) async {
        await run {
            try await model.supabaseClient.deleteSavedOcrModel(id: target.id)
            await reload()
        }
    }

    private func savePrefs() async {
        await run {
            try await model.supabaseClient.setUserOcrPrefs(
                provider: prefProvider,
                model: prefModel.trimmingCharacters(in: .whitespacesAndNewlines),
                prompt: prefPrompt
            )
            savedPrefs = draftPrefs
        }
    }
}

// MARK: - Fallback model (per device)

/// Port of web `FallbackModelSection`: the provider/model the worker retries a
/// recitation-blocked page with. Device-local (`UserDefaults`, same key + JSON
/// shape as the web's localStorage) and snapshotted onto each new batch.
private struct FallbackModelSection: View {
    let savedModels: [SavedOcrModel]
    let endpoints: [String]

    @State private var draft = FallbackModelPrefs.load()
    @State private var saved = FallbackModelPrefs.load()

    private var providerBinding: Binding<OcrProvider?> {
        Binding(
            get: { draft.ocrProvider },
            set: { draft.provider = $0?.rawValue ?? "" }
        )
    }

    var body: some View {
        Section {
            if !savedModels.isEmpty {
                Menu {
                    ForEach(savedModels) { saved in
                        Button(saved.displayName) {
                            draft = FallbackModelPrefs(
                                provider: saved.provider,
                                model: saved.model,
                                endpoint: saved.provider == .openaiCompatible && saved.endpoint != "default" ? saved.endpoint : ""
                            )
                        }
                    }
                } label: {
                    Label("Use a Saved Model", systemImage: "tray.full")
                }
            }
            Picker("Provider", selection: providerBinding) {
                Text("None").tag(OcrProvider?.none)
                ForEach(OcrProvider.allCases) { p in Text(p.label).tag(Optional(p)) }
            }
            TextField("Model (blank = \(FallbackModelPrefs.defaultModel))", text: $draft.model)
                .settingsPlainInput()
                .disabled(draft.ocrProvider == nil)
            if draft.ocrProvider == .openaiCompatible {
                TextField("Endpoint (blank = default)", text: $draft.endpoint)
                    .settingsPlainInput()
                if !endpoints.isEmpty {
                    Text("Your endpoints: \(endpoints.joined(separator: ", "))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            HStack {
                if let resolved = draft.resolved {
                    Text("Retries use \(resolved.model)\(resolved.endpoint == "default" ? "" : " · \(resolved.endpoint)")")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("No fallback — refused pages stay failed.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(draft == saved ? "Saved" : "Save Fallback") {
                    draft.save()
                    saved = draft
                }
                .buttonStyle(.borderedProminent)
                .disabled(draft == saved)
            }
        } header: {
            Text("Fallback model")
        } footer: {
            Text("When a batch hits copyright recitation on the default model and you opt in to retry, the worker uses this provider/model. Stored on this device and snapshotted onto each new batch, so changes only affect future batches.")
        }
    }
}

// MARK: - Rewrite / remix prefs

private extension AIProvider {
    var settingsLabel: String {
        switch self {
        case .gemini: "Google Gemini"
        case .openAICompatible: "OpenAI-compatible"
        }
    }
}

/// Ports of web `RewriteSettingsSection` / `RemixSettingsSection`: the
/// account-level default provider/model/prompt for "Improve instructions" and
/// "Remix". API keys are shared with OCR (above).
private struct AIJobPrefsSection: View {
    enum Kind {
        case rewrite, remix

        var title: String { self == .rewrite ? "Instruction rewriter" : "Recipe remix" }
        var defaultPrompt: String { self == .rewrite ? AISettingsDefaults.rewritePrompt : AISettingsDefaults.remixPrompt }
        var saveLabel: String { self == .rewrite ? "Save Rewriter Settings" : "Save Remix Settings" }
        var modelHint: String {
            "Text-only is enough. Examples: gemini-2.5-flash, gpt-4o-mini."
        }
        var footer: String {
            switch self {
            case .rewrite:
                "When you tap Improve Instructions on a recipe, the worker uses these defaults to rewrite dense steps into atomic ones for Cook Mode. The API key is shared with OCR import."
            case .remix:
                "Remix transforms a recipe per your request (\u{201C}make it a sheet-pan dinner\u{201D}). This is the system prompt; the request itself is typed at remix time. The API key is shared with OCR import."
            }
        }
        /// Rewrite requires a nonblank prompt (`rewrite_start`); remix falls back to the worker default.
        var requiresPrompt: Bool { self == .rewrite }
    }

    @Environment(AppModel.self) private var model
    let kind: Kind

    @State private var provider: AIProvider = .gemini
    @State private var modelName = AIProvider.gemini.defaultModel
    @State private var prompt: String
    @State private var saved: AIJobPrefs?
    @State private var loaded = false
    @State private var busy = false
    @State private var error: String?
    @State private var didSave = false

    init(kind: Kind) {
        self.kind = kind
        _prompt = State(initialValue: kind.defaultPrompt)
    }

    private var draft: AIJobPrefs {
        AIJobPrefs(provider: provider, model: modelName.trimmingCharacters(in: .whitespacesAndNewlines), prompt: prompt)
    }

    private var canSave: Bool {
        loaded && !busy && !(kind.requiresPrompt && prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            && draft != saved
    }

    var body: some View {
        Section {
            if let error { SettingsMessage(text: error) }
            Picker("Provider", selection: Binding(
                get: { provider },
                set: { next in
                    if modelName == provider.defaultModel || modelName.isEmpty { modelName = next.defaultModel }
                    provider = next
                }
            )) {
                ForEach(AIProvider.allCases, id: \.self) { p in Text(p.settingsLabel).tag(p) }
            }
            TextField("Model", text: $modelName)
                .settingsPlainInput()
            Text(kind.modelHint).font(.caption).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 6) {
                Text("Prompt").font(.caption).foregroundStyle(.secondary)
                TextEditor(text: $prompt)
                    .font(.caption.monospaced())
                    .frame(minHeight: 180)
            }
            HStack {
                Button("Reset Prompt") { prompt = kind.defaultPrompt }
                    .disabled(prompt == kind.defaultPrompt)
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                Button(didSave && draft == saved ? "Saved" : kind.saveLabel) { Task { await save() } }
                    .buttonStyle(.borderedProminent)
                    .disabled(!canSave)
            }
        } header: {
            Text(kind.title)
        } footer: {
            Text(kind.footer)
        }
        .disabled(!loaded)
        .task { await load() }
    }

    private func load() async {
        guard !loaded else { return }
        do {
            let prefs = kind == .rewrite
                ? try await model.supabaseClient.fetchUserRewritePrefs()
                : try await model.supabaseClient.fetchUserRemixPrefs()
            guard !Task.isCancelled else { return }
            if let prefs {
                provider = prefs.provider
                modelName = prefs.model.isEmpty ? prefs.provider.defaultModel : prefs.model
                prompt = prefs.prompt.isEmpty ? kind.defaultPrompt : prefs.prompt
                saved = draft
            }
            loaded = true
        } catch {
            if !Task.isCancelled {
                self.error = supabaseUserMessage(error)
                loaded = true
            }
        }
    }

    private func save() async {
        guard canSave else { return }
        busy = true
        error = nil
        defer { busy = false }
        let next = draft
        do {
            if kind == .rewrite {
                try await model.supabaseClient.setUserRewritePrefs(next)
            } else {
                try await model.supabaseClient.setUserRemixPrefs(next)
            }
            saved = next
            didSave = true
        } catch {
            self.error = supabaseUserMessage(error)
        }
    }
}

// MARK: - Cover generation prefs

/// Port of web `CoverSettingsSection`: the Gemini image model + prompt template
/// used by the cover worker, plus the whole-library "Generate covers" button.
private struct CoverPrefsSection: View {
    @Environment(AppModel.self) private var model

    @State private var modelName = AISettingsDefaults.coverModel
    @State private var prompt = AISettingsDefaults.coverPrompt
    @State private var saved: UserCoverPrefs?
    @State private var loaded = false
    @State private var busy = false
    @State private var queuing = false
    @State private var error: String?
    @State private var notice: String?
    @State private var confirmingLibraryCovers = false
    /// Non-nil while covers are in flight; drives the view-owned polling
    /// `.task(id:)` so dismissal cancels it and completion clears it.
    @State private var coverFollowToken: UUID?

    private var draft: UserCoverPrefs {
        UserCoverPrefs(model: modelName.trimmingCharacters(in: .whitespacesAndNewlines), prompt: prompt)
    }

    private var isDirty: Bool {
        saved.map { $0.model != draft.model || $0.prompt != draft.prompt } ?? true
    }

    var body: some View {
        Section {
            if let error { SettingsMessage(text: error) }
            if let notice { SettingsMessage(text: notice, kind: .success) }
            TextField("Image model", text: $modelName)
                .settingsPlainInput()
            Text("Must be an image-output Gemini model. Default: \(AISettingsDefaults.coverModel).")
                .font(.caption)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 6) {
                Text("Cover prompt").font(.caption).foregroundStyle(.secondary)
                TextEditor(text: $prompt)
                    .font(.caption.monospaced())
                    .frame(minHeight: 120)
                Text("Tokens RECIPE NAME, <INGREDIENTS>, and <INSTRUCTIONS> are filled in per recipe.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            HStack {
                Button("Reset Prompt") { prompt = AISettingsDefaults.coverPrompt }
                    .disabled(prompt == AISettingsDefaults.coverPrompt)
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                Button(isDirty ? "Save Cover Settings" : "Saved") { Task { await save() } }
                    .buttonStyle(.borderedProminent)
                    .disabled(!loaded || busy || !isDirty || prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            Button(role: .destructive) {
                confirmingLibraryCovers = true
            } label: {
                if queuing {
                    ProgressView()
                } else {
                    Label("Generate Covers for My Whole Library", systemImage: "sparkles")
                }
            }
            .disabled(queuing)
            .confirmationDialog(
                "Generate covers for every recipe?",
                isPresented: $confirmingLibraryCovers,
                titleVisibility: .visible
            ) {
                Button("Generate and Replace Covers", role: .destructive) {
                    Task { await generateLibraryCovers() }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This queues an AI cover for every recipe in your library, including recipes that already have a cover. Existing recipe covers and photos can be permanently replaced. This uses your Gemini key for each recipe.")
            }
        } header: {
            Text("Recipe covers")
        } footer: {
            Text("Generate a cover image for any recipe with Gemini — from a recipe, a collection's Actions menu, or the whole-library button above (not-yet-imported placeholders are skipped). The API key is shared with OCR import.")
        }
        .disabled(!loaded)
        .task { await load() }
        .task(id: CoverFollowKey(token: coverFollowToken, ownerId: model.currentOwnerId)) {
            guard let token = coverFollowToken else { return }
            await model.followCoverJobs()
            // Clear only our own token (completion, timeout, or cancellation);
            // a cancelled loop from an account switch must not restart later.
            if coverFollowToken == token { coverFollowToken = nil }
        }
    }

    private func load() async {
        guard !loaded else { return }
        do {
            let prefs = try await model.supabaseClient.fetchUserCoverPrefs()
            guard !Task.isCancelled else { return }
            if let prefs {
                modelName = prefs.effectiveModel
                prompt = prefs.effectivePrompt
                saved = draft
            }
            loaded = true
        } catch {
            if !Task.isCancelled {
                self.error = supabaseUserMessage(error)
                loaded = true
            }
        }
    }

    private func save() async {
        busy = true
        error = nil
        notice = nil
        defer { busy = false }
        let next = draft
        do {
            try await model.supabaseClient.setUserCoverPrefs(model: next.model, prompt: next.prompt)
            saved = UserCoverPrefs(model: next.effectiveModel, prompt: next.prompt)
            modelName = next.effectiveModel
            notice = "Cover settings saved."
        } catch {
            self.error = supabaseUserMessage(error)
        }
    }

    private func generateLibraryCovers() async {
        guard !queuing else { return }
        queuing = true
        error = nil
        notice = nil
        defer { queuing = false }
        let ownerId = model.currentOwnerId
        do {
            let outcome = try await model.generateLibraryRecipeCovers()
            guard model.currentOwnerId == ownerId else { return }
            notice = outcome.message
            if case .recipeCoversQueued(let n) = outcome, n > 0 {
                coverFollowToken = UUID()
            }
        } catch {
            self.error = supabaseUserMessage(error)
        }
    }
}

/// `.task(id:)` identity for cover-job polling: job token + account.
private struct CoverFollowKey: Hashable {
    let token: UUID?
    let ownerId: String
}
