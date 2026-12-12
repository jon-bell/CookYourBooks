import SwiftUI

/// Legal documents index (`/legal/{terms,aup,dmca,privacy}` on the web).
struct LegalDocsView: View {
    var body: some View {
        List {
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

/// Renders one legal document's Markdown body: block-level structure
/// (headings, bullets, quotes, paragraphs) is laid out here; inline styling
/// (bold, links, code) is handled by `AttributedString(markdown:)`.
struct LegalDocView: View {
    let doc: LegalDoc

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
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
        case bullet(text: String, indent: Int)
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
        case .bullet(let text, let indent):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("•")
                Text(Self.inline(text))
            }
            .padding(.leading, CGFloat(indent) * 16)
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
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        )) ?? AttributedString(text)
    }

    /// Minimal block parser for the house-drafted legal Markdown.
    static func blocks(_ markdown: String) -> [Block] {
        var out: [Block] = []
        var paragraph: [String] = []
        var bullet: (text: [String], indent: Int)?
        var quote: [String] = []

        func flush() {
            if !paragraph.isEmpty {
                out.append(.paragraph(paragraph.joined(separator: " ")))
                paragraph = []
            }
            if let b = bullet {
                out.append(.bullet(text: b.text.joined(separator: " "), indent: b.indent))
                bullet = nil
            }
            if !quote.isEmpty {
                out.append(.quote(quote.joined(separator: " ")))
                quote = []
            }
        }

        for rawLine in markdown.components(separatedBy: "\n") {
            let leading = rawLine.prefix { $0 == " " }.count
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty {
                flush()
            } else if line.hasPrefix("#") {
                flush()
                let level = line.prefix { $0 == "#" }.count
                out.append(.heading(level: level, text: line.dropFirst(level).trimmingCharacters(in: .whitespaces)))
            } else if line == "---" || line == "***" {
                flush()
                out.append(.rule)
            } else if line.hasPrefix("- ") || line.hasPrefix("* ") {
                flush()
                bullet = ([String(line.dropFirst(2))], leading / 2)
            } else if line.hasPrefix(">") {
                if !paragraph.isEmpty || bullet != nil { flush() }
                quote.append(line.dropFirst().trimmingCharacters(in: .whitespaces))
            } else if bullet != nil && leading > 0 {
                bullet?.text.append(line)
            } else if !quote.isEmpty {
                quote.append(line)
            } else {
                if bullet != nil { flush() }
                paragraph.append(line)
            }
        }
        flush()
        return out
    }
}
