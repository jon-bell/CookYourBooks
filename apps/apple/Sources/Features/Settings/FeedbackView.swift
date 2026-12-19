import CookYourBooksSync
import Foundation
import SwiftUI

/// Send feedback / bug reports and review your own reports — native port of
/// `FeedbackDialog` + `FeedbackReportList`. The durable row is written via the
/// `feedback_submit` RPC with device + sync diagnostics attached as `payload`.
struct FeedbackView: View {
    @Environment(AppModel.self) private var model

    @State private var kind: FeedbackKind = .bug
    @State private var title = ""
    @State private var message = ""
    @State private var includeDiagnostics = true
    @State private var showDiagnostics = false
    @State private var submitting = false
    @State private var error: String?
    @State private var notice: String?

    @State private var reports: [FeedbackReport] = []
    @State private var loadingReports = false
    @State private var reportsError: String?
    @State private var reportsRequest: UUID?

    private var isOffline: Bool { model.session?.accessToken.isEmpty != false }

    private var reportBody: String {
        [title, message].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    private var canSubmit: Bool {
        !submitting && !isOffline && !reportBody.isEmpty && reportBody.unicodeScalars.count <= 20_000
    }

    var body: some View {
        Form {
            if isOffline {
                Section {
                    SettingsMessage(text: "Sign in to send feedback — reports are tied to your account so we can follow up.", kind: .info)
                }
            }

            Section {
                Picker("Type", selection: $kind) {
                    ForEach(FeedbackKind.allCases) { k in Text(k.label).tag(k) }
                }
                .pickerStyle(.segmented)
                TextField(kind == .bug ? "What went wrong?" : "What would you like?", text: $title)
                VStack(alignment: .leading, spacing: 4) {
                    Text(kind == .bug ? "Steps to reproduce, what you expected, what happened" : "Details")
                        .font(.caption).foregroundStyle(.secondary)
                    TextEditor(text: $message)
                        .frame(minHeight: 140)
                }
                if reportBody.unicodeScalars.count > 20_000 {
                    SettingsMessage(text: "Reports can be up to 20,000 characters.")
                }
            } header: {
                Text("New report")
            }
            .disabled(submitting)

            Section {
                Toggle("Attach diagnostics", isOn: $includeDiagnostics)
                if includeDiagnostics {
                    DisclosureGroup("What's included", isExpanded: $showDiagnostics) {
                        Text(diagnosticsPreview)
                            .font(.caption2.monospaced())
                            .textSelection(.enabled)
                            .foregroundStyle(.secondary)
                    }
                }
            } footer: {
                Text("Diagnostics include the app version, OS, sync status, the last sync summary, recent screens and taps, the sync log, recent errors, and the last search's timing. No recipe content is sent.")
            }

            if let error { Section { SettingsMessage(text: error) } }
            if let notice { Section { SettingsMessage(text: notice, kind: .success) } }

            Section {
                Button {
                    Task { await submit() }
                } label: {
                    HStack {
                        Spacer()
                        if submitting { ProgressView().controlSize(.small) }
                        Text(submitting ? "Sending…" : "Send Report")
                        Spacer()
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(!canSubmit)
            }

            if !isOffline {
                Section {
                    if loadingReports && reports.isEmpty {
                        ProgressView()
                    } else if let reportsError {
                        SettingsMessage(text: reportsError)
                    } else if reports.isEmpty {
                        Text("You haven't sent any reports yet.").foregroundStyle(.secondary)
                    }
                    ForEach(reports) { report in
                        reportRow(report)
                    }
                } header: {
                    Text("Your reports")
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Send Feedback")
        .settingsInlineTitle()
        .task { await loadReports() }
        .refreshable { await loadReports() }
    }

    private func reportRow(_ report: FeedbackReport) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Image(systemName: report.kind == .bug ? "ladybug" : "lightbulb")
                    .foregroundStyle(.secondary)
                Text(report.body.split(separator: "\n").first.map(String.init) ?? report.body)
                    .lineLimit(2)
                Spacer()
                statusBadge(report.status)
            }
            Text("\(report.kind.label) · \(SettingsFormat.timestamp(report.createdAt))")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }

    private func statusBadge(_ status: FeedbackStatus) -> some View {
        let label: String
        let color: Color
        switch status {
        case .new:
            label = "New"
            color = .blue
        case .triaged:
            label = "Triaged"
            color = .orange
        case .closed:
            label = "Closed"
            color = .green
        }
        return Text(label)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(color.opacity(0.15), in: Capsule())
            .foregroundStyle(color)
    }

    // MARK: - Diagnostics

    private var diagnostics: JSONValue {
        var device: [String: JSONValue] = [
            "release": .string(AppBuildInfo.release),
            "platform": .string(AppBuildInfo.platform),
            "os": .string(ProcessInfo.processInfo.operatingSystemVersionString),
            "language": .string(Locale.current.identifier),
            "timeZone": .string(TimeZone.current.identifier),
            "localTime": .string(supabaseTimestampString(Date())),
            "online": .bool(model.isOnline),
            "environment": .string(SentryTelemetry.environment),
        ]
        let sentry = SentryTelemetry.status
        device["sentry"] = .object([
            "initialized": .bool(sentry.initialized),
            "dsnHost": sentry.dsnHost.map(JSONValue.string) ?? .null,
            "skipReason": sentry.skipReason.map(JSONValue.string) ?? .null,
        ])
        #if os(iOS)
        device["idiom"] = "ios"
        #elseif os(macOS)
        device["idiom"] = "macos"
        #endif
        var sync: [String: JSONValue] = [
            "pendingOutbox": .number(Double(model.pendingOutboxCount)),
            "isSyncing": .bool(model.isSyncing),
            "hasHouseholdClaim": .bool(model.session?.householdId != nil),
            "lastSyncHadError": .bool(model.lastSyncError != nil),
            // Sanitized: status + recognized code only, never a raw server response body.
            "lastSyncError": model.lastSyncError.map { JSONValue.string(AppDiagnostics.sanitizeErrorMessage($0)) } ?? .null,
            "realtime": .string(String(describing: model.realtimeState)),
        ]
        if let r = model.lastSyncReport {
            sync["lastReport"] = .object([
                "usedSnapshot": .bool(r.usedSnapshot),
                "collectionsPulled": .number(Double(r.collectionsPulled)),
                "recipesPulled": .number(Double(r.recipesPulled)),
                "bodiesPulled": .number(Double(r.bodiesPulled)),
                "auxiliaryRowsPulled": .number(Double(r.auxiliaryRowsPulled)),
                "rowsRemoved": .number(Double(r.rowsRemoved)),
                "outboxPushed": .number(Double(r.outboxPushed)),
                "bytesPulled": .number(Double(r.bytesPulled)),
                "durationMs": .number(r.durationMs.rounded()),
                "pushFailed": .bool(r.pushError != nil),
                "warningCount": .number(Double(r.warnings.count)),
                "bytesPushed": .number(Double(r.transfer?.totalUp ?? 0)),
                "requests": .number(Double(r.transfer?.totalRequests ?? 0)),
            ])
        }
        let diag = AppDiagnostics.shared
        var payload: [String: JSONValue] = [
            "device": .object(device),
            "sync": .object(sync),
            "breadcrumbs": diag.breadcrumbsJSON,
            "syncLog": diag.syncLogJSON,
            "consoleTail": diag.consoleTailJSON,
        ]
        if let search = diag.lastSearchJSON { payload["search"] = search }
        return .object(payload)
    }

    private static func encode(_ value: JSONValue, pretty: Bool) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = pretty ? [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes] : [.sortedKeys]
        return try? encoder.encode(value)
    }

    private var diagnosticsPreview: String {
        guard let data = Self.encode(diagnostics, pretty: true), let s = String(data: data, encoding: .utf8) else { return "" }
        return s
    }

    // MARK: - Actions

    private func submit() async {
        guard canSubmit else { return }
        submitting = true
        error = nil
        notice = nil
        defer { submitting = false }
        let route = "settings/feedback"
        let body = reportBody
        // Snapshot once so Sentry and the durable row carry identical evidence.
        let payload: JSONValue? = includeDiagnostics ? diagnostics : nil
        AppDiagnostics.shared.track("feedback.submit", data: ["kind": kind.rawValue])
        // Two sinks, like the web client: Sentry first (never throws; nil when it's off),
        // then the durable `feedback_submit` row linked by the returned event id.
        let sentryEventId = await SentryTelemetry.captureFeedback(
            kind: kind.rawValue,
            body: body,
            route: route,
            payload: payload.flatMap { Self.encode($0, pretty: true) },
            context: [
                "online": String(model.isOnline),
                "breadcrumbCount": String(AppDiagnostics.shared.breadcrumbs().count),
                "lastSyncError": model.lastSyncError.map(AppDiagnostics.sanitizeErrorMessage) ?? "",
            ]
        )
        do {
            try await model.supabaseClient.submitFeedback(
                kind: kind,
                body: body,
                payload: payload,
                release: AppBuildInfo.release,
                platform: AppBuildInfo.platform,
                route: route,
                sentryEventId: sentryEventId
            )
            title = ""
            message = ""
            notice = "Thanks! Your report was sent."
            await loadReports()
        } catch {
            AppDiagnostics.shared.recordError(error, context: "feedback submit")
            self.error = supabaseUserMessage(error)
        }
    }

    private func loadReports() async {
        guard !isOffline else { return }
        let request = UUID()
        reportsRequest = request
        loadingReports = true
        defer {
            if reportsRequest == request { loadingReports = false }
        }
        do {
            let rows = try await model.supabaseClient.listMyFeedbackReports()
            guard reportsRequest == request, !Task.isCancelled else { return }
            reports = rows
            reportsError = nil
        } catch {
            guard reportsRequest == request, !Task.isCancelled else { return }
            reportsError = supabaseUserMessage(error)
        }
    }
}
