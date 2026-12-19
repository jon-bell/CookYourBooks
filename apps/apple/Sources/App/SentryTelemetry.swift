import CookYourBooksSync
import Foundation
#if canImport(Sentry)
import Sentry
#endif

/// Native Sentry integration (`sentry-cocoa`), the Swift counterpart of
/// `apps/web/src/sentry.ts` on Capacitor: same `cyb-capacitor` project (DSN …/4),
/// `sendDefaultPii = false`, user identity = Supabase UUID only (never email),
/// 10% tracing, and dev builds opted out unless `SENTRY_ENABLE_DEV=1`.
///
/// Everything compiles without the Sentry package (`#if canImport(Sentry)`): the
/// calls become no-ops and `status.skipReason` says why, so `swiftc -parse` and
/// package-less builds resolve cleanly.
enum SentryTelemetry {
    /// Public ingest-only DSN — matches `DSN_CAPACITOR` in `apps/web/src/sentry.ts`.
    static let defaultDSN = "https://95f056bdf526b045e58cba49100bc71c@sentry-cyb.work.ripley.cloud/4"
    static let tracesSampleRate = 0.1

    struct Status: Sendable, Hashable {
        var initialized: Bool
        var dsnHost: String?
        var release: String
        var environment: String
        var platform: String
        var skipReason: String?
    }

    private static let state = StateBox()

    static var status: Status { state.get() }
    static var isEnabled: Bool { state.get().initialized }

    static var release: String {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "0"
        let build = info["CFBundleVersion"] as? String ?? "0"
        return "cookyourbooks-apple@\(version)+\(build)"
    }

    static var environment: String {
        #if DEBUG
        "development"
        #else
        "production"
        #endif
    }

    static var platform: String {
        #if os(iOS)
        "native-ios"
        #elseif os(macOS)
        "native-macos"
        #else
        "native"
        #endif
    }

    // MARK: - Lifecycle

    /// Initialize once on launch (idempotent).
    static func start() {
        let env = ProcessInfo.processInfo.environment
        let info = Bundle.main.infoDictionary ?? [:]
        let configured = [env["SENTRY_DSN"], info["SENTRY_DSN"] as? String]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty && !$0.contains("$(") }
        let dsn = configured ?? defaultDSN
        var status = Status(
            initialized: false,
            dsnHost: URL(string: dsn)?.host,
            release: release,
            environment: environment,
            platform: platform,
            skipReason: nil
        )
        guard !state.get().initialized else { return }

        #if DEBUG
        if env["SENTRY_ENABLE_DEV"] != "1" {
            status.skipReason = "dev build (set SENTRY_ENABLE_DEV=1 to opt in)"
            state.set(status)
            return
        }
        #endif

        #if canImport(Sentry)
        let releaseName = status.release
        let environmentName = status.environment
        SentrySDK.start { options in
            options.dsn = dsn
            options.releaseName = releaseName
            options.environment = environmentName
            options.sendDefaultPii = false
            options.tracesSampleRate = NSNumber(value: tracesSampleRate)
            #if os(iOS)
            options.attachScreenshot = false
            options.attachViewHierarchy = false
            #endif
            options.enableAutoBreadcrumbTracking = true
            options.maxBreadcrumbs = 100
        }
        SentrySDK.configureScope { scope in
            scope.setTag(value: platform, key: "platform")
        }
        status.initialized = SentrySDK.isEnabled
        if !status.initialized { status.skipReason = "SentrySDK.start did not enable the SDK" }
        #else
        status.skipReason = "Sentry package not linked into this build"
        #endif
        state.set(status)
    }

    /// Tag events with the Supabase user UUID only — never email or display name.
    static func setUser(id: String?) {
        #if canImport(Sentry)
        guard isEnabled else { return }
        if let id, !id.isEmpty, id != "local-offline" {
            SentrySDK.setUser(User(userId: id))
        } else {
            SentrySDK.setUser(nil)
        }
        #endif
    }

    static func addBreadcrumb(category: String, message: String, data: [String: String] = [:]) {
        #if canImport(Sentry)
        guard isEnabled else { return }
        let crumb = Breadcrumb(level: .info, category: category)
        crumb.message = message
        if !data.isEmpty { crumb.data = data }
        SentrySDK.addBreadcrumb(crumb)
        #endif
    }

    static func captureError(_ error: any Error, context: String) {
        #if canImport(Sentry)
        guard isEnabled, !(error is CancellationError) else { return }
        // Never ship the raw error: a `SupabaseError.httpError` carries the full
        // PostgREST/GoTrue response body. Report the type + a sanitized summary only.
        let sanitized = NSError(
            domain: String(describing: type(of: error)),
            code: (error as? SupabaseError).flatMap { e -> Int? in
                if case .httpError(let status, _) = e { return status }
                return nil
            } ?? (error as NSError).code,
            userInfo: [NSLocalizedDescriptionKey: AppDiagnostics.sanitizeError(error)]
        )
        SentrySDK.capture(error: sanitized) { scope in
            scope.setTag(value: context, key: "context")
        }
        #endif
    }

    // MARK: - Reports

    /// User-initiated "Send Logs to Sentry" (the web `SyncDebugDialog.uploadLogs` pattern):
    /// one info event carrying the diagnostics JSON as an attachment. Returns the event
    /// id once the envelope has been flushed, or nil when Sentry is off / dropped it.
    static func captureDiagnosticsAttachment(
        json: Data,
        filename: String = "sync-diagnostics.json",
        message: String = "Sync logs (user-initiated upload)",
        tags: [String: String] = ["report": "sync-logs"],
        context: [String: String] = [:]
    ) async -> String? {
        #if canImport(Sentry)
        guard isEnabled else { return nil }
        let id = SentrySDK.capture(message: message) { scope in
            scope.setLevel(.info)
            for (k, v) in tags { scope.setTag(value: v, key: k) }
            if !context.isEmpty { scope.setContext(value: context, key: "sync") }
            scope.addAttachment(Attachment(data: json, filename: filename, contentType: "application/json"))
        }
        let eventId = id.sentryIdString
        guard id != SentryId.empty else { return nil }
        await flush(timeout: 3)
        return eventId
        #else
        return nil
        #endif
    }

    /// Feedback fan-out, mirroring `sendToSentry` in `apps/web/src/feedback/api.ts`:
    /// a scoped message event (+ JSON attachment when diagnostics are included) and a
    /// linked User Feedback entry. Never throws — the durable `feedback_submit` row is
    /// what the user is waiting on. Returns the event id for `p_sentry_event_id`.
    static func captureFeedback(
        kind: String,
        body: String,
        route: String,
        payload: Data?,
        context: [String: String] = [:]
    ) async -> String? {
        #if canImport(Sentry)
        guard isEnabled else { return nil }
        let title = AppDiagnostics.truncate(
            body.split(whereSeparator: \.isWhitespace).joined(separator: " "), 120
        )
        let id = SentrySDK.capture(message: "Feedback (\(kind)): \(title)") { scope in
            scope.setTag(value: "feedback", key: "report")
            scope.setTag(value: kind, key: "feedback_kind")
            scope.setLevel(kind == "bug" ? .error : .info)
            var ctx = context
            ctx["kind"] = kind
            ctx["route"] = route
            ctx["release"] = release
            ctx["platform"] = platform
            scope.setContext(value: ctx, key: "feedback")
            if let payload {
                scope.addAttachment(Attachment(data: payload, filename: "feedback-payload.json", contentType: "application/json"))
            }
        }
        guard id != SentryId.empty else { return nil }
        let feedback = UserFeedback(eventId: id)
        feedback.comments = body
        SentrySDK.capture(userFeedback: feedback)
        await flush(timeout: 3)
        return id.sentryIdString
        #else
        return nil
        #endif
    }

    /// `SentrySDK.flush` blocks; keep it off the caller's executor.
    static func flush(timeout: TimeInterval) async {
        #if canImport(Sentry)
        guard isEnabled else { return }
        await Task.detached(priority: .utility) {
            SentrySDK.flush(timeout: timeout)
        }.value
        #endif
    }

    // MARK: - State

    private final class StateBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value = Status(
            initialized: false, dsnHost: nil, release: "", environment: "", platform: "",
            skipReason: "not started"
        )
        func get() -> Status { lock.withLock { value } }
        func set(_ v: Status) { lock.withLock { value = v } }
    }
}
