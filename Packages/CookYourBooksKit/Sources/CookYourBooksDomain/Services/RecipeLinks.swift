import Foundation

public struct CollectionTitleEntry: Sendable, Hashable {
    public let recipeId: String
    public let title: String
    public let hasContent: Bool

    public init(recipeId: String, title: String, hasContent: Bool) {
        self.recipeId = recipeId
        self.title = title
        self.hasContent = hasContent
    }
}

public struct LinkMatch: Sendable, Hashable {
    public let recipeId: String
    public let isPlaceholder: Bool

    public init(recipeId: String, isPlaceholder: Bool) {
        self.recipeId = recipeId
        self.isPlaceholder = isPlaceholder
    }
}

/// Ingredient → same-collection recipe cross-reference matcher.
/// Faithful Swift port of `packages/domain/src/services/recipeLinks.ts`.
public enum RecipeLinks {
    public typealias TitleIndex = [String: [CollectionTitleEntry]]

    public static func normalizeForLink(_ s: String?) -> String {
        guard let s else { return "" }
        return s.lowercased()
            .replacingOccurrences(of: #"[^a-z0-9]+"#, with: " ", options: .regularExpression)
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    public static func buildTitleIndex(_ entries: [CollectionTitleEntry]) -> TitleIndex {
        var idx: TitleIndex = [:]
        for e in entries {
            let key = normalizeForLink(e.title)
            guard !key.isEmpty else { continue }
            idx[key, default: []].append(e)
        }
        return idx
    }

    public static func resolveIngredientLink(
        ingredientName: String,
        hostRecipeId: String,
        hostTitle: String,
        index: TitleIndex
    ) -> LinkMatch? {
        let rawNorm = normalizeForLink(ingredientName)
        guard rawNorm.count >= 3, !rawNorm.allSatisfy(\.isNumber) else { return nil }
        let hostNorm = normalizeForLink(hostTitle)

        func eligible(_ e: CollectionTitleEntry, _ titleNorm: String) -> Bool {
            e.recipeId != hostRecipeId && titleNorm != hostNorm && titleNorm.count >= 3
        }

        struct Ranked {
            let entry: CollectionTitleEntry
            let tier: Int // 0 = exact, 1 = contained
            let titleLen: Int
        }
        var found: [Ranked] = []

        for cand in exactCandidates(ingredientName) {
            guard let entries = index[cand] else { continue }
            var hit = false
            for e in entries where eligible(e, cand) {
                found.append(Ranked(entry: e, tier: 0, titleLen: cand.count))
                hit = true
            }
            if hit { break }
        }

        let hay = " \(rawNorm) "
        for (titleNorm, entries) in index {
            let wc = titleNorm.isEmpty ? 0 : titleNorm.split(separator: " ").count
            guard wc >= 2, titleNorm.count >= 3 else { continue }
            guard hay.contains(" \(titleNorm) ") else { continue }
            for e in entries where eligible(e, titleNorm) {
                found.append(Ranked(entry: e, tier: 1, titleLen: titleNorm.count))
            }
        }

        guard !found.isEmpty else { return nil }

        found.sort { a, b in
            if a.tier != b.tier { return a.tier < b.tier }
            if a.entry.hasContent != b.entry.hasContent { return a.entry.hasContent && !b.entry.hasContent }
            return a.titleLen > b.titleLen
        }

        let best = found[0]
        let tiedDifferent = found.contains { r in
            r.entry.recipeId != best.entry.recipeId
                && r.tier == best.tier
                && r.entry.hasContent == best.entry.hasContent
                && r.titleLen == best.titleLen
        }
        if tiedDifferent { return nil }

        return LinkMatch(recipeId: best.entry.recipeId, isPlaceholder: !best.entry.hasContent)
    }

    private static func exactCandidates(_ name: String) -> [String] {
        let noParens = name.replacingOccurrences(of: #"\([^)]*\)"#, with: " ", options: .regularExpression)
        var out: [String] = []
        func add(_ s: String) {
            let n = normalizeForLink(s)
            if !n.isEmpty && !out.contains(n) { out.append(n) }
        }
        add(noParens.components(separatedBy: ",").first ?? "")
        add(noParens)
        add(name)
        return out
    }
}
