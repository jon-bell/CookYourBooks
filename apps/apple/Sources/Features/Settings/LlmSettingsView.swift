import CookYourBooksSync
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

    // Saved model draft
    @State private var newModelProvider: OcrProvider = .gemini
    @State private var newModelEndpoint = "default"
    @State private var newModelName = ""
    @State private var newModelLabel = ""

    // Default prefs
    @State private var prefProvider: OcrProvider = .gemini
    @State private var prefModel = OcrProvider.gemini.defaultModel
    @State private var prefPrompt = OcrDefaults.prompt
    @State private var prefsSaved = false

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
                    Text("Bring your own key. Keys are encrypted in Supabase Vault and never leave the server after you save them — the app only shows a fingerprint. Imports bill your provider account directly.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                if let error { Section { SettingsMessage(text: error) } }
                if let notice { Section { SettingsMessage(text: notice, kind: .success) } }
                geminiSection
                openAISection
                savedModelsSection
                defaultsSection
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
        .refreshable { await reload() }
        .confirmationDialog(
            "Delete this key?",
            isPresented: Binding(get: { keyToDelete != nil }, set: { if !$0 { keyToDelete = nil } }),
            titleVisibility: .visible
        ) {
            Button("Delete Key", role: .destructive) {
                if let k = keyToDelete { Task { await deleteKey(k) } }
            }
        } message: {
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
                .disabled(geminiKey.isEmpty)
                Spacer()
                Button("Save Key") {
                    Task { await saveKey(provider: .gemini, raw: geminiKey, baseURL: nil, endpoint: "default") }
                }
                .buttonStyle(.borderedProminent)
                .disabled(geminiKey.isEmpty)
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
            HStack {
                Button("Test") {
                    Task { await testKey(label: "openai", provider: .openaiCompatible, raw: oaiKey, baseURL: trimmedBaseURL) }
                }
                .disabled(oaiKey.isEmpty)
                Spacer()
                Button("Save Endpoint") {
                    Task {
                        await saveKey(provider: .openaiCompatible, raw: oaiKey, baseURL: trimmedBaseURL, endpoint: normalizedEndpoint)
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(oaiKey.isEmpty || !OcrProvider.isValidEndpointSlug(normalizedEndpoint))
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
            Button(role: .destructive) {
                keyToDelete = row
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
                VStack(alignment: .leading, spacing: 2) {
                    Text(saved.displayName)
                    Text("\(saved.provider.label) · \(saved.endpoint) · \(saved.model)")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .onDelete { offsets in
                let targets = offsets.map { savedModels[$0] }
                Task { await deleteSavedModels(targets) }
            }

            Picker("Provider", selection: $newModelProvider) {
                ForEach(OcrProvider.allCases) { p in Text(p.label).tag(p) }
            }
            .onChange(of: newModelProvider) { _, p in
                if p == .gemini { newModelEndpoint = "default" }
            }
            if newModelProvider == .openaiCompatible {
                Picker("Endpoint", selection: $newModelEndpoint) {
                    Text("default").tag("default")
                    ForEach(oaiKeys.map(\.endpoint).filter { $0 != "default" }, id: \.self) { ep in
                        Text(ep).tag(ep)
                    }
                }
            }
            TextField("Model id (e.g. \(newModelProvider.defaultModel))", text: $newModelName)
                .settingsPlainInput()
            TextField("Label (optional)", text: $newModelLabel)
            Button("Add Saved Model") { Task { await addSavedModel() } }
                .disabled(newModelName.trimmingCharacters(in: .whitespaces).isEmpty)
        } header: {
            Text("Saved models")
        } footer: {
            Text("Saved models appear in the retry picker when a page is refused (e.g. a recitation block), so you can hop model, endpoint, or provider in one tap. Swipe to delete.")
        }
    }

    // MARK: - Defaults

    @ViewBuilder
    private var defaultsSection: some View {
        Section {
            Picker("Provider", selection: $prefProvider) {
                ForEach(OcrProvider.allCases) { p in Text(p.label).tag(p) }
            }
            .onChange(of: prefProvider) { old, new in
                if prefModel == old.defaultModel || prefModel.isEmpty { prefModel = new.defaultModel }
                prefsSaved = false
            }
            TextField("Model", text: $prefModel)
                .settingsPlainInput()
                .onChange(of: prefModel) { _, _ in prefsSaved = false }
            VStack(alignment: .leading, spacing: 6) {
                Text("Prompt").font(.caption).foregroundStyle(.secondary)
                TextEditor(text: $prefPrompt)
                    .font(.caption.monospaced())
                    .frame(minHeight: 200)
                    .onChange(of: prefPrompt) { _, _ in prefsSaved = false }
            }
            HStack {
                Button("Reset Prompt") { prefPrompt = OcrDefaults.prompt }
                    .disabled(prefPrompt == OcrDefaults.prompt)
                Spacer()
                Button(prefsSaved ? "Saved" : "Save Defaults") { Task { await savePrefs() } }
                    .buttonStyle(.borderedProminent)
                    .disabled(prefModel.trimmingCharacters(in: .whitespaces).isEmpty || prefsSaved)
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
            keys = try await k
            savedModels = try await m
            error = nil
        } catch {
            self.error = supabaseUserMessage(error)
        }
    }

    private func loadPrefs() async {
        do {
            if let p = try await model.supabaseClient.fetchUserOcrPrefs() {
                prefProvider = p.provider
                prefModel = p.model.isEmpty ? p.provider.defaultModel : p.model
                prefPrompt = p.prompt.isEmpty ? OcrDefaults.prompt : p.prompt
            }
            prefsSaved = true
        } catch {
            self.error = supabaseUserMessage(error)
        }
    }

    private func run(_ work: @MainActor () async throws -> Void) async {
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
        busy = true
        defer { busy = false }
        let result = await model.supabaseClient.testOcrKey(
            provider: provider,
            rawKey: raw.trimmingCharacters(in: .whitespacesAndNewlines),
            baseUrl: baseURL
        )
        keyTestResult = (label, result)
    }

    private func saveKey(provider: OcrProvider, raw: String, baseURL: String?, endpoint: String) async {
        await run {
            try await model.supabaseClient.setOcrKey(
                provider: provider,
                rawKey: raw.trimmingCharacters(in: .whitespacesAndNewlines),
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

    private func deleteSavedModels(_ targets: [SavedOcrModel]) async {
        await run {
            for t in targets {
                try await model.supabaseClient.deleteSavedOcrModel(id: t.id)
            }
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
            prefsSaved = true
        }
    }
}
