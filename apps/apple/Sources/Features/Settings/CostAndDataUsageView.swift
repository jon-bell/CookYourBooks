import CookYourBooksSync
import Foundation
import SwiftUI

/// LLM Cost Center + Sync Data Usage — native port of `CostCenterPage` and
/// `DataUsagePage`. Both are online-only reporting surfaces that read the
/// security-invoker views/RPCs directly, so RLS scopes rows to the caller plus
/// household co-members who share their library.
struct CostAndDataUsageView: View {
    enum Tab: String, CaseIterable, Identifiable {
        case cost = "LLM Cost"
        case data = "Data Usage"
        var id: String { rawValue }
    }

    @State private var tab: Tab = .cost
    @State private var days = 30

    var body: some View {
        VStack(spacing: 0) {
            Picker("Report", selection: $tab) {
                ForEach(Tab.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .padding([.horizontal, .top])

            Picker("Range", selection: $days) {
                Text("7 days").tag(7)
                Text("30 days").tag(30)
                Text("90 days").tag(90)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal)
            .padding(.vertical, 8)

            switch tab {
            case .cost: LlmCostReportView(days: days).id(days)
            case .data: DataUsageReportView(days: days).id(days)
            }
        }
        .navigationTitle("Usage")
        .settingsInlineTitle()
    }
}

// MARK: - LLM Cost Center

private struct LlmCostReportView: View {
    let days: Int
    @Environment(AppModel.self) private var model
    @State private var byModel: [LlmUsageSummaryRow] = []
    @State private var byFeature: [LlmUsageSummaryRow] = []
    @State private var byMember: [LlmUsageSummaryRow] = []
    @State private var recent: [LlmUsageRow] = []
    @State private var names: [String: String?] = [:]
    @State private var loading = true
    @State private var loaded = false
    @State private var requestId: UUID?
    @State private var error: String?

    var body: some View {
        List {
            if let error { SettingsMessage(text: error) }
            if loaded {
                let totals = LlmUsageTotals(byModel)
                Section("Last \(days) days") {
                    LabeledContent("Total spend", value: SettingsFormat.usd(micros: totals.costUsdMicros))
                    LabeledContent("Queries", value: SettingsFormat.count(totals.queries))
                    LabeledContent("Failures", value: SettingsFormat.count(totals.failures))
                    LabeledContent("Tokens", value: "\(SettingsFormat.count(totals.promptTokens)) in · \(SettingsFormat.count(totals.completionTokens)) out")
                }
            }
            if loading && !loaded { ProgressView() }
            if !byModel.isEmpty {
                Section("By model") { ForEach(byModel, id: \.self) { summaryRow($0, label: $0.bucket ?? "unknown") } }
            }
            if !byFeature.isEmpty {
                Section("By feature") {
                    ForEach(byFeature, id: \.self) { summaryRow($0, label: Self.featureLabel($0.bucket)) }
                }
            }
            if !byMember.isEmpty {
                Section("By key owner") {
                    ForEach(byMember, id: \.self) { summaryRow($0, label: memberLabel($0.memberId)) }
                }
            }
            if loaded {
                Section("Recent queries") {
                    if recent.isEmpty {
                        Text("No LLM queries in this period.").foregroundStyle(.secondary)
                    }
                    ForEach(recent, id: \.self) { row in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Image(systemName: row.succeeded ? "checkmark.circle" : "xmark.octagon")
                                    .foregroundStyle(row.succeeded ? .green : .red)
                                Text(Self.featureLabel(row.feature)).font(.body.weight(.medium))
                                Spacer()
                                Text(SettingsFormat.usd(micros: row.costUsdMicros)).monospacedDigit()
                            }
                            Text("\(row.model) · \(row.provider)")
                                .font(.caption).foregroundStyle(.secondary)
                            Text("\((Decimal(row.promptTokens) + Decimal(row.completionTokens)).formatted(.number)) tokens · \(row.latencyMs) ms · paid by \(memberLabel(row.keyOwnerId))\(row.errorKind.map { " · \($0)" } ?? "")")
                                .font(.caption2).foregroundStyle(.secondary)
                            Text(SettingsFormat.timestamp(row.createdAt))
                                .font(.caption2).foregroundStyle(.tertiary)
                        }
                    }
                }
            }
        }
        .task { await load() }
        .refreshable { await load() }
    }

    private func summaryRow(_ row: LlmUsageSummaryRow, label: String) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(label)
                Text("\(row.queries) queries\(row.failures > 0 ? " · \(row.failures) failed" : "")\(row.avgLatencyMs.map { String(format: " · %.0f ms avg", $0) } ?? "")")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Text(SettingsFormat.usd(micros: row.costUsdMicros)).monospacedDigit()
        }
    }

    private func memberLabel(_ id: String?) -> String {
        guard let id, !id.isEmpty else { return "unknown" }
        if id == model.session?.userId { return "you" }
        if let n = names[id] ?? nil, !n.isEmpty { return n }
        return String(id.prefix(8))
    }

    static func featureLabel(_ raw: String?) -> String {
        switch raw {
        case "ocr": "Bulk OCR"
        case "bakeoff": "Model bake-off"
        case "rewrite": "Instruction rewrite"
        case "isbn": "ISBN scan"
        case "video": "Link import"
        case "pdf": "PDF import"
        case "cover_image": "Cover image"
        case "remix": "Recipe remix"
        case let other?: other
        case nil: "unknown"
        }
    }

    private func load() async {
        guard model.session?.accessToken.isEmpty == false else {
            loading = false
            error = "Sign in to see usage."
            return
        }
        let request = UUID()
        requestId = request
        loading = true
        defer { if requestId == request { loading = false } }
        let client = model.supabaseClient
        let days = days
        let asOf = Date()
        do {
            async let m = client.fetchLlmUsageSummary(days: days, groupBy: .model, asOf: asOf)
            async let f = client.fetchLlmUsageSummary(days: days, groupBy: .feature, asOf: asOf)
            async let mem = client.fetchLlmUsageSummary(days: days, groupBy: .member, asOf: asOf)
            async let r = client.fetchLlmUsageReport(limit: 100, days: days, asOf: asOf)
            let (models, features, members, queries) = try await (m, f, mem, r)
            let ids = members.compactMap(\.memberId) + queries.compactMap(\.keyOwnerId)
            let displayNames = (try? await client.fetchDisplayNames(userIds: ids)) ?? [:]
            guard requestId == request, !Task.isCancelled else { return }
            byModel = models.sorted { $0.costUsdMicros > $1.costUsdMicros }
            byFeature = features.sorted { $0.costUsdMicros > $1.costUsdMicros }
            byMember = members.sorted { $0.costUsdMicros > $1.costUsdMicros }
            var seen = Set<String>()
            recent = queries.filter { seen.insert("\($0.feature):\($0.id)").inserted }
            names = displayNames
            loaded = true
            error = nil
        } catch {
            guard requestId == request, !Task.isCancelled else { return }
            self.error = supabaseUserMessage(error)
        }
    }
}

// MARK: - Data Usage

private struct DataUsageReportView: View {
    let days: Int
    @Environment(AppModel.self) private var model
    @State private var byDirection: [TransferSummaryRow] = []
    @State private var byPhase: [TransferSummaryRow] = []
    @State private var recent: [TransferEventRow] = []
    @State private var loading = true
    @State private var loaded = false
    @State private var requestId: UUID?
    @State private var error: String?

    var body: some View {
        List {
            if let error { SettingsMessage(text: error) }
            if loaded {
                let pulled = byDirection.first { $0.bucket == "pull" }
                let pushed = byDirection.first { $0.bucket == "push" }
                let requests = byDirection.reduce(Decimal(0)) { $0 + Decimal($1.requests) }
                let rows = byDirection.reduce(Decimal(0)) { $0 + Decimal($1.rows) }
                Section("Last \(days) days") {
                    LabeledContent("Downloaded", value: SettingsFormat.bytes(pulled?.bytes ?? 0))
                    LabeledContent("Uploaded", value: SettingsFormat.bytes(pushed?.bytes ?? 0))
                    LabeledContent("Requests", value: requests.formatted(.number))
                    LabeledContent("Rows synced", value: rows.formatted(.number))
                }
            }
            if let report = model.lastSyncReport {
                Section("This device — last sync") {
                    LabeledContent("Mode", value: report.usedSnapshot ? "Full snapshot" : "Incremental")
                    LabeledContent("Downloaded", value: SettingsFormat.bytes(Int64(report.bytesPulled)))
                    LabeledContent("Duration", value: String(format: "%.0f ms", report.durationMs))
                }
            }
            if loading && !loaded { ProgressView() }
            if !byPhase.isEmpty {
                Section("By phase") {
                    ForEach(byPhase, id: \.self) { row in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(row.bucket ?? "unknown")
                                Text("\(row.requests) requests · \(row.rows) rows")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(SettingsFormat.bytes(row.bytes)).monospacedDigit()
                        }
                    }
                }
            }
            if loaded {
                Section("Recent sync transfers") {
                    if recent.isEmpty {
                        Text("No sync transfers recorded in this period.").foregroundStyle(.secondary)
                    }
                    ForEach(recent) { row in
                        HStack {
                            Image(systemName: row.direction == "push" ? "arrow.up.circle" : "arrow.down.circle")
                                .foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(row.phase)
                                Text("\(row.rows) rows · \(row.requests) req · \(row.durationMs) ms")
                                    .font(.caption).foregroundStyle(.secondary)
                                Text(SettingsFormat.timestamp(row.createdAt))
                                    .font(.caption2).foregroundStyle(.tertiary)
                            }
                            Spacer()
                            Text(SettingsFormat.bytes(row.bytes)).monospacedDigit()
                        }
                    }
                }
            }
        }
        .task { await load() }
        .refreshable { await load() }
    }

    private func load() async {
        guard model.session?.accessToken.isEmpty == false else {
            loading = false
            error = "Sign in to see usage."
            return
        }
        let request = UUID()
        requestId = request
        loading = true
        defer { if requestId == request { loading = false } }
        let client = model.supabaseClient
        let days = days
        let asOf = Date()
        do {
            async let d = client.fetchDataTransferSummary(days: days, groupBy: .direction, asOf: asOf)
            async let p = client.fetchDataTransferSummary(days: days, groupBy: .phase, asOf: asOf)
            async let r = client.fetchDataTransferReport(limit: 100, days: days, asOf: asOf)
            let (direction, phase, events) = try await (d, p, r)
            guard requestId == request, !Task.isCancelled else { return }
            byDirection = direction
            byPhase = phase.sorted { $0.bytes > $1.bytes }
            recent = events
            loaded = true
            error = nil
        } catch {
            guard requestId == request, !Task.isCancelled else { return }
            self.error = supabaseUserMessage(error)
        }
    }
}
