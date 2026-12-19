import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// Online-only account surfaces: household sharing, OCR keys/models/prefs,
// feedback, the LLM Cost Center, Data Usage, the interaction-signal opt-out
// and account deletion. Each call mirrors the web client's PostgREST/RPC
// contract exactly (table/view/RPC names + `p_*` parameter names):
//
// - `apps/web/src/household/api.ts`
// - `apps/web/src/import/api.ts` (OCR keys, saved models, `user_ocr_prefs`)
// - `apps/web/src/feedback/api.ts`
// - `apps/web/src/cost/api.ts`, `apps/web/src/datausage/api.ts`
// - `apps/web/src/signals/prefsApi.ts`, `apps/web/src/settings/DangerZoneSection.tsx`
//
// None of these go through the local SQLite cache — like the web, they read
// Supabase directly under the caller's RLS.

// MARK: - JSON value

/// A `Sendable` JSON tree used for RPC parameters and free-form JSONB columns
/// (`audit_log.metadata`, `feedback_reports.payload`).
public enum JSONValue: Sendable, Hashable, Codable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() {
            self = .null
        } else if let b = try? c.decode(Bool.self) {
            self = .bool(b)
        } else if let n = try? c.decode(Double.self) {
            self = .number(n)
        } else if let s = try? c.decode(String.self) {
            self = .string(s)
        } else if let a = try? c.decode([JSONValue].self) {
            self = .array(a)
        } else if let o = try? c.decode([String: JSONValue].self) {
            self = .object(o)
        } else {
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "Unsupported JSON value")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let b): try c.encode(b)
        case .number(let n):
            if n.rounded() == n, abs(n) < 9.0e15 {
                try c.encode(Int64(n))
            } else {
                try c.encode(n)
            }
        case .string(let s): try c.encode(s)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        }
    }

    public var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    /// Compact single-line rendering for UI (audit-log metadata etc.).
    public var compactDescription: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(self), let s = String(data: data, encoding: .utf8) else { return "" }
        return s
    }
}

extension JSONValue: ExpressibleByStringLiteral, ExpressibleByBooleanLiteral, ExpressibleByIntegerLiteral,
    ExpressibleByFloatLiteral, ExpressibleByNilLiteral, ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral {
    public init(stringLiteral value: String) { self = .string(value) }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(integerLiteral value: Int) { self = .number(Double(value)) }
    public init(floatLiteral value: Double) { self = .number(value) }
    public init(nilLiteral: ()) { self = .null }
    public init(arrayLiteral elements: JSONValue...) { self = .array(elements) }
    public init(dictionaryLiteral elements: (String, JSONValue)...) {
        self = .object(Dictionary(elements, uniquingKeysWith: { _, last in last }))
    }
}

// MARK: - Errors

extension SupabaseError {
    /// The PostgREST / GoTrue `message` field when the error body is JSON,
    /// otherwise the raw body. RPCs raise human-readable messages (P0001) that
    /// the web renders verbatim; this is the native equivalent.
    public var serverMessage: String {
        switch self {
        case .httpError(_, let raw):
            if let data = raw.data(using: .utf8),
               let obj = try? JSONDecoder().decode([String: JSONValue].self, from: data) {
                for key in ["message", "msg", "error_description", "error"] {
                    if let s = obj[key]?.stringValue, !s.isEmpty { return s }
                }
            }
            return raw
        case .unauthenticated: return "Sign in required."
        case .invalidResponse(let msg): return msg
        }
    }

    /// True iff the error came from the `require_current_tos()` guard
    /// (mirrors `isTosNotAcceptedError` in `household/api.ts`).
    public var isTosNotAccepted: Bool {
        guard case .httpError = self else { return false }
        return serverMessage.hasPrefix("TOS_NOT_ACCEPTED:")
    }
}

/// Human-readable message for any error thrown by these APIs.
public func supabaseUserMessage(_ error: Error) -> String {
    if let e = error as? SupabaseError { return e.serverMessage }
    return error.localizedDescription
}

/// True iff `error` is a `TOS_NOT_ACCEPTED:` rejection.
public func isTosNotAcceptedError(_ error: Error) -> Bool {
    (error as? SupabaseError)?.isTosNotAccepted ?? false
}

// MARK: - Household models

public enum HouseholdRole: String, Sendable, Codable, Hashable {
    case owner = "OWNER"
    case member = "MEMBER"
}

public struct Household: Sendable, Codable, Hashable, Identifiable {
    public let id: String
    public let name: String
    public let ownerId: String
    public let maxMembers: Int
    public let createdAt: String
    public let updatedAt: String

    enum CodingKeys: String, CodingKey {
        case id, name
        case ownerId = "owner_id"
        case maxMembers = "max_members"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }

    public init(id: String, name: String, ownerId: String, maxMembers: Int = 6, createdAt: String = "", updatedAt: String = "") {
        self.id = id
        self.name = name
        self.ownerId = ownerId
        self.maxMembers = maxMembers
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public struct HouseholdMember: Sendable, Codable, Hashable, Identifiable {
    public let id: String
    public let householdId: String
    public let userId: String
    public let role: HouseholdRole
    public let joinedAt: String
    public let leftAt: String?
    public let attestedTosVersion: Int?
    public let libraryShared: Bool
    public let libraryShareAttestedAt: String?
    public let libraryShareAttestation: String?
    /// Hydrated from `profiles.display_name` (not a column of `household_members`).
    public var displayName: String?

    enum CodingKeys: String, CodingKey {
        case id, role
        case householdId = "household_id"
        case userId = "user_id"
        case joinedAt = "joined_at"
        case leftAt = "left_at"
        case attestedTosVersion = "attested_tos_version"
        case libraryShared = "library_shared"
        case libraryShareAttestedAt = "library_share_attested_at"
        case libraryShareAttestation = "library_share_attestation"
        case displayName = "display_name"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        householdId = try c.decode(String.self, forKey: .householdId)
        userId = try c.decode(String.self, forKey: .userId)
        role = try c.decode(HouseholdRole.self, forKey: .role)
        joinedAt = try c.decodeIfPresent(String.self, forKey: .joinedAt) ?? ""
        leftAt = try c.decodeIfPresent(String.self, forKey: .leftAt)
        attestedTosVersion = try c.decodeIfPresent(Int.self, forKey: .attestedTosVersion)
        libraryShared = try c.decode(Bool.self, forKey: .libraryShared)
        libraryShareAttestedAt = try c.decodeIfPresent(String.self, forKey: .libraryShareAttestedAt)
        libraryShareAttestation = try c.decodeIfPresent(String.self, forKey: .libraryShareAttestation)
        displayName = try c.decodeIfPresent(String.self, forKey: .displayName)
    }

    /// `display_name`, falling back to a short user-id stub for UI labels.
    public var label: String {
        if let displayName, !displayName.isEmpty { return displayName }
        return "Member \(userId.prefix(8))"
    }
}

/// The caller's active household (`getMyHousehold` on the web).
public struct MyHousehold: Sendable, Hashable {
    public let household: Household
    public let members: [HouseholdMember]
    public let role: HouseholdRole
    /// Whether the caller currently shares their library with this household.
    public let libraryShared: Bool

    public var isOwner: Bool { role == .owner }
}

public struct HouseholdInvite: Sendable, Codable, Hashable, Identifiable {
    public let id: String
    public let householdId: String
    public let token: String
    public let createdBy: String
    public let createdAt: String
    public let expiresAt: String
    public let usedAt: String?
    public let usedBy: String?
    public let revokedAt: String?

    enum CodingKeys: String, CodingKey {
        case id, token
        case householdId = "household_id"
        case createdBy = "created_by"
        case createdAt = "created_at"
        case expiresAt = "expires_at"
        case usedAt = "used_at"
        case usedBy = "used_by"
        case revokedAt = "revoked_at"
    }

    /// Unused, unrevoked, and not yet expired.
    public var isPending: Bool {
        guard usedAt == nil, revokedAt == nil else { return false }
        guard let exp = parseSupabaseTimestamp(expiresAt) else { return false }
        return exp > Date()
    }
}

public struct HouseholdInvitePreview: Sendable, Codable, Hashable {
    public let householdId: String
    public let householdName: String
    public let invitedByName: String?
    public let expiresAt: String
    public let revoked: Bool
    public let used: Bool

    enum CodingKeys: String, CodingKey {
        case revoked, used
        case householdId = "household_id"
        case householdName = "household_name"
        case invitedByName = "invited_by_name"
        case expiresAt = "expires_at"
    }

    public var isExpired: Bool {
        guard let exp = parseSupabaseTimestamp(expiresAt) else { return true }
        return exp <= Date()
    }
}

/// Accepts a CookYourBooks invite link or a bare invite token.
public func householdInviteToken(from input: String) -> String? {
    let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty, let parts = URLComponents(string: text) else { return nil }
    let host = parts.host?.lowercased()
    switch parts.scheme?.lowercased() {
    case nil:
        guard text.range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil else { return nil }
        return text
    case "https":
        guard (host == "cookyourbooks.app" || host == "www.cookyourbooks.app"),
              parts.path == "/household/join" else { return nil }
    case "cookyourbooks":
        guard (host == "household" && parts.path == "/join")
                || ((host == nil || host == "") && parts.path == "/household/join") else { return nil }
    default:
        return nil
    }
    let token = parts.queryItems?.first(where: { $0.name == "token" || $0.name == "code" })?.value
    return token.flatMap { $0.isEmpty ? nil : $0 }
}

public struct HouseholdCooldown: Sendable, Codable, Hashable {
    public let userId: String
    public let eligibleAt: String
    public let reason: String?

    enum CodingKeys: String, CodingKey {
        case reason
        case userId = "user_id"
        case eligibleAt = "eligible_at"
    }
}

public struct AuditLogEntry: Sendable, Codable, Hashable, Identifiable {
    public let id: String
    public let actorId: String?
    public let action: String
    public let targetType: String
    public let targetId: String?
    public let householdId: String?
    public let metadata: [String: JSONValue]
    public let createdAt: String

    enum CodingKeys: String, CodingKey {
        case id, action, metadata
        case actorId = "actor_id"
        case targetType = "target_type"
        case targetId = "target_id"
        case householdId = "household_id"
        case createdAt = "created_at"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        actorId = try c.decodeIfPresent(String.self, forKey: .actorId)
        action = try c.decode(String.self, forKey: .action)
        targetType = try c.decodeIfPresent(String.self, forKey: .targetType) ?? ""
        targetId = try c.decodeIfPresent(String.self, forKey: .targetId)
        householdId = try c.decodeIfPresent(String.self, forKey: .householdId)
        metadata = try c.decodeIfPresent([String: JSONValue].self, forKey: .metadata) ?? [:]
        createdAt = try c.decode(String.self, forKey: .createdAt)
    }
}

/// Mirrors `CURRENT_TOS_VERSION` in `apps/web/src/legal/content.ts`.
public let currentTosVersion = 1

/// Default text for the one-time library-sharing rights attestation
/// (`DEFAULT_ATTESTATION` in `LibrarySharingSection.tsx`).
public let defaultLibraryShareAttestation =
    "I own the content in my library or have explicit permission to share it with my household."

// MARK: - OCR models

public enum OcrProvider: String, Sendable, Codable, Hashable, CaseIterable, Identifiable {
    case gemini
    case openaiCompatible = "openai-compatible"

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .gemini: "Google Gemini"
        case .openaiCompatible: "OpenAI-compatible"
        }
    }

    /// `DEFAULT_MODEL_BY_PROVIDER` in `apps/web/src/settings/ocrSettings.ts`.
    public var defaultModel: String {
        switch self {
        case .gemini: "gemini-3.1-flash-lite"
        case .openaiCompatible: "gpt-5.4"
        }
    }

    /// Endpoint slug rule enforced by `ocr_key_set` (`user_ocr_keys_endpoint_slug`).
    public static func isValidEndpointSlug(_ slug: String) -> Bool {
        let scalars = Array(slug.unicodeScalars)
        guard (1...32).contains(scalars.count) else { return false }
        func ok(_ s: Unicode.Scalar, first: Bool) -> Bool {
            if ("a"..."z").contains(s) || ("0"..."9").contains(s) { return true }
            return !first && (s == "_" || s == "-")
        }
        for (i, s) in scalars.enumerated() where !ok(s, first: i == 0) { return false }
        return true
    }

    /// The key test and import worker append their own API routes.
    public static func normalizedBaseURL(_ input: String?) throws -> String? {
        guard let text = input?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        guard let parts = URLComponents(string: text),
              let scheme = parts.scheme?.lowercased(), ["https", "http"].contains(scheme),
              let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.port.map({ (1...65_535).contains($0) }) ?? true,
              !text.unicodeScalars.contains(where: CharacterSet.whitespacesAndNewlines.contains),
              var url = parts.url?.absoluteString else {
            throw SupabaseError.invalidResponse("Enter an HTTP or HTTPS API base URL without credentials, a query, or a fragment.")
        }
        while url.hasSuffix("/") { url.removeLast() }
        return url
    }

    fileprivate func validatedEndpoint(_ endpoint: String) throws -> String {
        let slug = endpoint.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let result = slug.isEmpty ? "default" : slug
        guard Self.isValidEndpointSlug(result) else {
            throw SupabaseError.invalidResponse("Endpoint names must start with a lowercase letter or digit and use up to 32 letters, digits, hyphens, or underscores.")
        }
        guard self != .gemini || result == "default" else {
            throw SupabaseError.invalidResponse("Gemini uses the default endpoint.")
        }
        return result
    }
}

public struct OcrKeySummary: Sendable, Codable, Hashable, Identifiable {
    public let provider: String
    public let endpoint: String
    public let keyFingerprint: String
    public let baseUrl: String?
    public let rotatedAt: String

    public var id: String { "\(provider):\(endpoint)" }
    public var ocrProvider: OcrProvider? { OcrProvider(rawValue: provider) }

    enum CodingKeys: String, CodingKey {
        case provider
        case endpoint
        case keyFingerprint = "key_fingerprint"
        case baseUrl = "base_url"
        case rotatedAt = "rotated_at"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        provider = try c.decode(String.self, forKey: .provider)
        endpoint = try c.decodeIfPresent(String.self, forKey: .endpoint) ?? "default"
        keyFingerprint = try c.decodeIfPresent(String.self, forKey: .keyFingerprint) ?? ""
        baseUrl = try c.decodeIfPresent(String.self, forKey: .baseUrl)
        rotatedAt = try c.decodeIfPresent(String.self, forKey: .rotatedAt) ?? ""
    }
}

public struct OcrKeyTestResult: Sendable, Codable, Hashable {
    public enum Reason: String, Sendable, Codable, Hashable {
        case auth, network, other
    }

    public let ok: Bool
    public let reason: Reason?
    public let message: String?

    public init(ok: Bool, reason: Reason? = nil, message: String? = nil) {
        self.ok = ok
        self.reason = reason
        self.message = message
    }

    /// Plain-language summary matching the web onboarding wizard's buckets.
    public var friendlyMessage: String {
        if ok { return "Key works." }
        switch reason {
        case .auth: return "The provider rejected this key. Double-check it and try again."
        case .network: return "Couldn't reach the provider. Check your connection and try again."
        case .other, .none: return message ?? "The key test failed."
        }
    }
}

public struct SavedOcrModel: Sendable, Codable, Hashable, Identifiable {
    public let id: String
    public let provider: OcrProvider
    public let endpoint: String
    public let model: String
    public let label: String?
    public let sortIndex: Int

    public init(id: String, provider: OcrProvider, endpoint: String = "default", model: String, label: String? = nil, sortIndex: Int = 0) {
        self.id = id
        self.provider = provider
        self.endpoint = endpoint
        self.model = model
        self.label = label
        self.sortIndex = sortIndex
    }

    public init(id: String, provider: String, endpoint: String = "default", model: String, label: String? = nil, sortIndex: Int = 0) {
        self.id = id
        self.provider = OcrProvider(rawValue: provider) ?? .gemini
        self.endpoint = endpoint
        self.model = model
        self.label = label
        self.sortIndex = sortIndex
    }

    enum CodingKeys: String, CodingKey {
        case id, provider, endpoint, model, label
        case sortIndex = "sort_index"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        provider = try c.decode(OcrProvider.self, forKey: .provider)
        endpoint = try c.decodeIfPresent(String.self, forKey: .endpoint) ?? "default"
        model = try c.decode(String.self, forKey: .model)
        label = try c.decodeIfPresent(String.self, forKey: .label)
        sortIndex = try c.decodeIfPresent(Int.self, forKey: .sortIndex) ?? 0
    }

    /// Mirrors `formatSavedModel` on the web: label, else `model · endpoint`.
    public var displayName: String {
        if let label, !label.isEmpty { return label }
        let ep = endpoint == "default" ? provider.label : endpoint
        return "\(model) · \(ep)"
    }
}

public struct UserOcrPrefs: Sendable, Codable, Hashable {
    public let provider: OcrProvider
    public let model: String
    public let prompt: String
    public let updatedAt: String?

    enum CodingKeys: String, CodingKey {
        case provider, model, prompt
        case updatedAt = "updated_at"
    }

    public init(provider: OcrProvider, model: String, prompt: String, updatedAt: String? = nil) {
        self.provider = provider
        self.model = model
        self.prompt = prompt
        self.updatedAt = updatedAt
    }
}

// MARK: - Household shared OCR

/// A row of `household_ocr_config` (`20260622000000_household_ocr_config.sql`,
/// web `HouseholdOcrConfig` in `apps/web/src/import/api.ts`). Carries only a
/// `key_owner_id` pointer — the key itself never leaves Vault.
public struct HouseholdOcrConfig: Sendable, Codable, Hashable {
    public let householdId: String
    public let ocrShareEnabled: Bool
    public let provider: OcrProvider
    public let model: String
    public let prompt: String?
    public let fallbackProvider: OcrProvider?
    public let fallbackModel: String?
    public let keyOwnerId: String
    public let updatedAt: String?

    enum CodingKeys: String, CodingKey {
        case householdId = "household_id"
        case ocrShareEnabled = "ocr_share_enabled"
        case provider, model, prompt
        case fallbackProvider = "fallback_provider"
        case fallbackModel = "fallback_model"
        case keyOwnerId = "key_owner_id"
        case updatedAt = "updated_at"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        householdId = try c.decode(String.self, forKey: .householdId)
        ocrShareEnabled = try c.decodeIfPresent(Bool.self, forKey: .ocrShareEnabled) ?? false
        provider = OcrProvider(rawValue: try c.decodeIfPresent(String.self, forKey: .provider) ?? "") ?? .gemini
        model = try c.decodeIfPresent(String.self, forKey: .model) ?? ""
        prompt = try c.decodeIfPresent(String.self, forKey: .prompt)
        fallbackProvider = try c.decodeIfPresent(String.self, forKey: .fallbackProvider).flatMap(OcrProvider.init(rawValue:))
        fallbackModel = try c.decodeIfPresent(String.self, forKey: .fallbackModel)
        keyOwnerId = try c.decodeIfPresent(String.self, forKey: .keyOwnerId) ?? ""
        updatedAt = try c.decodeIfPresent(String.self, forKey: .updatedAt)
    }

    public init(
        householdId: String,
        ocrShareEnabled: Bool,
        provider: OcrProvider,
        model: String,
        prompt: String? = nil,
        fallbackProvider: OcrProvider? = nil,
        fallbackModel: String? = nil,
        keyOwnerId: String,
        updatedAt: String? = nil
    ) {
        self.householdId = householdId
        self.ocrShareEnabled = ocrShareEnabled
        self.provider = provider
        self.model = model
        self.prompt = prompt
        self.fallbackProvider = fallbackProvider
        self.fallbackModel = fallbackModel
        self.keyOwnerId = keyOwnerId
        self.updatedAt = updatedAt
    }
}

// MARK: - Feedback models

public enum FeedbackKind: String, Sendable, Codable, Hashable, CaseIterable, Identifiable {
    case bug
    case feature

    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .bug: "Bug report"
        case .feature: "Feature request"
        }
    }
}

public enum FeedbackStatus: String, Sendable, Codable, Hashable {
    case new
    case triaged
    case closed
}

public struct FeedbackReport: Sendable, Codable, Hashable, Identifiable {
    public let id: String
    public let ownerId: String
    public let householdId: String?
    public let kind: FeedbackKind
    public let body: String
    public let release: String?
    public let platform: String?
    public let route: String?
    public let sentryEventId: String?
    public let status: FeedbackStatus
    public let createdAt: String

    enum CodingKeys: String, CodingKey {
        case id, kind, body, release, platform, route, status
        case ownerId = "owner_id"
        case householdId = "household_id"
        case sentryEventId = "sentry_event_id"
        case createdAt = "created_at"
    }
}

// MARK: - Cost Center models

public enum LlmUsageGroupBy: String, Sendable, Hashable, CaseIterable {
    case model, provider, member, feature, day
}

/// One row of `public.llm_usage_report` (one LLM query).
public struct LlmUsageRow: Sendable, Codable, Hashable, Identifiable {
    public let id: String
    public let feature: String
    public let ownerId: String
    public let householdId: String?
    public let provider: String
    public let model: String
    public let promptTokens: Int64
    public let completionTokens: Int64
    public let costUsdMicros: Int64
    public let latencyMs: Int64
    public let errorKind: String?
    public let succeeded: Bool
    public let keyOwnerId: String?
    public let keyFingerprint: String?
    public let producedRef: String?
    public let producedKind: String?
    public let createdAt: String

    enum CodingKeys: String, CodingKey {
        case id, feature, provider, model, succeeded
        case ownerId = "owner_id"
        case householdId = "household_id"
        case promptTokens = "prompt_tokens"
        case completionTokens = "completion_tokens"
        case costUsdMicros = "cost_usd_micros"
        case latencyMs = "latency_ms"
        case errorKind = "error_kind"
        case keyOwnerId = "key_owner_id"
        case keyFingerprint = "key_fingerprint"
        case producedRef = "produced_ref"
        case producedKind = "produced_kind"
        case createdAt = "created_at"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        feature = try c.decodeIfPresent(String.self, forKey: .feature) ?? ""
        ownerId = try c.decodeIfPresent(String.self, forKey: .ownerId) ?? ""
        householdId = try c.decodeIfPresent(String.self, forKey: .householdId)
        provider = try c.decodeIfPresent(String.self, forKey: .provider) ?? ""
        model = try c.decodeIfPresent(String.self, forKey: .model) ?? ""
        promptTokens = try c.decodeLenientInt64(.promptTokens)
        completionTokens = try c.decodeLenientInt64(.completionTokens)
        costUsdMicros = try c.decodeLenientInt64(.costUsdMicros)
        latencyMs = try c.decodeLenientInt64(.latencyMs)
        errorKind = try c.decodeIfPresent(String.self, forKey: .errorKind)
        succeeded = try c.decodeIfPresent(Bool.self, forKey: .succeeded) ?? true
        keyOwnerId = try c.decodeIfPresent(String.self, forKey: .keyOwnerId)
        keyFingerprint = try c.decodeIfPresent(String.self, forKey: .keyFingerprint)
        producedRef = try c.decodeIfPresent(String.self, forKey: .producedRef)
        producedKind = try c.decodeIfPresent(String.self, forKey: .producedKind)
        createdAt = try c.decodeIfPresent(String.self, forKey: .createdAt) ?? ""
    }

    public var costUsd: Double { Double(costUsdMicros) / 1_000_000 }
}

/// One bucket of the `llm_usage_summary` rollup RPC.
public struct LlmUsageSummaryRow: Sendable, Codable, Hashable {
    public let bucket: String?
    public let memberId: String?
    public let queries: Int64
    public let promptTokens: Int64
    public let completionTokens: Int64
    public let costUsdMicros: Int64
    public let failures: Int64
    public let avgLatencyMs: Double?

    enum CodingKeys: String, CodingKey {
        case bucket, queries, failures
        case memberId = "member_id"
        case promptTokens = "prompt_tokens"
        case completionTokens = "completion_tokens"
        case costUsdMicros = "cost_usd_micros"
        case avgLatencyMs = "avg_latency_ms"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        bucket = try c.decodeIfPresent(String.self, forKey: .bucket)
        memberId = try c.decodeIfPresent(String.self, forKey: .memberId)
        queries = try c.decodeLenientInt64(.queries)
        promptTokens = try c.decodeLenientInt64(.promptTokens)
        completionTokens = try c.decodeLenientInt64(.completionTokens)
        costUsdMicros = try c.decodeLenientInt64(.costUsdMicros)
        failures = try c.decodeLenientInt64(.failures)
        avgLatencyMs = try c.decodeLenientDouble(.avgLatencyMs)
    }

    public var costUsd: Double { Double(costUsdMicros) / 1_000_000 }
}

/// Totals over a set of `llm_usage_summary` buckets.
public struct LlmUsageTotals: Sendable, Hashable {
    public var queries: Int64 = 0
    public var promptTokens: Int64 = 0
    public var completionTokens: Int64 = 0
    public var costUsdMicros: Int64 = 0
    public var failures: Int64 = 0

    public init(_ rows: [LlmUsageSummaryRow]) {
        for r in rows {
            queries = Self.add(queries, r.queries)
            promptTokens = Self.add(promptTokens, r.promptTokens)
            completionTokens = Self.add(completionTokens, r.completionTokens)
            costUsdMicros = Self.add(costUsdMicros, r.costUsdMicros)
            failures = Self.add(failures, r.failures)
        }
    }

    public var costUsd: Double { Double(costUsdMicros) / 1_000_000 }

    private static func add(_ lhs: Int64, _ rhs: Int64) -> Int64 {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? (rhs < 0 ? .min : .max) : sum
    }
}

// MARK: - Data Usage models

public enum TransferGroupBy: String, Sendable, Hashable, CaseIterable {
    case day, direction, phase
}

/// One row of `public.data_transfer_report` (one sync-cycle phase).
public struct TransferEventRow: Sendable, Codable, Hashable, Identifiable {
    public let id: String
    public let ownerId: String
    public let householdId: String?
    public let cycleId: String
    public let direction: String
    public let phase: String
    public let rows: Int64
    public let bytes: Int64
    public let durationMs: Int64
    public let requests: Int64
    public let createdAt: String

    enum CodingKeys: String, CodingKey {
        case id, direction, phase, rows, bytes, requests
        case ownerId = "owner_id"
        case householdId = "household_id"
        case cycleId = "cycle_id"
        case durationMs = "duration_ms"
        case createdAt = "created_at"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        ownerId = try c.decodeIfPresent(String.self, forKey: .ownerId) ?? ""
        householdId = try c.decodeIfPresent(String.self, forKey: .householdId)
        cycleId = try c.decodeIfPresent(String.self, forKey: .cycleId) ?? ""
        direction = try c.decodeIfPresent(String.self, forKey: .direction) ?? ""
        phase = try c.decodeIfPresent(String.self, forKey: .phase) ?? ""
        rows = try c.decodeLenientInt64(.rows)
        bytes = try c.decodeLenientInt64(.bytes)
        durationMs = try c.decodeLenientInt64(.durationMs)
        requests = try c.decodeLenientInt64(.requests)
        createdAt = try c.decodeIfPresent(String.self, forKey: .createdAt) ?? ""
    }
}

/// One bucket of the `data_transfer_summary` rollup RPC.
public struct TransferSummaryRow: Sendable, Codable, Hashable {
    public let bucket: String?
    public let rows: Int64
    public let bytes: Int64
    public let requests: Int64
    public let durationMs: Int64
    public let eventCount: Int64

    enum CodingKeys: String, CodingKey {
        case bucket, rows, bytes, requests
        case durationMs = "duration_ms"
        case eventCount = "event_count"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        bucket = try c.decodeIfPresent(String.self, forKey: .bucket)
        rows = try c.decodeLenientInt64(.rows)
        bytes = try c.decodeLenientInt64(.bytes)
        requests = try c.decodeLenientInt64(.requests)
        durationMs = try c.decodeLenientInt64(.durationMs)
        eventCount = try c.decodeLenientInt64(.eventCount)
    }
}

// MARK: - Decoding helpers

extension KeyedDecodingContainer {
    /// PostgREST serializes `bigint`/`numeric` as JSON numbers, but some proxies
    /// stringify large values; accept both, treating null/missing as 0.
    func decodeLenientInt64(_ key: Key) throws -> Int64 {
        guard contains(key) else { return 0 }
        if try decodeNil(forKey: key) { return 0 }
        if let value = try? decode(Int64.self, forKey: key) { return value }
        if let text = try? decode(String.self, forKey: key), let value = Int64(text) { return value }
        throw DecodingError.dataCorruptedError(forKey: key, in: self, debugDescription: "Expected a 64-bit integer.")
    }

    func decodeLenientDouble(_ key: Key) throws -> Double? {
        guard contains(key) else { return nil }
        if try decodeNil(forKey: key) { return nil }
        let value = (try? decode(Double.self, forKey: key))
            ?? (try? decode(String.self, forKey: key)).flatMap { Double($0) }
        guard let value, value.isFinite else {
            throw DecodingError.dataCorruptedError(forKey: key, in: self, debugDescription: "Expected a finite number.")
        }
        return value
    }
}

/// Parses a Postgres `timestamptz` as rendered by PostgREST
/// (`2026-07-08T12:00:00.123456+00:00`, fractional seconds optional).
public func parseSupabaseTimestamp(_ raw: String) -> Date? {
    guard !raw.isEmpty else { return nil }
    let plain = ISO8601DateFormatter()
    plain.formatOptions = [.withInternetDateTime]
    if let d = plain.date(from: raw) { return d }
    // Strip fractional seconds (ISO8601DateFormatter only reliably handles 3 digits).
    if let dot = raw.firstIndex(of: ".") {
        var end = raw.index(after: dot)
        var fraction = ""
        while end < raw.endIndex, raw[end].isNumber {
            fraction.append(raw[end])
            end = raw.index(after: end)
        }
        let stripped = String(raw[..<dot]) + String(raw[end...])
        if let d = plain.date(from: stripped) {
            let frac = Double("0." + fraction) ?? 0
            return d.addingTimeInterval(frac)
        }
    }
    return nil
}

/// ISO-8601 (UTC, millisecond precision) for `p_from` / `created_at=gte.` filters.
public func supabaseTimestampString(_ date: Date) -> String {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    f.timeZone = TimeZone(identifier: "UTC")
    return f.string(from: date)
}

// MARK: - API

extension SupabaseClient {
    private static var decoder: JSONDecoder { JSONDecoder() }

    private func encodeParams(_ params: [String: JSONValue]) throws -> Data {
        try JSONEncoder().encode(params)
    }

    @discardableResult
    private func callRPC(_ name: String, _ params: [String: JSONValue] = [:]) async throws -> Data {
        try await rpc(name, jsonBody: try encodeParams(params))
    }

    private func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        do {
            return try Self.decoder.decode(T.self, from: data)
        } catch {
            throw SupabaseError.invalidResponse("\(T.self): \(error)")
        }
    }

    /// Scalar RPC result (`text` / `uuid` returns arrive as a bare JSON string).
    private func decodeScalarString(_ data: Data) throws -> String {
        guard let value = try? Self.decoder.decode(String.self, from: data),
              !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SupabaseError.invalidResponse("Expected an identifier from the server.")
        }
        return value
    }

    private func requireUserId() async throws -> String {
        try await validSession().userId
    }

    private static func sinceISO(days: Int?, asOf: Date) -> String? {
        guard let days, days > 0 else { return nil }
        return supabaseTimestampString(asOf.addingTimeInterval(-Double(days) * 86_400))
    }

    // MARK: Household — reads

    /// Active household for the caller, or nil (`getMyHousehold`).
    public func fetchMyHousehold() async throws -> MyHousehold? {
        let uid = try await requireUserId()
        let activeMembers = [
            URLQueryItem(name: "select", value: "*"),
            URLQueryItem(name: "left_at", value: "is.null"),
        ]
        // Admin RLS can expose more memberships than one PostgREST page.
        let ownData = try await restSelect(table: "household_members", queryItems: activeMembers + [
            URLQueryItem(name: "user_id", value: "eq.\(uid)"),
        ])
        guard let mine = try decode([HouseholdMember].self, ownData).first else { return nil }

        let hhData = try await restSelect(table: "households", queryItems: [
            URLQueryItem(name: "select", value: "*"),
            URLQueryItem(name: "id", value: "eq.\(mine.householdId)"),
        ])
        guard let household = try decode([Household].self, hhData).first else {
            throw SupabaseError.invalidResponse("The household is unavailable. Refresh your session and try again.")
        }

        let memberData = try await restSelect(table: "household_members", queryItems: activeMembers + [
            URLQueryItem(name: "household_id", value: "eq.\(household.id)"),
        ])
        var members = try decode([HouseholdMember].self, memberData)
        guard let currentMembership = members.first(where: { $0.userId == mine.userId }) else { return nil }
        let names = (try? await fetchDisplayNames(userIds: members.map(\.userId))) ?? [:]
        for i in members.indices {
            members[i].displayName = names[members[i].userId] ?? nil
        }
        members.sort { a, b in
            if a.role != b.role { return a.role == .owner }
            return a.joinedAt < b.joinedAt
        }
        return MyHousehold(household: household, members: members, role: currentMembership.role, libraryShared: currentMembership.libraryShared)
    }

    /// `profiles.display_name` for a set of user ids (publicly readable).
    public func fetchDisplayNames(userIds: [String]) async throws -> [String: String?] {
        let unique = Array(Set(userIds.filter { !$0.isEmpty })).sorted()
        guard !unique.isEmpty else { return [:] }
        let data = try await restSelect(table: "profiles", queryItems: [
            URLQueryItem(name: "select", value: "id,display_name"),
            URLQueryItem(name: "id", value: "in.(\(unique.joined(separator: ",")))"),
        ])
        struct Row: Decodable {
            let id: String
            let display_name: String?
        }
        var out: [String: String?] = [:]
        for row in try decode([Row].self, data) { out[row.id] = row.display_name }
        return out
    }

    /// Invites for the caller's household, newest first (owner-visible).
    public func listHouseholdInvites(householdId: String) async throws -> [HouseholdInvite] {
        let data = try await restSelect(table: "household_invites", queryItems: [
            URLQueryItem(name: "select", value: "*"),
            URLQueryItem(name: "household_id", value: "eq.\(householdId)"),
            URLQueryItem(name: "order", value: "created_at.desc"),
        ])
        return try decode([HouseholdInvite].self, data)
    }

    /// Current rejoin cooldown, or nil if eligible now.
    public func fetchHouseholdCooldown() async throws -> HouseholdCooldown? {
        let uid = try await requireUserId()
        guard let data = try? await restSelect(table: "household_join_cooldowns", queryItems: [
            URLQueryItem(name: "select", value: "*"),
            URLQueryItem(name: "user_id", value: "eq.\(uid)"),
        ]), let row = (try? decode([HouseholdCooldown].self, data))?.first
        else { return nil }
        if let eligible = parseSupabaseTimestamp(row.eligibleAt), eligible <= Date() { return nil }
        return row
    }

    /// Preview a household for an invite token (`preview_household_invite`).
    public func previewHouseholdInvite(token: String) async throws -> HouseholdInvitePreview? {
        let data = try await callRPC("preview_household_invite", ["p_token": .string(token)])
        return try decode([HouseholdInvitePreview].self, data).first
    }

    /// Audit log entries scoped to the caller (their actions + their household).
    public func listAuditLog(limit: Int = 100) async throws -> [AuditLogEntry] {
        let data = try await restSelect(table: "audit_log", queryItems: [
            URLQueryItem(name: "select", value: "*"),
            URLQueryItem(name: "order", value: "created_at.desc"),
            URLQueryItem(name: "limit", value: String(limit)),
        ])
        return try decode([AuditLogEntry].self, data)
    }

    // MARK: Household — mutations
    //
    // Callers must re-mint the session afterwards (`refreshSession()`) so the
    // `household_id` JWT claim — and therefore RLS household visibility —
    // reflects the new membership immediately.

    /// Returns the new household id.
    @discardableResult
    public func createHousehold(name: String) async throws -> String {
        try decodeScalarString(try await callRPC("create_household", ["p_name": .string(name)]))
    }

    public func renameHousehold(householdId: String, name: String) async throws {
        try await callRPC("rename_household", ["p_household_id": .string(householdId), "p_name": .string(name)])
    }

    public func deleteHousehold(householdId: String) async throws {
        try await callRPC("delete_household", ["p_household_id": .string(householdId)])
    }

    /// Mints an invite and returns its token (`invite_to_household`).
    public func createHouseholdInvite(householdId: String) async throws -> String {
        try decodeScalarString(try await callRPC("invite_to_household", ["p_household_id": .string(householdId)]))
    }

    public func revokeHouseholdInvite(inviteId: String) async throws {
        try await callRPC("revoke_household_invite", ["p_invite_id": .string(inviteId)])
    }

    /// Joins via token; returns the household id (`accept_household_invite`).
    @discardableResult
    public func acceptHouseholdInvite(token: String) async throws -> String {
        try decodeScalarString(try await callRPC("accept_household_invite", ["p_token": .string(token)]))
    }

    public func leaveHousehold() async throws {
        try await callRPC("leave_household")
    }

    public func removeHouseholdMember(userId: String) async throws {
        try await callRPC("remove_household_member", ["p_user_id": .string(userId)])
    }

    public func transferHouseholdOwnership(newOwnerId: String) async throws {
        try await callRPC("transfer_household_ownership", ["p_new_owner_id": .string(newOwnerId)])
    }

    /// Toggle whole-library sharing. Enabling requires the rights attestation.
    /// The caller handles a ToS rejection and records consent explicitly.
    public func setLibrarySharing(householdId: String, enabled: Bool, attestation: String? = nil) async throws {
        var params: [String: JSONValue] = [
            "p_household_id": .string(householdId),
            "p_enabled": .bool(enabled),
        ]
        if let attestation { params["p_attestation"] = .string(attestation) }
        try await callRPC("set_library_sharing", params)
    }

    // MARK: Household shared OCR

    /// The caller's household OCR config, if any — RLS scopes the table to
    /// the caller's household (`getHouseholdOcrConfig`).
    public func fetchHouseholdOcrConfig() async throws -> HouseholdOcrConfig? {
        let data = try await restSelect(table: "household_ocr_config", queryItems: [
            URLQueryItem(name: "select", value: "household_id,ocr_share_enabled,provider,model,prompt,fallback_provider,fallback_model,key_owner_id,updated_at"),
            URLQueryItem(name: "limit", value: "1"),
        ])
        return try decode([HouseholdOcrConfig].self, data).first
    }

    /// Owner-only `set_household_ocr_config`. Mirrors the web form: a blank
    /// model falls back to the provider default, a blank prompt / missing
    /// fallback / nil key owner are omitted so the RPC defaults apply
    /// (`p_key_owner_id` null ⇒ the owner). Enabling fails server-side when
    /// the key owner has no key for `provider`.
    public func setHouseholdOcrConfig(
        householdId: String,
        enabled: Bool,
        provider: OcrProvider,
        model: String,
        prompt: String? = nil,
        fallbackProvider: OcrProvider? = nil,
        fallbackModel: String? = nil,
        keyOwnerId: String? = nil
    ) async throws {
        func blankToNil(_ value: String?) -> String? {
            guard let t = value?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
            return t
        }
        var params: [String: JSONValue] = [
            "p_household_id": .string(householdId),
            "p_enabled": .bool(enabled),
            "p_provider": .string(provider.rawValue),
            "p_model": .string(blankToNil(model) ?? provider.defaultModel),
        ]
        if let prompt = blankToNil(prompt) { params["p_prompt"] = .string(prompt) }
        if let fallbackProvider {
            params["p_fallback_provider"] = .string(fallbackProvider.rawValue)
            if let fallbackModel = blankToNil(fallbackModel) { params["p_fallback_model"] = .string(fallbackModel) }
        }
        if let keyOwnerId = blankToNil(keyOwnerId) { params["p_key_owner_id"] = .string(keyOwnerId) }
        try await callRPC("set_household_ocr_config", params)
    }

    // MARK: Terms of Service

    public func acceptTos(version: Int = currentTosVersion) async throws {
        try await callRPC("accept_tos", ["p_version": .number(Double(version))])
    }

    public func fetchMyTosVersion() async throws -> Int {
        let uid = try await requireUserId()
        let data = try await restSelect(table: "profiles", queryItems: [
            URLQueryItem(name: "select", value: "tos_version"),
            URLQueryItem(name: "id", value: "eq.\(uid)"),
        ])
        struct Row: Decodable { let tos_version: Int? }
        return (try? decode([Row].self, data))?.first?.tos_version ?? 0
    }

    // MARK: OCR keys (Vault)

    /// The caller's stored keys. Projects only display-safe columns —
    /// `vault_secret_id` is column-revoked from `authenticated`.
    public func listOcrKeys() async throws -> [OcrKeySummary] {
        let data = try await restSelect(table: "user_ocr_keys", queryItems: [
            URLQueryItem(name: "select", value: "provider,endpoint,key_fingerprint,base_url,rotated_at"),
        ])
        return try decode([OcrKeySummary].self, data)
    }

    /// Store / rotate a key in Vault (`ocr_key_set`). Gemini supports only the
    /// `default` endpoint; OpenAI-compatible keys may use any slug.
    public func setOcrKey(provider: OcrProvider, rawKey: String, baseUrl: String? = nil, endpoint: String = "default") async throws {
        let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard key.unicodeScalars.count >= 8 else {
            throw SupabaseError.invalidResponse("OCR key looks too short.")
        }
        var params: [String: JSONValue] = [
            "p_provider": .string(provider.rawValue),
            "p_raw_key": .string(key),
            "p_endpoint": .string(try provider.validatedEndpoint(endpoint)),
        ]
        if provider == .openaiCompatible, let base = try OcrProvider.normalizedBaseURL(baseUrl) {
            params["p_base_url"] = .string(base)
        }
        do {
            try await callRPC("ocr_key_set", params)
        } catch SupabaseError.unauthenticated {
            throw SupabaseError.unauthenticated
        } catch {
            // Database and transport errors can contain request data.
            throw SupabaseError.invalidResponse("Couldn't save the OCR key. Try again.")
        }
    }

    public func deleteOcrKey(provider: OcrProvider, endpoint: String = "default") async throws {
        try await callRPC("ocr_key_delete", [
            "p_provider": .string(provider.rawValue),
            "p_endpoint": .string(try provider.validatedEndpoint(endpoint)),
        ])
    }

    /// Tests a freshly typed key with a zero-token provider call.
    public func testOcrKey(provider: OcrProvider, rawKey: String, baseUrl: String? = nil) async -> OcrKeyTestResult {
        let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return OcrKeyTestResult(ok: false, reason: .auth) }
        var body: [String: JSONValue] = ["provider": .string(provider.rawValue), "apiKey": .string(key)]
        if provider == .openaiCompatible {
            do {
                if let base = try OcrProvider.normalizedBaseURL(baseUrl) { body["baseUrl"] = .string(base) }
            } catch {
                return OcrKeyTestResult(ok: false, reason: .other, message: supabaseUserMessage(error))
            }
        }
        do {
            let data = try await invokeFunction("ocr-key-test", jsonBody: try encodeParams(body))
            // Provider responses may echo credentials. Decode only the outcome.
            struct Outcome: Decodable {
                let ok: Bool
                let reason: String?
            }
            let result = try Self.decoder.decode(Outcome.self, from: data)
            return OcrKeyTestResult(ok: result.ok, reason: result.reason.flatMap(OcrKeyTestResult.Reason.init(rawValue:)))
        } catch SupabaseError.unauthenticated {
            return OcrKeyTestResult(ok: false, reason: .other, message: "Sign in to test an OCR key.")
        } catch {
            return OcrKeyTestResult(ok: false, reason: .network)
        }
    }

    // MARK: Saved OCR models

    public func listSavedOcrModels() async throws -> [SavedOcrModel] {
        let data = try await restSelect(table: "user_ocr_models", queryItems: [
            URLQueryItem(name: "select", value: "id,provider,endpoint,model,label,sort_index"),
            URLQueryItem(name: "order", value: "sort_index.asc,created_at.asc"),
        ])
        return try decode([SavedOcrModel].self, data)
    }

    public func addSavedOcrModel(provider: OcrProvider, endpoint: String = "default", model: String, label: String? = nil) async throws {
        let name = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw SupabaseError.invalidResponse("Enter a model ID.") }
        let endpoint = try provider.validatedEndpoint(endpoint)
        let uid = try await requireUserId()
        let trimmedLabel = label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let row: [String: JSONValue] = [
            "owner_id": .string(uid),
            "provider": .string(provider.rawValue),
            "endpoint": .string(endpoint),
            "model": .string(name),
            "label": trimmedLabel.isEmpty ? .null : .string(trimmedLabel),
        ]
        try await restInsert(table: "user_ocr_models", jsonBody: try encodeParams(row), returnRepresentation: false)
    }

    public func deleteSavedOcrModel(id: String) async throws {
        try await restDelete(table: "user_ocr_models", filterQuery: [URLQueryItem(name: "id", value: "eq.\(id)")])
    }

    // MARK: OCR prefs

    public func fetchUserOcrPrefs() async throws -> UserOcrPrefs? {
        let data = try await restSelect(table: "user_ocr_prefs", queryItems: [
            URLQueryItem(name: "select", value: "provider,model,prompt,updated_at"),
        ])
        return try decode([UserOcrPrefs].self, data).first
    }

    public func setUserOcrPrefs(provider: OcrProvider, model: String, prompt: String) async throws {
        try await callRPC("user_ocr_prefs_set", [
            "p_provider": .string(provider.rawValue),
            "p_model": .string(model),
            "p_prompt": .string(prompt),
        ])
    }

    // MARK: Feedback

    /// Writes the durable `feedback_reports` row via `feedback_submit`; returns its id.
    @discardableResult
    public func submitFeedback(
        kind: FeedbackKind,
        body: String,
        payload: JSONValue? = nil,
        release: String? = nil,
        platform: String? = nil,
        route: String? = nil,
        sentryEventId: String? = nil
    ) async throws -> String {
        let params: [String: JSONValue] = [
            "p_kind": .string(kind.rawValue),
            "p_body": .string(body),
            "p_payload": payload ?? .null,
            "p_release": release.map(JSONValue.string) ?? .null,
            "p_platform": platform.map(JSONValue.string) ?? .null,
            "p_route": route.map(JSONValue.string) ?? .null,
            "p_sentry_event_id": sentryEventId.map(JSONValue.string) ?? .null,
        ]
        return try decodeScalarString(try await callRPC("feedback_submit", params))
    }

    /// Convenience: a titled report. The server stores a single `body`, so the
    /// title becomes its first line.
    @discardableResult
    public func submitFeedback(
        category: FeedbackKind,
        title: String,
        description: String,
        diagnostics: JSONValue?,
        release: String? = nil,
        platform: String? = nil,
        route: String? = nil
    ) async throws -> String {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let d = description.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = [t, d].filter { !$0.isEmpty }.joined(separator: "\n\n")
        return try await submitFeedback(
            kind: category, body: body, payload: diagnostics,
            release: release, platform: platform, route: route
        )
    }

    /// The caller's own reports, newest first (scoped to `owner_id` so an
    /// admin's "my reports" view means what it says).
    public func listMyFeedbackReports(limit: Int = 100) async throws -> [FeedbackReport] {
        let uid = try await requireUserId()
        let data = try await restSelect(table: "feedback_reports", queryItems: [
            URLQueryItem(name: "select", value: "id,owner_id,household_id,kind,body,release,platform,route,sentry_event_id,status,created_at"),
            URLQueryItem(name: "owner_id", value: "eq.\(uid)"),
            URLQueryItem(name: "order", value: "created_at.desc"),
            URLQueryItem(name: "limit", value: String(limit)),
        ])
        return try decode([FeedbackReport].self, data)
    }

    // MARK: LLM Cost Center

    public func fetchLlmUsageSummary(days: Int? = 30, groupBy: LlmUsageGroupBy = .model, asOf: Date = Date()) async throws -> [LlmUsageSummaryRow] {
        var params: [String: JSONValue] = ["p_group_by": .string(groupBy.rawValue)]
        if let from = Self.sinceISO(days: days, asOf: asOf) { params["p_from"] = .string(from) }
        return try decode([LlmUsageSummaryRow].self, try await callRPC("llm_usage_summary", params))
    }

    public func fetchLlmUsageReport(limit: Int = 500, days: Int? = nil, asOf: Date = Date()) async throws -> [LlmUsageRow] {
        var items = [
            URLQueryItem(name: "select", value: "*"),
            URLQueryItem(name: "order", value: "created_at.desc"),
            URLQueryItem(name: "limit", value: String(limit)),
        ]
        if let from = Self.sinceISO(days: days, asOf: asOf) { items.append(URLQueryItem(name: "created_at", value: "gte.\(from)")) }
        return try decode([LlmUsageRow].self, try await restSelect(table: "llm_usage_report", queryItems: items))
    }

    // MARK: Data Usage

    public func fetchDataTransferSummary(days: Int? = 30, groupBy: TransferGroupBy = .day, asOf: Date = Date()) async throws -> [TransferSummaryRow] {
        var params: [String: JSONValue] = ["p_group_by": .string(groupBy.rawValue)]
        if let from = Self.sinceISO(days: days, asOf: asOf) { params["p_from"] = .string(from) }
        return try decode([TransferSummaryRow].self, try await callRPC("data_transfer_summary", params))
    }

    public func fetchDataTransferReport(limit: Int = 500, days: Int? = nil, asOf: Date = Date()) async throws -> [TransferEventRow] {
        var items = [
            URLQueryItem(name: "select", value: "*"),
            URLQueryItem(name: "order", value: "created_at.desc"),
            URLQueryItem(name: "limit", value: String(limit)),
        ]
        if let from = Self.sinceISO(days: days, asOf: asOf) { items.append(URLQueryItem(name: "created_at", value: "gte.\(from)")) }
        return try decode([TransferEventRow].self, try await restSelect(table: "data_transfer_report", queryItems: items))
    }

    // MARK: Privacy & Danger Zone

    /// `profiles.share_interaction_signals`, or nil if the profile row/column is
    /// missing (callers keep their cached value; the server still enforces).
    public func fetchShareInteractionSignals() async throws -> Bool? {
        let uid = try await requireUserId()
        let data = try await restSelect(table: "profiles", queryItems: [
            URLQueryItem(name: "select", value: "share_interaction_signals"),
            URLQueryItem(name: "id", value: "eq.\(uid)"),
        ])
        struct Row: Decodable { let share_interaction_signals: Bool? }
        return try decode([Row].self, data).first?.share_interaction_signals
    }

    public func setShareInteractionSignals(_ enabled: Bool) async throws {
        let uid = try await requireUserId()
        try await restUpdate(
            table: "profiles",
            filterQuery: [URLQueryItem(name: "id", value: "eq.\(uid)")],
            jsonBody: try encodeParams(["share_interaction_signals": .bool(enabled)])
        )
    }

    /// Irrevocably deletes the caller's account and all their data
    /// (`delete_my_account`). The caller should sign out afterwards.
    public func deleteMyAccount() async throws {
        try await callRPC("delete_my_account")
    }
}
