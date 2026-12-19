import CookYourBooksDomain
import Foundation
import Testing

// Mirrors `apps/web/src/import/tocMatch.test.ts` (the contract) plus the
// placeholder-folding rules from `promoteDraft.ts` / `TocReviewPanel.tsx`.

private func entry(_ title: String, _ page: Int? = nil, id: String? = nil) -> TocEntry {
    TocEntry(id: id ?? title, title: title, pageNumber: page)
}

@Suite("TocMatcher")
struct TocMatcherTests {
    @Test("Exact normalized match scores 1, ignoring case and punctuation")
    func exact() {
        #expect(TocMatcher.score("Chocolate Chip Cookies", "chocolate chip cookies") == 1)
        #expect(TocMatcher.score("Chocolate-Chip Cookies!", "chocolate chip cookies") == 1)
        #expect(TocMatcher.normalize("  Crème  Brûlée!! ") == "cr me br l e")
    }

    @Test("Containment scores 0.7 + 0.2 × length ratio")
    func containment() {
        let s = TocMatcher.score("Cookies", "Chocolate Chip Cookies")
        #expect(s > 0.6)
        #expect(abs(s - (0.7 + 0.2 * 7.0 / 22.0)) < 1e-12)
    }

    @Test("Unrelated titles score low; empty input scores 0")
    func lowAndEmpty() {
        #expect(TocMatcher.score("Pumpkin Pie", "Beef Wellington") < 0.4)
        #expect(TocMatcher.score("", "anything") == 0)
        #expect(TocMatcher.score("anything", "") == 0)
        #expect(TocMatcher.score("!!!", "anything") == 0)
    }

    @Test("Levenshtein distance and score")
    func levenshtein() {
        #expect(TocMatcher.levenshtein("kitten", "sitting") == 3)
        #expect(TocMatcher.levenshtein("", "abc") == 3)
        #expect(TocMatcher.levenshtein("abc", "abc") == 0)
        // "garam masala" vs "garam masalla": one insertion over 13 chars.
        #expect(abs(TocMatcher.score("Garam Masala", "garam masalla") - (1 - 1.0 / 13.0)) < 1e-12)
    }

    @Test("suggest ranks best first, filters, limits, and tie-breaks on page")
    func suggest() {
        let entries = [
            entry("Chocolate Chip Cookies", 14, id: "a"),
            entry("Oatmeal Raisin Cookies", 18, id: "b"),
            entry("Beef Wellington", 92, id: "c"),
            entry("Chocolate Mousse", 110, id: "d"),
        ]
        #expect(TocMatcher.suggest(title: "chocolate chip cookies", entries: entries).first?.entry.id == "a")
        let strict = TocMatcher.suggest(title: "Beef Wellington", entries: entries, minScore: 0.9)
        #expect(strict.map(\.entry.id) == ["c"])
        #expect(TocMatcher.suggest(title: "cookies", entries: entries, limit: 1).count == 1)
        let tie = TocMatcher.suggest(title: "cookies", entries: [entry("Cookies", 50, id: "first"), entry("Cookies", 25, id: "second")])
        #expect(tie.first?.entry.id == "second")
        let noPage = TocMatcher.suggest(title: "cookies", entries: [entry("Cookies", nil, id: "x"), entry("Cookies", 3, id: "y")])
        #expect(noPage.map(\.entry.id) == ["y", "x"])
    }

    @Test("existingMatch flags ToC lines already in the cookbook at ≥ 0.85")
    func existing() {
        let recipes = [TocMatchCandidate(id: "r1", title: "Garam Masala"), TocMatchCandidate(id: "r2", title: "Naan")]
        #expect(TocMatcher.existingMatch(for: "garam masala", in: recipes)?.id == "r1")
        #expect(TocMatcher.existingMatch(for: "Chana Masala", in: recipes) == nil)
    }

    @Test("resolveTarget folds a draft into its placeholder, preferring placeholders on ties")
    func resolve() {
        let candidates = [
            TocMatchCandidate(id: "full", title: "Pancakes", hasContent: true),
            TocMatchCandidate(id: "ph", title: "pancakes", hasContent: false),
            TocMatchCandidate(id: "other", title: "Waffles", hasContent: false),
        ]
        #expect(TocMatcher.resolveTarget(draftTitle: "Pancakes!", candidates: candidates)?.id == "ph")
        #expect(TocMatcher.resolveTarget(draftTitle: "Pancakes", candidates: candidates, excluding: ["ph"])?.id == "full")
        #expect(TocMatcher.resolveTarget(draftTitle: "Crepes", candidates: candidates) == nil)
        #expect(TocMatcher.resolveTarget(draftTitle: "   ", candidates: candidates) == nil)
        #expect(TocMatcher.resolveTarget(draftTitle: nil, candidates: candidates) == nil)
        // A higher score wins over placeholder preference.
        let ranked = [
            TocMatchCandidate(id: "near", title: "Garam Masalla", hasContent: false),
            TocMatchCandidate(id: "exact", title: "Garam Masala", hasContent: true),
        ]
        #expect(TocMatcher.resolveTarget(draftTitle: "garam masala", candidates: ranked)?.id == "exact")
    }

    @Test("resolveTarget(placeholdersOnly:) never folds into a recipe with content")
    func resolvePlaceholdersOnly() {
        let candidates = [
            TocMatchCandidate(id: "full", title: "Pancakes", hasContent: true),
            TocMatchCandidate(id: "ph", title: "Pancakes", hasContent: false),
        ]
        #expect(TocMatcher.resolveTarget(draftTitle: "Pancakes", candidates: candidates, placeholdersOnly: true)?.id == "ph")
        // With the placeholder used up, the full recipe is NOT a fallback target.
        #expect(TocMatcher.resolveTarget(
            draftTitle: "Pancakes", candidates: candidates, excluding: ["ph"], placeholdersOnly: true) == nil)
        // A better-scoring full recipe can't outrank a placeholder either.
        let ranked = [
            TocMatchCandidate(id: "near", title: "Garam Masalla", hasContent: false),
            TocMatchCandidate(id: "exact", title: "Garam Masala", hasContent: true),
        ]
        #expect(TocMatcher.resolveTarget(draftTitle: "garam masala", candidates: ranked, placeholdersOnly: true)?.id == "near")
        #expect(TocMatcher.resolveTarget(
            draftTitle: "Garam Masala", candidates: [candidates[0]], placeholdersOnly: true) == nil)
    }

    @Test("parsePage mirrors Number(x) > 0")
    func parsePage() {
        #expect(TocMatcher.parsePage("12") == 12)
        #expect(TocMatcher.parsePage(" 7 ") == 7)
        #expect(TocMatcher.parsePage("") == nil)
        #expect(TocMatcher.parsePage("0") == nil)
        #expect(TocMatcher.parsePage("-3") == nil)
        #expect(TocMatcher.parsePage("p. 4") == nil)
    }

    @Test("parsePage rejects overflowing, fractional and out-of-range input without trapping")
    func parsePageOverflow() {
        #expect(TocMatcher.parsePage("1e100") == nil)
        #expect(TocMatcher.parsePage("1e30") == nil)
        #expect(TocMatcher.parsePage("0.5") == nil)
        #expect(TocMatcher.parsePage("3.7") == nil)
        #expect(TocMatcher.parsePage("99999999999999999999999") == nil)
        #expect(TocMatcher.parsePage("2147483648") == nil)
        #expect(TocMatcher.parsePage("2147483647") == 2_147_483_647)
        #expect(TocMatcher.parsePage("inf") == nil)
        #expect(TocMatcher.parsePage("nan") == nil)
        #expect(TocMatcher.isInvalidPageInput("") == false)
        #expect(TocMatcher.isInvalidPageInput("  ") == false)
        #expect(TocMatcher.isInvalidPageInput("12") == false)
        #expect(TocMatcher.isInvalidPageInput("1e100") == true)
        #expect(TocMatcher.isInvalidPageInput("abc") == true)
    }
}
