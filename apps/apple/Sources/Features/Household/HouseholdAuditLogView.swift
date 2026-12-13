import CookYourBooksSync
import Foundation
import SwiftUI

/// Household + personal audit trail (`audit_log`, newest first). Online-only,
/// like `listMyAuditLog` on the web.
struct HouseholdAuditLogView: View {
    @Environment(AppModel.self) private var model
    @State private var entries: [AuditLogEntry] = []
    @State private var names: [String: String?] = [:]
    @State private var loading = true
    @State private var error: String?
    @State private var requestId: UUID?

    var body: some View {
        List {
            if let error {
                SettingsMessage(text: error)
            }
            if loading && entries.isEmpty {
                ProgressView()
            } else if entries.isEmpty, error == nil {
                Text("No activity yet.").foregroundStyle(.secondary)
            }
            ForEach(entries) { entry in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(Self.describe(entry.action)).font(.headline)
                        Spacer()
                        Text(SettingsFormat.relative(entry.createdAt))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Text("by \(actorLabel(entry.actorId))")
                        .font(.caption).foregroundStyle(.secondary)
                    if !entry.metadata.isEmpty {
                        Text(JSONValue.object(entry.metadata).compactDescription)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(3)
                            .textSelection(.enabled)
                    }
                }
                .padding(.vertical, 2)
            }
        }
        .navigationTitle("Activity Log")
        .settingsInlineTitle()
        .task { await load() }
        .refreshable { await load() }
    }

    private func actorLabel(_ id: String?) -> String {
        guard let id else { return "system" }
        if id == model.session?.userId { return "you" }
        if let name = names[id] ?? nil, !name.isEmpty { return name }
        return String(id.prefix(8))
    }

    private func load() async {
        let request = UUID()
        requestId = request
        loading = true
        defer { if requestId == request { loading = false } }
        let client = model.supabaseClient
        do {
            let fetched = try await client.listAuditLog(limit: 100)
            let displayNames = (try? await client.fetchDisplayNames(userIds: fetched.compactMap(\.actorId))) ?? [:]
            guard requestId == request, !Task.isCancelled else { return }
            entries = fetched
            names = displayNames
            error = nil
        } catch {
            guard requestId == request, !Task.isCancelled else { return }
            self.error = supabaseUserMessage(error)
        }
    }

    /// `household.member_joined` → "Household member joined".
    static func describe(_ action: String) -> String {
        let words = action
            .replacingOccurrences(of: ".", with: " ")
            .replacingOccurrences(of: "_", with: " ")
            .lowercased()
        guard let first = words.first else { return action }
        return first.uppercased() + words.dropFirst()
    }
}
