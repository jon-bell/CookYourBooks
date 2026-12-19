import Foundation

/// A single proposed title rename returned by `RecipeTitleCleaner.proposals(for:)`.
public struct RecipeTitleCleanupProposal: Sendable, Hashable, Identifiable {
    public let id: String
    public let currentTitle: String
    public let suggestedTitle: String

    public init(id: String, currentTitle: String, suggestedTitle: String) {
        self.id = id
        self.currentTitle = currentTitle
        self.suggestedTitle = suggestedTitle
    }
}

/// Pure recipe title cleanup for messy / OCR-imported cookbook titles.
///
/// Mirrors `cleanRecipeTitle.ts` in `@cookyourbooks/domain`:
/// 1. Trims and collapses internal whitespace runs into single spaces.
/// 2. Strips stray trailing `.` and `:` punctuation (when non-empty text remains).
/// 3. Leaves already mixed-case titles alone (other than whitespace/punctuation cleanup).
/// 4. Converts ALL-CAPS or all-lowercase titles to clean English Title Case:
///    - Lowercases common English/French/Italian small words except at the start,
///      at the end, or after `:`, `—`, `–`, `-`, `/`, or `(`.
///    - Handles hyphens and apostrophes cleanly without capitalizing `'s` or contractions.
public enum RecipeTitleCleaner {
    private static let smallWords: Set<String> = [
        "a", "an", "and", "as", "at", "by", "for", "from", "in", "of",
        "on", "or", "per", "the", "to", "with",
        "à", "au", "aux", "de", "del", "della", "di", "du",
        "e", "ed", "et", "la", "le",
    ]

    private static let ordinalSuffixes: Set<String> = ["st", "nd", "rd", "th"]
    private static let elisionPrefixes: Set<Character> = ["d", "l", "o"]
    private static let tokenDelimiters: Set<Character> = ["-", "–", "—", "/", ":"]

    public static func clean(_ raw: String) -> String {
        let collapsed = collapseWhitespace(raw)
        guard !collapsed.isEmpty else { return "" }

        let stripped = stripTrailingPunctuation(collapsed)
        let normalized = stripped.isEmpty ? collapsed : stripped

        if isUniformCase(normalized) {
            return titleCaseWords(normalized)
        }

        // Handle "ALL-CAPS TITLE (Mixed-case subtitle)" common in translated/bilingual cookbooks.
        if let (head, paren) = splitTrailingParenthetical(normalized), isUniformCase(head) {
            return titleCaseWords(head) + paren
        }

        return normalized
    }

    private static func titleCaseWords(_ text: String) -> String {
        let tokens = text.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        var afterMajor = false
        var result: [String] = []
        result.reserveCapacity(tokens.count)

        for (index, token) in tokens.enumerated() {
            let isFirst = index == 0
            let isLast = index == tokens.count - 1
            let forceCapitalize = isFirst || isLast || afterMajor
            result.append(titleCaseToken(token, forceCapitalize: forceCapitalize))
            afterMajor = endsWithMajorPunctuation(token)
        }

        return result.joined(separator: " ")
    }

    private static func splitTrailingParenthetical(_ text: String) -> (head: String, paren: String)? {
        guard text.hasSuffix(")"),
              let open = text.lastIndex(of: "("),
              open > text.startIndex else { return nil }
        let prefix = String(text[..<open])
        guard !prefix.contains("("), !prefix.contains(")") else { return nil }
        let inner = text[text.index(after: open)..<text.index(before: text.endIndex)]
        guard !inner.isEmpty, !inner.contains("("), !inner.contains(")") else { return nil }
        let head = prefix.trimmingCharacters(in: .whitespaces)
        guard !head.isEmpty else { return nil }
        let leadingSpace = prefix.hasSuffix(" ") ? " " : ""
        return (head, leadingSpace + String(text[open...]))
    }

    /// Returns only items whose cleaned title differs from their current title
    /// and produces a non-empty replacement.
    public static func proposals(for items: [(id: String, title: String)]) -> [RecipeTitleCleanupProposal] {
        items.compactMap { item in
            let suggested = clean(item.title)
            guard !suggested.isEmpty, suggested != item.title else { return nil }
            return RecipeTitleCleanupProposal(
                id: item.id,
                currentTitle: item.title,
                suggestedTitle: suggested
            )
        }
    }

    // MARK: - Internals

    private static func collapseWhitespace(_ raw: String) -> String {
        raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func stripTrailingPunctuation(_ text: String) -> String {
        var end = text.endIndex
        while end > text.startIndex {
            let prev = text.index(before: end)
            let ch = text[prev]
            if ch == "." || ch == ":" || ch.isWhitespace {
                end = prev
            } else {
                break
            }
        }
        return String(text[..<end])
    }

    private static func isUniformCase(_ text: String) -> Bool {
        var hasUpper = false
        var hasLower = false
        for ch in text where ch.isLetter {
            let s = String(ch)
            let lower = s.lowercased()
            let upper = s.uppercased()
            if lower == upper { continue }
            if s != lower { hasUpper = true }
            if s != upper { hasLower = true }
            if hasUpper && hasLower { return false }
        }
        return hasUpper != hasLower
    }

    private static func titleCaseToken(_ token: String, forceCapitalize: Bool) -> String {
        var out = ""
        out.reserveCapacity(token.count)
        var current = ""
        var isFirstPart = true

        for ch in token {
            if tokenDelimiters.contains(ch) {
                if !current.isEmpty {
                    out += titleCasePart(current, forceCapitalize: isFirstPart ? forceCapitalize : true)
                    current.removeAll(keepingCapacity: true)
                }
                out.append(ch)
                isFirstPart = false
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty {
            out += titleCasePart(current, forceCapitalize: isFirstPart ? forceCapitalize : true)
        }
        return out
    }

    private static func titleCasePart(_ part: String, forceCapitalize: Bool) -> String {
        let chars = Array(part)
        var firstLetter = -1
        var lastLetter = -1
        for (i, ch) in chars.enumerated() where ch.isLetter {
            if firstLetter == -1 { firstLetter = i }
            lastLetter = i
        }
        guard firstLetter != -1 else { return part }

        let leading = String(chars[..<firstLetter])
        let core = String(chars[firstLetter...lastLetter])
        let trailing = String(chars[(lastLetter + 1)...])

        let opensGroup = leading.contains("(") || leading.contains("[")
        let precededByDigit = firstLetter > 0 && chars[firstLetter - 1].isNumber
        let formattedCore = formatCoreWord(
            core,
            forceCapitalize: forceCapitalize || opensGroup,
            precededByDigit: precededByDigit
        )
        return leading + formattedCore + trailing
    }

    private static func formatCoreWord(
        _ core: String,
        forceCapitalize: Bool,
        precededByDigit: Bool
    ) -> String {
        let lower = core.lowercased()
        if precededByDigit && ordinalSuffixes.contains(lower) {
            return lower
        }
        if !forceCapitalize && smallWords.contains(lower) {
            return lower
        }

        // Handle French/Italian/Irish elisions like l'Orange, d'Olive, O'Brien
        // without capitalizing English possessives/contractions ('s, 't, 're, 'll, 've, 'd, 'm).
        let chars = Array(lower)
        if chars.count >= 5 {
            let first = chars[0]
            let second = chars[1]
            if elisionPrefixes.contains(first),
               second == "'" || second == "\u{2019}",
               chars[2].isLetter,
               chars[2...].allSatisfy(\.isLetter) {
                var out = String(first).uppercased()
                out.append(second)
                out += String(chars[2]).uppercased()
                out += String(chars[3...])
                return out
            }
        }

        return capitalizeFirstChar(lower)
    }

    private static func capitalizeFirstChar(_ word: String) -> String {
        guard let first = word.first else { return word }
        return String(first).uppercased() + word.dropFirst()
    }

    private static func endsWithMajorPunctuation(_ token: String) -> Bool {
        guard let last = token.last else { return false }
        return tokenDelimiters.contains(last)
    }
}
