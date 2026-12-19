import CookYourBooksSync
import SwiftUI

/// Settings hub. Mirrors the web settings tabs + account nav: account,
/// appearance, household, AI/OCR, conversions, sync, usage & reports, legal,
/// and the danger zone.
struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var showHousehold = false

    enum SettingsRoute: Hashable {
        case llm
        case conversions
        case syncDebug
        case activity
        case usage
        case feedback
        case legal
        case dangerZone
    }

    var body: some View {
        @Bindable var bindable = model
        Form {
            Section("Account") {
                if let email = model.session?.email {
                    LabeledContent("Email", value: email)
                }
                Button { showHousehold = true } label: {
                    LabeledContent("Household") {
                        Text(model.session?.householdId == nil ? "Not in a household" : "Member")
                    }
                }
                Button("Sign Out", role: .destructive) {
                    Task { await model.signOut() }
                }
            }

            Section("Appearance") {
                Picker("Theme", selection: $bindable.appearanceMode) {
                    ForEach(AppModel.AppearanceMode.allCases, id: \.self) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
            }

            Section {
                Button { showHousehold = true } label: {
                    Label("Household Sharing", systemImage: "person.2")
                }
                NavigationLink(value: SettingsRoute.llm) {
                    Label("AI / OCR Settings", systemImage: "sparkles")
                }
                NavigationLink(value: SettingsRoute.conversions) {
                    Label("Unit Conversions", systemImage: "arrow.left.arrow.right")
                }
            } header: {
                Text("Library")
            }

            Section {
                LabeledContent("Status") {
                    if model.isSyncing {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text("Syncing…")
                        }
                    } else {
                        Text(model.lastSyncError == nil ? "Up to date" : "Needs attention")
                    }
                }
                LabeledContent("Pending uploads", value: "\(model.pendingOutboxCount)")
                if let report = model.lastSyncReport {
                    LabeledContent("Last sync", value: report.usedSnapshot ? "Full snapshot" : "Incremental")
                    LabeledContent("Duration", value: String(format: "%.0f ms", report.durationMs))
                    LabeledContent("Rows pulled", value: "\(report.collectionsPulled) collections · \(report.recipesPulled) recipes")
                    LabeledContent("Data pulled", value: SettingsFormat.bytes(Int64(report.bytesPulled)))
                    if report.outboxPushed > 0 {
                        LabeledContent("Changes uploaded", value: "\(report.outboxPushed)")
                    }
                }
                if let err = model.lastSyncError {
                    SettingsMessage(text: err)
                }
                Button {
                    Task { await model.syncNow() }
                } label: {
                    Label("Sync Now", systemImage: "arrow.triangle.2.circlepath")
                }
                .disabled(model.isSyncing || model.session?.accessToken.isEmpty != false)
                NavigationLink(value: SettingsRoute.syncDebug) {
                    Label("Sync Diagnostics", systemImage: "stethoscope")
                }
            } header: {
                Text("Sync & Storage")
            }

            Section("Usage & Reports") {
                NavigationLink(value: SettingsRoute.activity) {
                    Label("Background Activity", systemImage: "waveform.path.ecg")
                }
                NavigationLink(value: SettingsRoute.usage) {
                    Label("LLM Cost & Data Usage", systemImage: "chart.bar")
                }
                NavigationLink(value: SettingsRoute.feedback) {
                    Label("Send Feedback", systemImage: "envelope")
                }
            }

            Section("Legal & Data") {
                NavigationLink(value: SettingsRoute.legal) {
                    Label("Legal Documents", systemImage: "doc.text")
                }
                NavigationLink(value: SettingsRoute.dangerZone) {
                    Label("Data, Privacy & Danger Zone", systemImage: "exclamationmark.shield")
                        .foregroundStyle(.red)
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Settings")
        .navigationDestination(for: SettingsRoute.self) { route in
            switch route {
            case .llm: LlmSettingsView()
            case .conversions: ConversionsSettingsView()
            case .syncDebug: SyncDebugView()
            case .activity: ActivityView()
            case .usage: CostAndDataUsageView()
            case .feedback: FeedbackView()
            case .legal: LegalDocsView()
            case .dangerZone: DangerZoneView()
            }
        }
        .navigationDestination(isPresented: $showHousehold) {
            HouseholdView()
        }
        // Auto-open the household screen when an invite deep link arrives; the
        // household screen consumes (clears) the token once it has prefilled it.
        #if os(iOS)
        .onChange(of: model.pendingHouseholdInviteToken, initial: true) { _, token in
            if token != nil { showHousehold = true }
        }
        #endif
    }
}
