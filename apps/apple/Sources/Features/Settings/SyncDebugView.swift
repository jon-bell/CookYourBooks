import CookYourBooksData
import CookYourBooksSync
import Foundation
import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Power-user sync inspector — native port of `SyncDebugDialog.tsx`: live status,
/// the outbox queue, sync watermarks, the last cycle's transfer breakdown, the live
/// sync log, Sentry runtime status, plus **Copy Diagnostics JSON** and **Send Logs to
/// Sentry**. Polls the repository and `AppDiagnostics.shared` once a second while open.
struct SyncDebugView: View {
    @Environment(AppModel.self) private var model

    @State private var outbox: [OutboxRecord] = []
    @State private var outboxTotal = 0
    @State private var watermarks: [SyncStateRecord] = []
    @State private var vectorCount = 0
    @State private var syncLog: [AppDiagnostics.SyncLogEntry] = []
    @State private var consoleTail: [AppDiagnostics.ConsoleEntry] = []
    @State private var loadError: String?
    @State private var lastRevision = -1
    @State private var upload: UploadState = .idle
    @State private var copied = false
    @State private var showInfoLogs = true

    private static let outboxLimit = 200

    enum UploadState: Equatable {
        case idle
        case sending
        case sent(String)
        case failed(String)
    }

    var body: some View {
        Form {
            statusSection
            actionsSection
            outboxSection
            transferSection
            watermarkSection
            syncLogSection
            if !consoleTail.isEmpty { consoleSection }
            sentrySection
        }
        .formStyle(.grouped)
        .navigationTitle("Sync Diagnostics")
        .task { await poll() }
    }

    // MARK: - Sections

    private var statusSection: some View {
        Section("Status") {
            row("Network", model.isOnline ? "Online" : "Offline", tint: model.isOnline ? .green : .orange)
            row("Realtime", realtimeLabel, tint: model.realtimeState == .subscribed ? .green : .secondary)
            row("Sync", model.isSyncing ? "Syncing…" : "Idle")
            if let finished = model.lastSyncFinishedAt {
                row("Last cycle", finished.formatted(.relative(presentation: .named)))
            }
            if let r = model.lastSyncReport {
                row("Last cycle took", "\(Int(r.durationMs.rounded())) ms\(r.usedSnapshot ? " · snapshot" : "")")
                row("Pulled", "\(r.collectionsPulled) collections · \(r.recipesPulled) recipes · \(r.bodiesPulled) bodies · \(r.auxiliaryRowsPulled) other")
                row("Pushed / removed", "\(r.outboxPushed) pushed · \(r.rowsRemoved) removed")
            }
            row("Pending writes", "\(model.pendingOutboxCount)")
            row("Local vectors", vectorCount.formatted())
            row("Household claim", model.session?.householdId == nil ? "None" : "Present")
            if let error = model.lastSyncError {
                SettingsMessage(text: error)
            }
            if let loadError {
                SettingsMessage(text: loadError)
            }
        }
    }

    private var actionsSection: some View {
        Section {
            Button {
                Task { await model.syncNow() }
            } label: {
                Label(model.isSyncing ? "Syncing…" : "Sync Now", systemImage: "arrow.triangle.2.circlepath")
            }
            .disabled(!model.canSync)

            Button {
                model.restartRealtime()
            } label: {
                Label("Reconnect Realtime", systemImage: "antenna.radiowaves.left.and.right")
            }
            .disabled(model.session?.accessToken.isEmpty != false)

            Button {
                copyDiagnostics()
            } label: {
                Label(copied ? "Copied" : "Copy Diagnostics JSON", systemImage: copied ? "checkmark" : "doc.on.doc")
            }

            Button {
                Task { await sendToSentry() }
            } label: {
                switch upload {
                case .idle: Label("Send Logs to Sentry", systemImage: "paperplane")
                case .sending: Label("Uploading…", systemImage: "paperplane")
                case .sent: Label("Sent to Sentry", systemImage: "checkmark.circle")
                case .failed: Label("Send Logs to Sentry", systemImage: "exclamationmark.triangle")
                }
            }
            .disabled(upload == .sending)

            switch upload {
            case .sent(let id):
                Text("Event \(id)").font(.caption.monospaced()).textSelection(.enabled).foregroundStyle(.secondary)
            case .failed(let message):
                SettingsMessage(text: message)
            default:
                EmptyView()
            }
        } header: {
            Text("Actions")
        } footer: {
            Text("Diagnostics contain sync counters, timings, ids and error messages — never recipe content.")
        }
    }

    private var outboxSection: some View {
        Section {
            if outbox.isEmpty {
                Text("Nothing waiting to upload.").foregroundStyle(.secondary)
            }
            ForEach(outbox) { entry in
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text(entry.kind).font(.callout.monospaced())
                        Spacer()
                        if entry.attempts > 0 {
                            Text("\(entry.attempts) attempt\(entry.attempts == 1 ? "" : "s")")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.orange)
                        }
                    }
                    Text(entry.entityId).font(.caption2.monospaced()).foregroundStyle(.secondary).lineLimit(1)
                    Text("Queued \(Self.date(ms: entry.enqueuedAt).formatted(.relative(presentation: .named)))")
                        .font(.caption2).foregroundStyle(.secondary)
                    if let err = entry.lastError, !err.isEmpty {
                        Text(err).font(.caption2).foregroundStyle(.red).lineLimit(3)
                    }
                }
                .textSelection(.enabled)
            }
            if outboxTotal > outbox.count {
                Text("…and \(outboxTotal - outbox.count) more").font(.caption).foregroundStyle(.secondary)
            }
        } header: {
            Text("Outbox (\(outboxTotal))")
        } footer: {
            Text("Pushed oldest-first; a failing entry stays at the head and is retried next cycle.")
        }
    }

    @ViewBuilder
    private var transferSection: some View {
        if let transfer = model.lastSyncReport?.transfer {
            Section("Last cycle transfer") {
                row("Total", "↓ \(Self.bytes(transfer.totalDown)) · ↑ \(Self.bytes(transfer.totalUp)) · \(transfer.totalRequests) requests")
                ForEach(transfer.phases.sorted { $0.key < $1.key }.filter { $0.value.requests > 0 }, id: \.key) { entry in
                    let p = entry.value
                    HStack {
                        Text(entry.key).font(.caption.monospaced())
                        Spacer()
                        Text("↓ \(Self.bytes(p.bytesDown)) ↑ \(Self.bytes(p.bytesUp)) · \(p.requests) req · \(p.rows) rows · \(Int(p.durationMs.rounded())) ms")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private var watermarkSection: some View {
        Section("Watermarks (\(watermarks.count))") {
            if watermarks.isEmpty {
                Text("No cursors yet — the next sync is a full pull.").foregroundStyle(.secondary)
            }
            ForEach(watermarks, id: \.topic) { w in
                VStack(alignment: .leading, spacing: 2) {
                    Text(Self.shortTopic(w.topic)).font(.caption.monospaced())
                    Text(w.highWaterTs.isEmpty ? "mark \(w.highWaterMark)" : "\(w.highWaterTs) · \(Self.shortId(w.highWaterId))")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                    if let err = w.lastError, !err.isEmpty {
                        Text(err).font(.caption2).foregroundStyle(.red)
                    }
                }
                .textSelection(.enabled)
            }
        }
    }

    private var syncLogSection: some View {
        Section {
            Toggle("Show info entries", isOn: $showInfoLogs)
            let entries = syncLog.reversed().filter { showInfoLogs || $0.level != .info }
            if entries.isEmpty {
                Text("No sync activity logged yet.").foregroundStyle(.secondary)
            }
            ForEach(entries) { e in
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(e.level.rawValue.uppercased())
                            .font(.caption2.weight(.bold).monospaced())
                            .foregroundStyle(Self.color(e.level))
                        Text(e.message).font(.caption)
                        Spacer()
                        Text(e.at.formatted(date: .omitted, time: .standard))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    if !e.data.isEmpty {
                        Text(e.data.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(4)
                    }
                }
                .textSelection(.enabled)
            }
        } header: {
            Text("Sync log (\(syncLog.count))")
        }
    }

    private var consoleSection: some View {
        Section("Recent errors (\(consoleTail.count))") {
            ForEach(consoleTail.reversed()) { e in
                VStack(alignment: .leading, spacing: 2) {
                    Text(e.text).font(.caption2.monospaced()).foregroundStyle(e.level == .error ? .red : .orange)
                    Text(e.at.formatted(date: .omitted, time: .standard)).font(.caption2).foregroundStyle(.secondary)
                }
                .textSelection(.enabled)
            }
        }
    }

    private var sentrySection: some View {
        let s = SentryTelemetry.status
        return Section("Sentry") {
            row("Initialized", s.initialized ? "Yes" : "No", tint: s.initialized ? .green : .orange)
            row("DSN host", s.dsnHost ?? "—")
            row("Release", s.release)
            row("Environment", s.environment)
            row("Platform", s.platform)
            if let reason = s.skipReason {
                row("Skip reason", reason)
            }
        }
    }

    // MARK: - Data

    private func poll() async {
        while !Task.isCancelled {
            reload()
            try? await Task.sleep(for: .seconds(1))
        }
    }

    private func reload() {
        let diag = AppDiagnostics.shared
        let revision = diag.revision
        if revision != lastRevision {
            lastRevision = revision
            syncLog = diag.syncLog()
            consoleTail = diag.consoleTail()
        }
        guard let repo = model.repository else {
            outbox = []
            outboxTotal = 0
            watermarks = []
            vectorCount = 0
            return
        }
        do {
            outbox = try repo.listOutboxEntries(limit: Self.outboxLimit)
            outboxTotal = try repo.countPendingOutbox()
            watermarks = try repo.listSyncState()
            vectorCount = try repo.countEmbeddingVectors()
            loadError = nil
        } catch {
            loadError = error.localizedDescription
        }
    }

    // MARK: - Export

    private var diagnosticsJSON: JSONValue {
        let diag = AppDiagnostics.shared
        let sentry = SentryTelemetry.status
        var status: [String: JSONValue] = [
            "online": .bool(model.isOnline),
            "realtime": .string(realtimeLabel),
            "isSyncing": .bool(model.isSyncing),
            "pendingWrites": .number(Double(outboxTotal)),
            "localVectors": .number(Double(vectorCount)),
            "hasHouseholdClaim": .bool(model.session?.householdId != nil),
            "lastError": model.lastSyncError.map { JSONValue.string(AppDiagnostics.sanitizeErrorMessage($0)) } ?? .null,
            "lastSyncedAt": model.lastSyncFinishedAt.map { JSONValue.string(supabaseTimestampString($0)) } ?? .null,
        ]
        if let r = model.lastSyncReport {
            var report: [String: JSONValue] = [
                "usedSnapshot": .bool(r.usedSnapshot),
                "collectionsPulled": .number(Double(r.collectionsPulled)),
                "recipesPulled": .number(Double(r.recipesPulled)),
                "bodiesPulled": .number(Double(r.bodiesPulled)),
                "auxiliaryRowsPulled": .number(Double(r.auxiliaryRowsPulled)),
                "rowsRemoved": .number(Double(r.rowsRemoved)),
                "outboxPushed": .number(Double(r.outboxPushed)),
                "durationMs": .number(r.durationMs.rounded()),
                "pushError": r.pushError.map { JSONValue.string(AppDiagnostics.sanitizeErrorMessage($0)) } ?? .null,
                "warnings": .array(r.warnings.map { JSONValue.string(AppDiagnostics.sanitizeErrorMessage($0)) }),
                "cycleId": r.cycleId.map(JSONValue.string) ?? .null,
            ]
            if let t = r.transfer {
                report["transfer"] = .object(t.phases.mapValues { p -> JSONValue in
                    JSONValue.object([
                        "bytesDown": .number(Double(p.bytesDown)),
                        "bytesUp": .number(Double(p.bytesUp)),
                        "requests": .number(Double(p.requests)),
                        "rows": .number(Double(p.rows)),
                        "durationMs": .number(p.durationMs.rounded()),
                    ])
                })
            }
            status["lastReport"] = .object(report)
        }
        let outboxJSON: [JSONValue] = outbox.map { e -> JSONValue in
            JSONValue.object([
                "id": .number(Double(e.id ?? 0)),
                "kind": .string(e.kind),
                "entityId": .string(e.entityId),
                "attempts": .number(Double(e.attempts)),
                "enqueuedAt": .number(Double(e.enqueuedAt)),
                "lastError": e.lastError.map { JSONValue.string(AppDiagnostics.sanitizeErrorMessage($0)) } ?? .null,
            ])
        }
        let watermarksJSON: [JSONValue] = watermarks.map { w -> JSONValue in
            JSONValue.object([
                "topic": .string(w.topic),
                "highWaterMark": .number(Double(w.highWaterMark)),
                "highWaterTs": .string(w.highWaterTs),
                "highWaterId": .string(w.highWaterId),
                "lastError": w.lastError.map { JSONValue.string(AppDiagnostics.sanitizeErrorMessage($0)) } ?? .null,
            ])
        }
        let sentryJSON: JSONValue = .object([
            "initialized": .bool(sentry.initialized),
            "dsnHost": sentry.dsnHost.map(JSONValue.string) ?? .null,
            "release": .string(sentry.release),
            "environment": .string(sentry.environment),
            "skipReason": sentry.skipReason.map(JSONValue.string) ?? .null,
        ])
        var out: [String: JSONValue] = [
            "generatedAt": .string(supabaseTimestampString(Date())),
            "release": .string(AppBuildInfo.release),
            "platform": .string(AppBuildInfo.platform),
            "os": .string(ProcessInfo.processInfo.operatingSystemVersionString),
            "status": .object(status),
            "outbox": .array(outboxJSON),
            "watermarks": .array(watermarksJSON),
            "syncLog": diag.syncLogJSON,
            "consoleTail": diag.consoleTailJSON,
            "breadcrumbs": diag.breadcrumbsJSON,
            "sentry": sentryJSON,
        ]
        if let search = diag.lastSearchJSON { out["search"] = search }
        return .object(out)
    }

    private func encodedDiagnostics() -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try? encoder.encode(diagnosticsJSON)
    }

    private func copyDiagnostics() {
        reload()
        guard let data = encodedDiagnostics(), let text = String(data: data, encoding: .utf8) else { return }
        #if canImport(UIKit)
        UIPasteboard.general.string = text
        #elseif canImport(AppKit)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
        AppDiagnostics.shared.track("sync-debug.copy")
        copied = true
        Task {
            try? await Task.sleep(for: .seconds(2))
            copied = false
        }
    }

    private func sendToSentry() async {
        let status = SentryTelemetry.status
        guard status.initialized else {
            upload = .failed(status.skipReason.map { "Sentry is off: \($0)" } ?? "Sentry isn't initialized yet — try again in a moment.")
            return
        }
        reload()
        guard let data = encodedDiagnostics() else {
            upload = .failed("Couldn't encode diagnostics.")
            return
        }
        upload = .sending
        let eventId = await SentryTelemetry.captureDiagnosticsAttachment(
            json: data,
            context: [
                "online": String(model.isOnline),
                "realtime": realtimeLabel,
                "pendingWrites": String(outboxTotal),
                "lastError": model.lastSyncError.map(AppDiagnostics.sanitizeErrorMessage) ?? "",
            ]
        )
        if let eventId {
            upload = .sent(eventId)
            AppDiagnostics.shared.track("sync-debug.sentry-upload", data: ["eventId": eventId])
        } else {
            upload = .failed("Sentry dropped the event before it got an id.")
        }
    }

    // MARK: - Formatting

    private var realtimeLabel: String {
        switch model.realtimeState {
        case .idle: "Not connected"
        case .connecting: "Connecting…"
        case .subscribed: "Subscribed"
        case .reconnecting(let attempt, let delay): "Reconnecting (attempt \(attempt), \(String(format: "%.0f", delay))s)"
        case .stopped: "Stopped"
        }
    }

    private func row(_ label: String, _ value: String, tint: Color = .secondary) -> some View {
        LabeledContent(label) {
            Text(value)
                .foregroundStyle(tint == .secondary ? Color.secondary : tint)
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
    }

    private static func color(_ level: AppDiagnostics.SyncLogLevel) -> Color {
        switch level {
        case .info: .secondary
        case .warn: .orange
        case .error: .red
        }
    }

    private static func bytes(_ n: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(n), countStyle: .file)
    }

    private static func date(ms: Int64) -> Date {
        Date(timeIntervalSince1970: TimeInterval(ms) / 1000)
    }

    private static func shortId(_ id: String) -> String {
        id.count > 13 ? String(id.prefix(8)) + "…" : id
    }

    /// `recipes:<owner-uuid>` → `recipes:<owner…>` so the table stays readable.
    private static func shortTopic(_ topic: String) -> String {
        topic.split(separator: ":", omittingEmptySubsequences: false)
            .map { part in part.count >= 32 ? String(part.prefix(8)) + "…" : String(part) }
            .joined(separator: ":")
    }
}
