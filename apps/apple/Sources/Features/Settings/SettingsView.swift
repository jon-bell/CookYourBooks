import CookYourBooksDomain
import SwiftUI

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var rules: [ConversionRule] = []
    @State private var checkpointMessage: String?

    var body: some View {
        Form {
            Section("Account") {
                LabeledContent("User ID", value: model.currentOwnerId)
                if let email = model.session?.email {
                    LabeledContent("Email", value: email)
                }
                if let hh = model.session?.householdId {
                    LabeledContent("Household", value: hh)
                }
                Button("Sign Out", role: .destructive) {
                    Task { await model.signOut() }
                }
            }

            Section("Native SQLite Data Layer (GRDB WAL)") {
                LabeledContent("Engine", value: "GRDB.swift DatabasePool (WAL + FTS5)")
                LabeledContent("Pending Outbox Writes", value: "\(model.pendingOutboxCount)")
                if let report = model.lastSyncReport {
                    LabeledContent("Last Sync Mode", value: report.usedSnapshot ? "Columnar MessagePack Snapshot" : "Composite Keyset Incremental")
                    LabeledContent("Last Sync Duration", value: String(format: "%.1f ms", report.durationMs))
                    LabeledContent("Rows Pulled", value: "\(report.collectionsPulled) collections, \(report.recipesPulled) recipes")
                    LabeledContent("Bytes Pulled", value: ByteCountFormatter.string(fromByteCount: Int64(report.bytesPulled), countStyle: .file))
                }
                Button("Sync Now") {
                    Task { await model.syncNow() }
                }
                .disabled(model.isSyncing)

                Button("Checkpoint WAL") {
                    do {
                        try model.database?.checkpoint()
                        checkpointMessage = "WAL checkpoint complete."
                    } catch {
                        checkpointMessage = error.localizedDescription
                    }
                }
                if let checkpointMessage {
                    Text(checkpointMessage).font(.caption).foregroundStyle(.secondary)
                }
            }

            Section("House Conversion Rules (\(rules.count))") {
                if rules.isEmpty {
                    Text("No custom house overrides yet.").foregroundStyle(.secondary)
                } else {
                    ForEach(rules) { rule in
                        HStack {
                            Text(rule.ingredientName ?? "Any ingredient")
                            Spacer()
                            Text("1 \(rule.fromUnit) = \(Quantity.formatNumber(rule.factor)) \(rule.toUnit)")
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .navigationTitle("Settings")
        .task {
            rules = (try? model.repository?.listHouseConversionRules(ownerId: model.currentOwnerId)) ?? []
        }
    }
}
