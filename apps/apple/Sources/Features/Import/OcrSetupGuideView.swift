import CookYourBooksSync
import SwiftUI

/// First-run OCR onboarding — native twin of web `OcrSetupGuide` (the banner)
/// folded together with `OcrOnboardingWizard` (get a Gemini API key → paste →
/// live-validate with `ocr-key-test` → store in Vault via `ocr_key_set`).
/// Everything technical (OpenAI-compatible endpoints, model, prompt) stays
/// behind the "Advanced setup" link to `LlmSettingsView`.
///
/// Renders as plain rows so it can sit inside any `List` / `Form` `Section`.
/// Each control is its own row (or uses a borderless style) so tapping one
/// never triggers its neighbours.
struct OcrSetupGuideRows: View {
    @Environment(AppModel.self) private var model

    /// Called once a key has validated and been saved.
    var onConfigured: @MainActor () -> Void = {}

    @State private var key = ""
    @State private var isChecking = false
    @State private var errorMessage: String?
    @State private var done = false
    @State private var showSteps = false

    static let aiStudioURL = URL(string: "https://aistudio.google.com/apikey")!

    var body: some View {
        Group {
            VStack(alignment: .leading, spacing: 6) {
                Label("Set up importing first", systemImage: "key.fill")
                    .font(.headline)
                    .foregroundStyle(Color.orange)
                Text("To import recipes from photos and PDFs, connect a Gemini API key from Google AI Studio — it takes about a minute. Or, if you're in a household, ask the owner to share theirs.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Text("When you use AI import, rewrite/remix, or cover generation, uploaded page photos, PDFs, or recipe text are sent to the third-party AI provider you configure (Google Gemini or your chosen OpenAI-compatible endpoint).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 2)

            if done {
                Label("You're all set! Importing is ready to go.", systemImage: "checkmark.seal.fill")
                    .foregroundStyle(Color.green)
            } else {
                DisclosureGroup("How to get a Gemini API key", isExpanded: $showSteps) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("1. Open Google AI Studio (button below).")
                        Text("2. Sign in with your Google account if asked.")
                        Text("3. Tap **Create API key**.")
                        Text("4. Tap **Copy**, then come back and paste it here.")
                    }
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                }

                Link(destination: Self.aiStudioURL) {
                    Label("Open Google AI Studio", systemImage: "arrow.up.right.square")
                }

                SecureField("Paste your Gemini key (starts with “AIza”)", text: $key)
                    .textContentType(.password)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .onSubmit(submit)
                    .onChange(of: key) { _, _ in errorMessage = nil }

                Button(action: submit) {
                    HStack {
                        if isChecking { ProgressView().controlSize(.small) }
                        Text(isChecking ? "Checking…" : "Check & Save Key")
                    }
                }
                .disabled(isChecking || key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !model.canUseCloudImport)

                if let errorMessage {
                    Label(errorMessage, systemImage: "exclamationmark.triangle")
                        .font(.footnote)
                        .foregroundStyle(Color.red)
                }
            }

            NavigationLink {
                LlmSettingsView()
            } label: {
                Label("Advanced setup (other providers, models)", systemImage: "slider.horizontal.3")
                    .font(.footnote)
            }
        }
    }

    private func submit() {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isChecking else { return }
        isChecking = true
        errorMessage = nil
        let client = model.supabaseClient
        Task {
            defer { isChecking = false }
            let result = await client.testOcrKey(provider: .gemini, rawKey: trimmed)
            guard result.ok else {
                errorMessage = Self.friendlyError(result)
                return
            }
            do {
                try await client.setOcrKey(provider: .gemini, rawKey: trimmed)
                key = ""
                // Saving a key doesn't change existing OCR preferences: prefs
                // that still point at e.g. an OpenAI-compatible provider with
                // no key keep importing disabled. Verify, and if needed point
                // the prefs at Gemini (keeping any custom prompt) before
                // reporting success.
                var cfg = try await client.getEffectiveOcrConfig()
                if cfg?.isConfigured != true {
                    try await client.setUserOcrPrefs(
                        provider: .gemini, model: OcrProvider.gemini.defaultModel, prompt: cfg?.prompt ?? ""
                    )
                    cfg = try await client.getEffectiveOcrConfig()
                }
                guard cfg?.isConfigured == true else {
                    errorMessage = "Your key is saved, but importing still isn't set up. Open Advanced setup to choose Gemini as your provider."
                    return
                }
                done = true
                onConfigured()
            } catch {
                errorMessage = importErrorMessage(error)
            }
        }
    }

    /// Same buckets as the web wizard's `friendlyError`.
    static func friendlyError(_ result: OcrKeyTestResult) -> String {
        switch result.reason {
        case .auth: "That key didn't work. Make sure you copied the whole thing — it should start with “AIza”."
        case .network: "Couldn't reach Google. Check your internet connection and try again."
        default: result.message ?? "Something went wrong checking that key. Double-check it and try again."
        }
    }
}

/// Loads whether OCR is usable (own key, or a household-shared config) —
/// web `getEffectiveOcrConfig() !== null`, tightened to `isConfigured`
/// so prefs without a key still prompt for one.
enum OcrSetupState {
    @MainActor
    static func isConfigured(model: AppModel) async -> Bool? {
        guard model.canUseCloudImport else { return nil }
        do {
            let cfg = try await model.supabaseClient.getEffectiveOcrConfig()
            return Task.isCancelled ? nil : (cfg?.isConfigured ?? false)
        } catch {
            // Unknown (offline / transient) — don't nag with the guide.
            return nil
        }
    }
}
