import Foundation

// Settings parity — native ports of the web AI-settings sections that the
// Apple app was missing:
//   - `RewriteSettingsSection` / `RemixSettingsSection` → `user_rewrite_prefs`
//     / `user_remix_prefs` (read via PostgREST, written via the security-definer
//     `user_rewrite_prefs_set` / `user_remix_prefs_set` RPCs).
//   - `CoverSettingsSection` → `user_cover_prefs` + `user_cover_prefs_set`.
//   - `FallbackModelSection` → the per-device "Fallback model" (web keeps it in
//     localStorage `cookyourbooks.ocr.fallback.v1`; here `UserDefaults`, same
//     key and JSON shape).
//   - `OcrStorageSection` → `clear_my_import_storage('all')` + `imports`
//     bucket removal (web `deleteOcrStorage({ kind: 'all' })`).

/// Default model + prompt constants mirrored from the web settings modules.
/// Keep in sync with `apps/web/src/settings/rewriteSettings.ts`,
/// `apps/web/src/settings/remixSettings.ts` and `apps/web/src/recipe/coverApi.ts`.
public enum AISettingsDefaults {
    /// `DEFAULT_REWRITE_PROMPT`.
    public static let rewritePrompt = #"""
You are a cooking assistant. You will receive a JSON object describing a recipe's instructions. For each instruction, break compound sentences into atomic single-action steps suitable for hands-free Cook Mode display.

Return ONLY valid JSON (no markdown, no commentary) with this exact shape:

{
  "rewritten": [
    {
      "instructionId": "<echo the input id verbatim>",
      "simplifiedSteps": [
        {
          "text": "<one action>",
          "durationSec": <integer or null>,
          "temperature": { "value": <number>, "unit": "FAHRENHEIT" | "CELSIUS" } | null,
          "notes": "<short hint>" | null
        }
      ]
    }
  ]
}

Rules:
- One step per atomic action: one verb + one object, plus optional duration.
- If the source mentions a duration ("for 2 minutes", "about 30 seconds"), extract it as integer seconds in durationSec ("2 minutes" -> 120, "30 seconds" -> 30). If no duration is mentioned, omit the field or use null.
- If the source mentions a temperature ("over medium-high heat", "350F"), keep it on the relevant step.
- Echo each input instructionId verbatim so we can match results back to the source steps.
- Do not invent new instructions; only rephrase what is present.
- Do not include the original sentence as a step — only the atomic rewrites.
- No markdown, no code fences, JSON only.

Example input:
{
  "instructions": [
    {
      "id": "abc",
      "stepNumber": 1,
      "text": "Heat a large frying pan over medium-high heat, add the cumin and coriander seeds and toast for about 2 minutes, shaking the pan."
    }
  ]
}

Example output:
{
  "rewritten": [
    {
      "instructionId": "abc",
      "simplifiedSteps": [
        { "text": "Heat a large frying pan over medium-high heat" },
        { "text": "Add the cumin and coriander seeds to the pan" },
        { "text": "Toast the seeds, shaking the pan", "durationSec": 120 }
      ]
    }
  ]
}
"""#

    /// `DEFAULT_REMIX_PROMPT` (the worker also falls back to it when blank).
    public static let remixPrompt = #"""
You are a cooking assistant. You will receive a recipe as JSON and a freeform transformation request from the user (e.g. "make it a sheet-pan dinner", "swap the beef for lamb", "make it vegetarian", "halve it"). Apply the request and return the COMPLETE transformed recipe.

Return ONLY valid JSON (no markdown, no code blocks) with this exact shape:
{
  "recipes": [
    {
      "title": "Transformed Recipe Title",
      "yield": { "type": "exact", "value": 4.0, "unit": "PEOPLE" },
      "timeEstimate": "30 minutes",
      "equipment": ["sheet pan"],
      "description": "Optional one-line headnote about the change.",
      "ingredients": [
        { "type": "measured", "name": "flour", "quantity": { "type": "exact", "value": 250.0, "unit": "GRAM" } },
        { "type": "vague", "name": "salt", "description": "to taste" }
      ],
      "instructions": [
        { "stepNumber": 1, "text": "Mix the flour and salt.", "consumedIngredients": [{ "ingredientName": "flour", "quantity": { "type": "exact", "value": 250.0, "unit": "GRAM" } }, { "ingredientName": "salt", "vague": true }] }
      ]
    }
  ]
}

Rules:
- Return exactly ONE recipe in "recipes": the transformed version of the input.
- Apply the user's request faithfully — you MAY add, remove, replace, or re-quantify ingredients and rewrite, add, or drop steps to make the change coherent — but keep everything the request doesn't touch intact.
- Keep it a complete, cookable recipe: every ingredient should be used by a step, and every step should be actionable.
- Give it a title that reflects the change (e.g. "Sheet-Pan <Original>", "Lamb <Original>").
- INGREDIENT TYPE must be exactly "measured" (with quantity) or "vague" (with description). Never use a quantity-type word ("exact"/"fractional"/"range") as the ingredient type.
- QUANTITY TYPES are "exact" ({ value, unit }), "fractional" ({ whole, numerator, denominator, unit }), or "range" ({ min, max, unit }).
- UNITS: CUP, TABLESPOON, TEASPOON, FLUID_OUNCE, OUNCE, POUND, MILLILITER, LITER, DECILITER, GRAM, KILOGRAM, WHOLE, PEOPLE, PINCH, DASH, HANDFUL, TO_TASTE.
- temperature: null or { "value": 350, "unit": "FAHRENHEIT" } / "CELSIUS".
- yield uses the PEOPLE unit for serving counts and WHOLE for non-serving yields (cookies, loaves).
- consumedIngredients on each step lists which ingredients it uses; for measured items include their quantity, for vague items use { "ingredientName": "...", "vague": true }.
- No markdown, no code fences, JSON only.
"""#

    /// `DEFAULT_COVER_MODEL` (also the server-side default in `user_cover_prefs_set`).
    public static let coverModel = "gemini-3.1-flash-image"

    /// `DEFAULT_COVER_PROMPT`. `RECIPE NAME`, `<INGREDIENTS>` and
    /// `<INSTRUCTIONS>` are substituted per recipe by the worker.
    public static let coverPrompt = #"""
A thumbnail to put on a recipe card for this recipe, RECIPE NAME, composed as a wide 3:2 landscape (horizontal) image that fills the entire frame. Ingredients <INGREDIENTS>. Instructions <INSTRUCTIONS>. Photographic food image only — do not render any text, words, letters, numbers, labels, captions, or watermarks anywhere on the image.
"""#
}

/// `user_cover_prefs` row (web `UserCoverPrefs`).
public struct UserCoverPrefs: Sendable, Hashable {
    public let model: String
    public let prompt: String
    public let updatedAt: String?

    public init(model: String, prompt: String, updatedAt: String? = nil) {
        self.model = model
        self.prompt = prompt
        self.updatedAt = updatedAt
    }

    /// Saved model, else `AISettingsDefaults.coverModel`.
    public var effectiveModel: String {
        let m = model.trimmingCharacters(in: .whitespacesAndNewlines)
        return m.isEmpty ? AISettingsDefaults.coverModel : m
    }

    /// Saved prompt, else `AISettingsDefaults.coverPrompt`.
    public var effectivePrompt: String {
        prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? AISettingsDefaults.coverPrompt : prompt
    }
}

/// The per-device OCR "Fallback model" (web `FallbackPrefs`). Snapshotted onto
/// each new import batch; an empty `provider` means "no fallback".
public struct FallbackModelPrefs: Sendable, Hashable, Codable {
    /// `OcrProvider` raw value, or `""` for none.
    public var provider: String
    public var model: String
    /// Named OpenAI-compatible endpoint slug; `""` = the default endpoint.
    public var endpoint: String

    public static let storageKey = "cookyourbooks.ocr.fallback.v1"
    /// `DEFAULT_FALLBACK_PROVIDER` / `DEFAULT_FALLBACK_MODEL`.
    public static let defaultProvider = OcrProvider.openaiCompatible
    public static let defaultModel = "gpt-5.4"
    public static let `default` = FallbackModelPrefs(
        provider: defaultProvider.rawValue, model: defaultModel, endpoint: ""
    )

    public init(provider: String, model: String, endpoint: String = "") {
        self.provider = provider
        self.model = model
        self.endpoint = endpoint
    }

    public init(provider: OcrProvider?, model: String, endpoint: String = "") {
        self.init(provider: provider?.rawValue ?? "", model: model, endpoint: endpoint)
    }

    public var ocrProvider: OcrProvider? { OcrProvider(rawValue: provider) }

    /// Tolerant decode matching web `loadFallbackPrefs`: unknown providers
    /// become "none", missing / non-string fields become `""`.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let rawProvider = (try? c.decodeIfPresent(String.self, forKey: .provider)) ?? nil
        provider = rawProvider.flatMap(OcrProvider.init(rawValue:))?.rawValue ?? ""
        model = ((try? c.decodeIfPresent(String.self, forKey: .model)) ?? nil) ?? ""
        endpoint = ((try? c.decodeIfPresent(String.self, forKey: .endpoint)) ?? nil) ?? ""
    }

    /// Unset → the defaults; unreadable → "none" (same as the web's catch branch).
    public static func load(from defaults: UserDefaults = .standard) -> FallbackModelPrefs {
        guard let raw = defaults.string(forKey: storageKey) else { return .default }
        guard let data = raw.data(using: .utf8),
              let prefs = try? JSONDecoder().decode(FallbackModelPrefs.self, from: data)
        else { return FallbackModelPrefs(provider: "", model: "", endpoint: "") }
        return prefs
    }

    /// The stored preference, or nil when nothing has ever been stored (so the
    /// caller may apply defaults). Unlike `load`, an explicit "None" choice is
    /// returned as non-nil with `provider == ""` — callers must honour it and
    /// never substitute the default fallback. Unreadable blobs decode as
    /// explicit "none", matching `load`.
    public static func loadStored(from defaults: UserDefaults = .standard) -> FallbackModelPrefs? {
        guard defaults.object(forKey: storageKey) != nil else { return nil }
        return load(from: defaults)
    }

    /// The user explicitly chose "None" — no fallback model must be used.
    public var isExplicitlyDisabled: Bool { provider.isEmpty }

    /// Stored as the same JSON string the web writes to localStorage.
    public func save(to defaults: UserDefaults = .standard) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(self), let raw = String(data: data, encoding: .utf8) else { return }
        defaults.set(raw, forKey: Self.storageKey)
    }

    /// Port of `resolveImportFallback`: the provider/model/endpoint triple to
    /// snapshot onto a new batch, or nil when no fallback is configured. A
    /// blank model falls back to `defaultModel`; Gemini never carries an endpoint.
    public var resolved: SavedOcrModel? {
        guard let provider = ocrProvider else { return nil }
        let m = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let ep = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        return SavedOcrModel(
            id: "fallback",
            provider: provider,
            endpoint: provider == .openaiCompatible && !ep.isEmpty ? ep : "default",
            model: m.isEmpty ? Self.defaultModel : m
        )
    }
}

extension SupabaseClient {
    // MARK: Rewrite / remix prefs

    /// `user_rewrite_prefs` (nil when the user hasn't saved any).
    public func fetchUserRewritePrefs() async throws -> AIJobPrefs? {
        try await fetchAIJobPrefs(.rewrite)
    }

    /// `user_rewrite_prefs_set(p_provider, p_model, p_prompt)`. The model is
    /// trimmed (web `model.trim()`); the prompt is sent verbatim.
    public func setUserRewritePrefs(_ prefs: AIJobPrefs) async throws {
        try await setJobPrefs("user_rewrite_prefs_set", prefs)
    }

    /// `user_remix_prefs` (nil when the user hasn't saved any).
    public func fetchUserRemixPrefs() async throws -> AIJobPrefs? {
        try await fetchAIJobPrefs(.remix)
    }

    /// `user_remix_prefs_set(p_provider, p_model, p_prompt)`.
    public func setUserRemixPrefs(_ prefs: AIJobPrefs) async throws {
        try await setJobPrefs("user_remix_prefs_set", prefs)
    }

    private func setJobPrefs(_ rpcName: String, _ prefs: AIJobPrefs) async throws {
        let body = try JSONSerialization.data(withJSONObject: [
            "p_provider": prefs.provider.rawValue,
            "p_model": prefs.model.trimmingCharacters(in: .whitespacesAndNewlines),
            "p_prompt": prefs.prompt,
        ], options: [.sortedKeys])
        _ = try await rpc(rpcName, jsonBody: body)
    }

    // MARK: Cover prefs

    /// `user_cover_prefs` (nil when unset).
    public func fetchUserCoverPrefs() async throws -> UserCoverPrefs? {
        let data = try await restSelect(table: "user_cover_prefs", queryItems: [
            URLQueryItem(name: "select", value: "model,prompt,updated_at"),
            URLQueryItem(name: "limit", value: "1"),
        ])
        guard let row = ((try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]])?.first else { return nil }
        return UserCoverPrefs(
            model: row["model"] as? String ?? "",
            prompt: row["prompt"] as? String ?? "",
            updatedAt: row["updated_at"] as? String
        )
    }

    /// `user_cover_prefs_set(p_model, p_prompt)`; a blank model is stored as
    /// the server default.
    public func setUserCoverPrefs(model: String, prompt: String) async throws {
        let body = try JSONSerialization.data(withJSONObject: [
            "p_model": model.trimmingCharacters(in: .whitespacesAndNewlines),
            "p_prompt": prompt,
        ], options: [.sortedKeys])
        _ = try await rpc("user_cover_prefs_set", jsonBody: body)
    }

    // MARK: OCR storage

    /// storage-js caps `remove()` at 1000 paths; the web chunks at 500.
    static let importStorageRemoveChunk = 500

    /// Deletes every OCR source image the user has uploaded (web
    /// `deleteOcrStorage({ kind: 'all' })`): `clear_my_import_storage('all')`
    /// clears the path columns server-side and returns the object paths, which
    /// are then removed from the `imports` bucket in chunks. Recipes promoted
    /// from those pages are untouched. Returns the number of objects removed.
    @discardableResult
    public func clearAllMyImportStorage() async throws -> Int {
        let body = try JSONSerialization.data(withJSONObject: ["p_scope": "all", "p_id": NSNull()], options: [.sortedKeys])
        let data = try await rpc("clear_my_import_storage", jsonBody: body)
        let paths = ((try? JSONSerialization.jsonObject(with: data)) as? [Any])?
            .compactMap { $0 as? String }
            .filter { !$0.isEmpty } ?? []
        var removed = 0
        var start = 0
        while start < paths.count {
            let end = min(start + Self.importStorageRemoveChunk, paths.count)
            do {
                try await storageRemove(bucket: Self.importsBucket, paths: Array(paths[start..<end]))
            } catch {
                // The DB columns are already cleared, so the remaining objects
                // are orphaned rather than referenced; say how far we got.
                throw SupabaseError.invalidResponse(
                    "Cleared \(start) of \(paths.count) bucket objects, then storage delete failed: \(error.localizedDescription)"
                )
            }
            removed += end - start
            start = end
        }
        return removed
    }
}
