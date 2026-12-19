import Foundation

// Port of `apps/web/src/import/tocMatch.ts` (+ the duplicate-detection and
// placeholder-folding helpers from `TocReviewPanel.tsx` / `promoteDraft.ts`).
// The web table of scores is the contract — `TocMatcherTests` mirrors it.

/// One extracted Table-of-Contents line (`import_toc_entries` row, minus the
/// wire-only columns).
public struct TocEntry: Sendable, Hashable, Identifiable {
    public let id: String
    public let title: String
    public let pageNumber: Int?

    public init(id: String, title: String, pageNumber: Int? = nil) {
        self.id = id
        self.title = title
        self.pageNumber = pageNumber
    }
}

public struct TocSuggestion: Sendable, Hashable {
    public let entry: TocEntry
    public let score: Double
}

/// Something in a cookbook a ToC line / OCR draft might fold into.
public struct TocMatchCandidate: Sendable, Hashable, Identifiable {
    public let id: String
    public let title: String
    /// `false` for a ToC placeholder (title + page only, no body yet).
    public let hasContent: Bool

    public init(id: String, title: String, hasContent: Bool = true) {
        self.id = id
        self.title = title
        self.hasContent = hasContent
    }
}

public enum TocMatcher {
    /// Score at/above which a title is treated as "the same recipe"
    /// (`TocReviewPanel`'s `exists` badge and `resolveTargetRecipe`).
    public static let sameRecipeThreshold = 0.85

    /// Lowercase, keep `[a-z0-9 ]`, collapse whitespace (web `normalize`).
    public static func normalize(_ s: String) -> String {
        var out = String.UnicodeScalarView()
        var lastWasSpace = true
        for scalar in s.lowercased().unicodeScalars {
            let v = scalar.value
            let keep = (v >= 0x61 && v <= 0x7A) || (v >= 0x30 && v <= 0x39)
            if keep {
                out.append(scalar)
                lastWasSpace = false
            } else if !lastWasSpace {
                out.append(" ")
                lastWasSpace = true
            }
        }
        var result = String(out)
        if result.hasSuffix(" ") { result.removeLast() }
        return result
    }

    /// Classic two-row Levenshtein over UTF-16 code units (web `charCodeAt`).
    public static func levenshtein(_ a: String, _ b: String) -> Int {
        let x = Array(a.utf16), y = Array(b.utf16)
        if x == y { return 0 }
        if x.isEmpty { return y.count }
        if y.isEmpty { return x.count }
        var prev = Array(0...y.count)
        var curr = Array(repeating: 0, count: y.count + 1)
        for i in 1...x.count {
            curr[0] = i
            for j in 1...y.count {
                let cost = x[i - 1] == y[j - 1] ? 0 : 1
                curr[j] = min(curr[j - 1] + 1, prev[j] + 1, prev[j - 1] + cost)
            }
            swap(&prev, &curr)
        }
        return prev[y.count]
    }

    /// Score in [0, 1]: exact normalized match 1.0; containment
    /// `0.7 + 0.2 × shorter/longer`; otherwise `1 − lev / maxLen`.
    public static func score(_ title: String, _ entryTitle: String) -> Double {
        let a = normalize(title)
        let b = normalize(entryTitle)
        if a.isEmpty || b.isEmpty { return 0 }
        if a == b { return 1 }
        let la = a.utf16.count, lb = b.utf16.count
        if a.contains(b) || b.contains(a) {
            return 0.7 + 0.2 * Double(min(la, lb)) / Double(max(la, lb))
        }
        let s = 1 - Double(levenshtein(a, b)) / Double(max(la, lb))
        return s < 0 ? 0 : s
    }

    /// Top `limit` entries with `score >= minScore`, by score desc then page asc
    /// (missing page sorts last). Web `suggestTocMatches`.
    public static func suggest(
        title: String, entries: [TocEntry], limit: Int = 6, minScore: Double = 0.4
    ) -> [TocSuggestion] {
        let scored = entries.enumerated().compactMap { offset, entry -> (Int, TocSuggestion)? in
            let s = score(title, entry.title)
            return s >= minScore ? (offset, TocSuggestion(entry: entry, score: s)) : nil
        }
        // Stable: JS Array.prototype.sort is stable, so equal keys keep input order.
        let sorted = scored.sorted { l, r in
            if l.1.score != r.1.score { return l.1.score > r.1.score }
            let lp = l.1.entry.pageNumber ?? Int.max, rp = r.1.entry.pageNumber ?? Int.max
            if lp != rp { return lp < rp }
            return l.0 < r.0
        }
        return Array(sorted.prefix(max(0, limit)).map(\.1))
    }

    /// First candidate already in the cookbook that a ToC line duplicates
    /// (`TocReviewPanel`: such rows default to excluded + an "exists" badge).
    public static func existingMatch(for entryTitle: String, in candidates: [TocMatchCandidate]) -> TocMatchCandidate? {
        candidates.first { score(entryTitle, $0.title) >= sameRecipeThreshold }
    }

    /// Port of `resolveTargetRecipe`: the best (≥ 0.85) fuzzy title match in
    /// the target cookbook, so accepting an OCR draft overwrites its ToC
    /// placeholder instead of duplicating it. On a score tie a placeholder
    /// (no content yet) beats a full recipe. `excluding` keeps sibling drafts
    /// from the same accept pass from folding into one recipe.
    ///
    /// `placeholdersOnly` restricts the match to ToC placeholders
    /// (`hasContent == false`). The native accept path always sets it: a
    /// fuzzy title match must never silently overwrite a recipe that already
    /// has a body (a same-titled recipe elsewhere in the book, or a sibling
    /// accepted earlier from another page).
    public static func resolveTarget(
        draftTitle: String?, candidates: [TocMatchCandidate], excluding: Set<String> = [],
        placeholdersOnly: Bool = false
    ) -> TocMatchCandidate? {
        guard let title = draftTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else { return nil }
        var best: (candidate: TocMatchCandidate, score: Double)?
        for c in candidates where !excluding.contains(c.id) && !(placeholdersOnly && c.hasContent) {
            let s = score(title, c.title)
            guard s >= sameRecipeThreshold else { continue }
            if let b = best {
                if s > b.score || (s == b.score && !c.hasContent && b.candidate.hasContent) { best = (c, s) }
            } else {
                best = (c, s)
            }
        }
        return best?.candidate
    }

    /// Parse a user-typed page field the way `TocReviewPanel.approve` does:
    /// a positive whole number that fits the `import_toc_entries.page_number`
    /// / `recipes.page_number` Postgres `integer` column becomes a single page,
    /// anything else none. Parsed as an `Int` directly — going through
    /// `Double` let `1e100` pass the guards and then trap in `Int(_:)`, and
    /// let `0.5` become page 0.
    public static func parsePage(_ raw: String) -> Int? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let page = Int(trimmed), page > 0, page <= Int(Int32.max) else { return nil }
        return page
    }

    /// `true` when `raw` is non-empty but not a valid page (the review UI
    /// surfaces this instead of silently dropping the input).
    public static func isInvalidPageInput(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && parsePage(trimmed) == nil
    }
}
