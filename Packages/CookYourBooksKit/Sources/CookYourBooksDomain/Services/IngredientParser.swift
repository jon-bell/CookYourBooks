import Foundation

public enum IngredientParser {
    /// Parses a single natural-language ingredient line into a measured or vague `Ingredient`.
    public static func parseLine(_ line: String) -> Ingredient? {
        var trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
            trimmed = String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces)
        }
        guard !trimmed.isEmpty else { return nil }

        let lower = trimmed.lowercased()
        if lower.contains("to taste") || lower.hasPrefix("a pinch") || lower.hasPrefix("a dash") {
            return .vague(name: stripVaguePhrases(trimmed))
        }

        let pattern = #"^(\d+(?:\s+\d+\/\d+)?|\d+\/\d+|\d+(?:\.\d+)?)\s+(\S+)\s+(.+)$"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
              let qtyRange = Range(match.range(at: 1), in: trimmed),
              let unitRange = Range(match.range(at: 2), in: trimmed),
              let restRange = Range(match.range(at: 3), in: trimmed)
        else {
            return .vague(name: trimmed)
        }

        let rawQty = String(trimmed[qtyRange])
        let rawUnit = String(trimmed[unitRange])
        let rest = String(trimmed[restRange])

        guard let qty = parseQuantityText(rawQty: rawQty, rawUnit: rawUnit) else {
            return .vague(name: trimmed)
        }

        let (name, preparation) = splitNameAndPrep(rest)
        return .measured(name: name, quantity: qty, preparation: preparation)
    }

    private static func parseQuantityText(rawQty: String, rawUnit: String) -> Quantity? {
        let singularUnit = rawUnit.lowercased().hasSuffix("s") ? String(rawUnit.dropLast()) : rawUnit
        guard let unit = Units.find(rawUnit) ?? Units.find(singularUnit) else { return nil }

        // Mixed number: "1 1/2"
        let mixedParts = rawQty.split(whereSeparator: \.isWhitespace)
        if mixedParts.count == 2,
           let whole = Int(mixedParts[0]),
           let frac = parseFraction(String(mixedParts[1]))
        {
            return try? .makeFractional(whole: whole, numerator: frac.0, denominator: frac.1, unit: unit.name)
        }

        // Pure fraction: "1/2"
        if let frac = parseFraction(rawQty) {
            return try? .makeFractional(whole: 0, numerator: frac.0, denominator: frac.1, unit: unit.name)
        }

        // Decimal or integer
        if let num = Double(rawQty), num.isFinite {
            return try? .makeExact(num, unit: unit.name)
        }
        return nil
    }

    private static func parseFraction(_ s: String) -> (Int, Int)? {
        let parts = s.split(separator: "/")
        guard parts.count == 2, let n = Int(parts[0]), let d = Int(parts[1]), d > 0 else { return nil }
        return (n, d)
    }

    private static func splitNameAndPrep(_ rest: String) -> (String, String?) {
        guard let idx = rest.firstIndex(of: ",") else {
            return (rest.trimmingCharacters(in: .whitespaces), nil)
        }
        let name = String(rest[..<idx]).trimmingCharacters(in: .whitespaces)
        let prep = String(rest[rest.index(after: idx)...]).trimmingCharacters(in: .whitespaces)
        return (name, prep.isEmpty ? nil : prep)
    }

    private static func stripVaguePhrases(_ s: String) -> String {
        var out = s
        let patterns = [
            #"\s+to taste\b"#,
            #"^a pinch of\s+"#,
            #"^a dash of\s+"#,
        ]
        for p in patterns {
            if let r = try? NSRegularExpression(pattern: p, options: [.caseInsensitive]) {
                out = r.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "")
            }
        }
        return out.trimmingCharacters(in: .whitespaces)
    }
}
