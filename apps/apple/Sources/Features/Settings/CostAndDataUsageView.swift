import CookYourBooksSync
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
            case .cost: LlmCostReportView(days: days)
            case .data: DataUsageReportView(days: days)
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
    @State private var loading = false
    @State private var error: String?

    var body: some View {
        List {
            if let error { SettingsMessage(text: error) }
            let totals = LlmUsageTotals(byModel)
            Section("Last \(days) days") {
                LabeledContent("Total spend", value: SettingsFormat.usd(micros: totals.costUsdMicros))
                LabeledContent("Queries", value: SettingsFormat.count(totals.queries))
                LabeledContent("Failures", value: SettingsFormat.count(totals.failures))
                LabeledContent("Tokens", value: "\(SettingsFormat.count(totals.promptTokens)) in · \(SettingsFormat.count(totals.completionTokens)) out")
            }
            if loading && byModel.isEmpty {
                ProgressView()
            }
            if !byModel.isEmpty {
                Section("By model") { ForEach(byModel, id: \.self) { summaryRow($0, label: $0.bucket ?? "unknown") } }
            }
            if !byFeature.isEmpty {
                Section("By feature") {
                    ForEach(byFeature, id: \.self) { summaryRow($0, label: Self.featureLabel($0.bucket)) }
                }
            }
            if byMember.count > 1 {
                Section("By key owner") {
                    ForEach(byMember, id: \.self) { summaryRow($0, label: memberLabel($0.bucket)) }
                }
            }
            Section("Recent queries") {
                if recent.isEmpty && !loading {
                    Text("No LLM queries in this period.").foregroundStyle(.secondary)
                }
                ForEach(recent) { row in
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
                        Text("\(row.promptTokens + row.completionTokens) tokens · \(row.latencyMs) ms · paid by \(memberLabel(row.keyOwnerId))\(row.errorKind.map { " · \($0)" } ?? "")")
                            .font(.caption2).foregroundStyle(.secondary)
                        Text(SettingsFormat.timestamp(row.createdAt))
                            .font(.caption2).foregroundStyle(.tertiary)
                    }
                }
            }
        }
        .task(id: days) { await load() }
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
        case let other?: other
        case nil: "unknown"
        }
    }

    private func load() async {
        guard model.session?.accessToken.isEmpty == false else {
            error = "Sign in to see usage."
            return
        }
        loading = true
        defer { loading = false }
        let client = model.supabaseClient
        do {
            async let m = client.fetchLlmUsageSummary(days: days, groupBy: .model)
            async let f = client.fetchLlmUsageSummary(days: days, groupBy: .feature)
            async let mem = client.fetchLlmUsageSummary(days: days, groupBy: .member)
            async let r = client.fetchLlmUsageReport(limit: 100, days: days)
            byModel = try await m.sorted { $0.costUsdMicros > $1.costUsdMicros }
            byFeature = try await f.sorted { $0.costUsdMicros > $1.costUsdMicros }
            byMember = try await mem.sorted { $0.costUsdMicros > $1.costUsdMicros }
            recent = try await r
            let ids = byMember.compactMap(\.bucket) + recent.compactMap(\.keyOwnerId)
            names = (try? await client.fetchDisplayNames(userIds: ids)) ?? [:]
            error = nil
        } catch {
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
    @State private var loading = false
    @State private var error: String?

    var body: some View {
        List {
            if let error { SettingsMessage(text: error) }
            let pulled = byDirection.first { $0.bucket == "pull" }
            let pushed = byDirection.first { $0.bucket == "push" }
            Section("Last \(days) days") {
                LabeledContent("Downloaded", value: SettingsFormat.bytes(pulled?.bytes ?? 0))
                LabeledContent("Uploaded", value: SettingsFormat.bytes(pushed?.bytes ?? 0))
                LabeledContent("Requests", value: SettingsFormat.count(byDirection.reduce(Int64(0)) { $0 + $1.requests }))
                LabeledContent("Rows synced", value: SettingsFormat.count(byDirection.reduce(Int64(0)) { $0 + $1.rows }))
            }
            if let report = model.lastSyncReport {
                Section("This device — last sync") {
                    LabeledContent("Mode", value: report.usedSnapshot ? "Full snapshot" : "Incremental")
                    LabeledContent("Downloaded", value: SettingsFormat.bytes(Int64(report.bytesPulled)))
                    LabeledContent("Duration", value: String(format: "%.0f ms", report.durationMs))
                }
            }
            if loading && byDirection.isEmpty { ProgressView() }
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
            Section("Recent sync transfers") {
                if recent.isEmpty && !loading {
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
        .task(id: days) { await load() }
        .refreshable { await load() }
    }

    private func load() async {
        guard model.session?.accessToken.isEmpty == false else {
            error = "Sign in to see usage."
            return
        }
        loading = true
        defer { loading = false }
        let client = model.supabaseClient
        do {
            async let d = client.fetchDataTransferSummary(days: days, groupBy: .direction)
            async let p = client.fetchDataTransferSummary(days: days, groupBy: .phase)
            async let r = client.fetchDataTransferReport(limit: 100, days: days)
            byDirection = try await d
            byPhase = try await p.sorted { $0.bytes > $1.bytes }
            recent = try await r
            error = nil
        } catch {
            self.error = supabaseUserMessage(error)
        }
    }
}
