import Foundation

public struct ParsedRecipeDraft: Sendable, Codable, Hashable {
    public var title: String?
    public var servings: Servings?
    public var ingredients: [Ingredient]
    public var instructions: [Instruction]
    public var leftover: [String]
    public var complete: Bool?
    public var description: String?
    public var timeEstimate: String?
    public var equipment: [String]?
    public var bookTitle: String?
    public var pageNumbers: [Int]?
    public var sourceImageText: String?

    public init(
        title: String? = nil,
        servings: Servings? = nil,
        ingredients: [Ingredient] = [],
        instructions: [Instruction] = [],
        leftover: [String] = [],
        complete: Bool? = nil,
        description: String? = nil,
        timeEstimate: String? = nil,
        equipment: [String]? = nil,
        bookTitle: String? = nil,
        pageNumbers: [Int]? = nil,
        sourceImageText: String? = nil
    ) {
        self.title = title
        self.servings = servings
        self.ingredients = ingredients
        self.instructions = instructions
        self.leftover = leftover
        self.complete = complete
        self.description = description
        self.timeEstimate = timeEstimate
        self.equipment = equipment
        self.bookTitle = bookTitle
        self.pageNumbers = pageNumbers
        self.sourceImageText = sourceImageText
    }

    public func toRecipe(id: String = UUID().uuidString.lowercased(), fallbackTitle: String = "Untitled Recipe") -> Recipe {
        Recipe(
            id: id,
            title: title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? title! : fallbackTitle,
            servings: servings,
            ingredients: ingredients,
            instructions: instructions,
            description: description,
            timeEstimate: timeEstimate,
            equipment: equipment,
            bookTitle: bookTitle,
            pageNumbers: pageNumbers,
            sourceImageText: sourceImageText
        )
    }
}

public enum RecipeTextParser {
    private static let ingredientHeadings: Set<String> = [
        "ingredients", "you will need", "you'll need", "shopping list",
    ]
    private static let instructionHeadings: Set<String> = [
        "instructions", "directions", "method", "preparation", "steps", "how to make", "procedure",
    ]

    public static func parse(_ raw: String) -> ParsedRecipeDraft {
        let lines = raw
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        var title: String?
        var ingredients: [Ingredient] = []
        var instructions: [Instruction] = []
        var leftover: [String] = []
        var servingsOut: Servings?

        enum Section { case preamble, ingredients, instructions, other }
        var section: Section = .preamble
        var stepNumber = 0

        for line in lines {
            if let heading = classifyHeading(line) {
                section = heading == .ingredients ? .ingredients : .instructions
                continue
            }
            if servingsOut == nil, let s = extractServings(line) {
                servingsOut = s
                continue
            }
            switch section {
            case .preamble:
                if title == nil { title = line } else { leftover.append(line) }
            case .ingredients:
                if let parsed = IngredientParser.parseLine(stripListBullet(line)) {
                    ingredients.append(parsed)
                } else {
                    leftover.append(line)
                }
            case .instructions:
                stepNumber += 1
                instructions.append(Instruction(stepNumber: stepNumber, text: stripStepNumber(line)))
            case .other:
                leftover.append(line)
            }
        }

        if ingredients.isEmpty && instructions.isEmpty && lines.count > 1 {
            for i in 1..<lines.count {
                let line = lines[i]
                if looksLikeStep(line) {
                    stepNumber += 1
                    instructions.append(Instruction(stepNumber: stepNumber, text: stripStepNumber(line)))
                } else if let parsed = IngredientParser.parseLine(stripListBullet(line)) {
                    ingredients.append(parsed)
                } else {
                    leftover.append(line)
                }
            }
        }

        return ParsedRecipeDraft(
            title: title,
            servings: servingsOut,
            ingredients: ingredients,
            instructions: instructions,
            leftover: leftover
        )
    }

    private enum HeadingKind { case ingredients, instructions }

    private static func classifyHeading(_ line: String) -> HeadingKind? {
        var clean = line.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ":. \t"))
        if ingredientHeadings.contains(clean) { return .ingredients }
        if instructionHeadings.contains(clean) { return .instructions }
        while clean.hasPrefix("#") { clean.removeFirst() }
        clean = clean.trimmingCharacters(in: .whitespaces)
        if ingredientHeadings.contains(clean) { return .ingredients }
        if instructionHeadings.contains(clean) { return .instructions }
        return nil
    }

    private static func extractServings(_ line: String) -> Servings? {
        let pattern = #"\b(?:serves|servings?|yields?|makes|serving size)\s*:?\s*(?:about\s+)?(\d+(?:\s*(?:-|–|to)\s*\d+)?)\s*([a-zA-Z][\w\s]{0,20})?"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
              let numStrRange = Range(match.range(at: 1), in: line)
        else { return nil }

        let numPart = String(line[numStrRange])
        let numRegex = try? NSRegularExpression(pattern: #"(\d+)(?:\s*(?:-|–|to)\s*(\d+))?"#)
        guard let nm = numRegex?.firstMatch(in: numPart, range: NSRange(numPart.startIndex..., in: numPart)),
              let loRange = Range(nm.range(at: 1), in: numPart),
              let lo = Double(numPart[loRange]), lo > 0
        else { return nil }

        let hi: Double? = nm.range(at: 2).location != NSNotFound
            ? Range(nm.range(at: 2), in: numPart).flatMap { Double(numPart[$0]) }
            : nil
        let amount = hi.map { ((lo + $0) / 2.0).rounded() } ?? lo
        let desc: String? = match.range(at: 2).location != NSNotFound
            ? Range(match.range(at: 2), in: line).map { String(line[$0]).trimmingCharacters(in: .whitespaces) }
            : nil
        return try? Servings(amount: amount, description: desc?.isEmpty == false ? desc : nil)
    }

    private static func stripListBullet(_ line: String) -> String {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        for prefix in ["- ", "* ", "• ", "· "] {
            if trimmed.hasPrefix(prefix) {
                return String(trimmed.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
            }
        }
        return trimmed
    }

    private static func stripStepNumber(_ line: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: #"^(?:step\s*)?\d+\s*[.):-]\s*"#, options: [.caseInsensitive]) else {
            return line
        }
        return regex.stringByReplacingMatches(in: line, range: NSRange(line.startIndex..., in: line), withTemplate: "")
            .trimmingCharacters(in: .whitespaces)
    }

    private static func looksLikeStep(_ line: String) -> Bool {
        if let regex = try? NSRegularExpression(pattern: #"^(?:step\s*)?\d+\s*[.):-]"#, options: [.caseInsensitive]),
           regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil
        {
            return true
        }
        let endsLikeSentence = line.hasSuffix(".") || line.hasSuffix("!") || line.hasSuffix("?")
        let startsWithDigit = line.first?.isNumber == true
        if endsLikeSentence && !startsWithDigit { return true }
        let words = line.split(whereSeparator: \.isWhitespace).count
        return line.count > 60 || words > 8
    }
}
