import CookYourBooksSync
import Foundation
import SwiftUI

/// Legal documents index (`/legal/{terms,aup,dmca,privacy}` on the web),
/// plus the account's Terms of Service acceptance status so a user can
/// accept the current terms up front instead of hitting `TOS_NOT_ACCEPTED`
/// mid-share.
struct LegalDocsView: View {
    var body: some View {
        List {
            TosAcceptanceSection()

            Section {
                ForEach(LegalContent.all) { doc in
                    NavigationLink {
                        LegalDocView(doc: doc)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(doc.title)
                            Text(doc.summary).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            } footer: {
                Text("Terms version \(LegalContent.currentTosVersion) · last updated \(LegalContent.lastUpdated)")
            }
        }
        .navigationTitle("Legal")
        .settingsInlineTitle()
    }
}

/// "Terms of Service Acceptance": `profiles.tos_version` vs
/// `current_tos_version()`, with an explicit "Accept Current Terms" action
/// (`accept_tos`). Hidden for the offline local workspace.
struct TosAcceptanceSection: View {
    @Environment(AppModel.self) private var model
    @State private var loaded: (owner: String, status: TosStatus)?
    @State private var isLoading = false
    @State private var showingGate = false
    @State private var error: String?
    @State private var reload = 0

    private var isSignedIn: Bool { model.session?.accessToken.isEmpty == false }

    private struct LoadKey: Hashable {
        let owner: String
        let reload: Int
    }

    var body: some View {
        if isSignedIn {
            Section {
                if let status = loaded?.owner == model.currentOwnerId ? loaded?.status : nil {
                    LabeledContent("Status") {
                        Label(
                            status.isCurrent ? "Accepted" : (status.acceptedVersion == 0 ? "Not accepted" : "Update required"),
                            systemImage: status.isCurrent ? "checkmark.seal.fill" : "exclamationmark.circle"
                        )
                        .foregroundStyle(status.isCurrent ? Color.green : Color.orange)
                    }
                    LabeledContent("Accepted version", value: status.acceptedVersion == 0 ? "None" : "\(status.acceptedVersion)")
                    LabeledContent("Current version", value: "\(status.currentVersion)")
                    if let raw = status.acceptedAt, let date = parseSupabaseTimestamp(raw) {
                        LabeledContent("Accepted on", value: date.formatted(date: .abbreviated, time: .omitted))
                    }
                    if !status.isCurrent {
                        Button("Accept Current Terms…") { showingGate = true }
                    }
                } else if isLoading {
                    ProgressView()
                } else if error == nil {
                    Button("Check Status") { reload += 1 }
                }
                if let error {
                    SettingsMessage(text: error)
                    Button("Retry") { reload += 1 }
                }
            } header: {
                Text("Terms of Service Acceptance")
            } footer: {
                Text("Sharing with your household, publishing collections, and forking from Discover require accepting the current terms.")
            }
            .task(id: LoadKey(owner: model.currentOwnerId, reload: reload)) { await load() }
            .sheet(isPresented: $showingGate) {
                AcceptTosSheet {
                    let owner = model.currentOwnerId
                    try await model.supabaseClient.acceptCurrentTos(version: LegalContent.currentTosVersion)
                    showingGate = false
                    if owner == model.currentOwnerId { reload += 1 }
                }
            }
        }
    }

    private func load() async {
        isLoading = true
        error = nil
        defer { if !Task.isCancelled { isLoading = false } }
        let owner = model.currentOwnerId
        do {
            let result = try await model.supabaseClient.fetchTosStatus()
            if !Task.isCancelled, owner == model.currentOwnerId { loaded = (owner, result) }
        } catch is CancellationError {
            return
        } catch {
            if !Task.isCancelled { self.error = supabaseUserMessage(error) }
        }
    }
}

/// Renders one legal document's Markdown body: block-level structure
/// (headings, lists, tables, quotes, and paragraphs) is laid out here. Inline styling
/// (bold, links, code) is handled by `AttributedString(markdown:)`.
struct LegalDocView: View {
    let doc: LegalDoc

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                ForEach(Array(Self.blocks(doc.body).enumerated()), id: \.offset) { _, block in
                    blockView(block)
                }
            }
            .padding()
            .frame(maxWidth: 720, alignment: .leading)
            .frame(maxWidth: .infinity)
            .textSelection(.enabled)
        }
        .navigationTitle(doc.title)
        .settingsInlineTitle()
    }

    enum Block {
        case heading(level: Int, text: String)
        case listItem(marker: String, text: String, indent: Int)
        case table(headers: [String], rows: [[String]])
        case quote(String)
        case paragraph(String)
        case rule
    }

    @ViewBuilder
    private func blockView(_ block: Block) -> some View {
        switch block {
        case .heading(let level, let text):
            Text(Self.inline(text))
                .font(Self.headingFont(level))
                .padding(.top, level <= 2 ? 8 : 4)
        case .listItem(let marker, let text, let indent):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(marker)
                Text(Self.inline(text))
            }
            .padding(.leading, CGFloat(indent) * 16)
        case .table(let headers, let rows):
            VStack(alignment: .leading, spacing: 12) {
                ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                    VStack(alignment: .leading, spacing: 4) {
                        if index > 0 { Divider() }
                        ForEach(Array(zip(headers, row).enumerated()), id: \.offset) { _, cell in
                            Text(Self.inline(cell.0)).font(.caption.bold())
                            Text(Self.inline(cell.1))
                        }
                    }
                }
            }
        case .quote(let text):
            Text(Self.inline(text))
                .italic()
                .padding(.leading, 10)
                .overlay(alignment: .leading) {
                    Rectangle().fill(.secondary).frame(width: 3)
                }
        case .paragraph(let text):
            Text(Self.inline(text))
        case .rule:
            Divider()
        }
    }

    static func headingFont(_ level: Int) -> Font {
        switch level {
        case ...1: Font.title.bold()
        case 2: Font.title3.bold()
        default: Font.headline
        }
    }

    static func inline(_ text: String) -> AttributedString {
        (try? AttributedString(
            markdown: text,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace),
            baseURL: URL(string: "https://cookyourbooks.app")
        )) ?? AttributedString(text)
    }

    /// Minimal block parser for the house-drafted legal Markdown.
    static func blocks(_ markdown: String) -> [Block] {
        var out: [Block] = []
        var paragraph: [String] = []
        var item: (marker: String, text: [String], indent: Int)?
        var quote: [String] = []
        var tableLines: [[String]] = []

        func flush() {
            if !paragraph.isEmpty {
                out.append(.paragraph(paragraph.joined(separator: " ")))
                paragraph = []
            }
            if let item {
                out.append(.listItem(marker: item.marker, text: item.text.joined(separator: " "), indent: item.indent))
            }
            item = nil
            if !quote.isEmpty {
                out.append(.quote(quote.joined(separator: " ")))
                quote = []
            }
        }

        func flushTable() {
            guard let headers = tableLines.first else { return }
            out.append(.table(headers: headers, rows: Array(tableLines.dropFirst())))
            tableLines = []
        }

        for rawLine in markdown.components(separatedBy: "\n") {
            let leading = rawLine.prefix { $0 == " " }.count
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("|"), line.hasSuffix("|") {
                flush()
                let cells = line.dropFirst().dropLast().split(separator: "|", omittingEmptySubsequences: false)
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                if !cells.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0 == "-" || $0 == ":" } }) {
                    tableLines.append(cells)
                }
                continue
            }
            flushTable()
            if line.isEmpty {
                flush()
            } else if line.hasPrefix("#") {
                flush()
                let level = line.prefix { $0 == "#" }.count
                out.append(.heading(level: level, text: line.dropFirst(level).trimmingCharacters(in: .whitespaces)))
            } else if line == "---" || line == "***" {
                flush()
                out.append(.rule)
            } else if let entry = listItem(line) {
                flush()
                item = (entry.marker, [entry.text], leading / 2)
            } else if line.hasPrefix(">") {
                if !paragraph.isEmpty || item != nil { flush() }
                quote.append(line.dropFirst().trimmingCharacters(in: .whitespaces))
            } else if item != nil && leading > 0 {
                item?.text.append(line)
            } else if !quote.isEmpty {
                quote.append(line)
            } else {
                if item != nil { flush() }
                paragraph.append(line)
            }
        }
        flush()
        flushTable()
        return out
    }

    private static func listItem(_ line: String) -> (marker: String, text: String)? {
        if line.hasPrefix("- ") || line.hasPrefix("* ") { return ("•", String(line.dropFirst(2))) }
        let number = line.prefix(while: \.isNumber)
        guard !number.isEmpty, line.dropFirst(number.count).hasPrefix(". ") else { return nil }
        return ("\(number).", String(line.dropFirst(number.count + 2)))
    }
}
