import Foundation

public struct RecipeTag: Sendable, Codable, Hashable, Identifiable {
    public let id: String
    public let ownerId: String
    public let recipeId: String
    public let label: String
    public let sharedWithHouseholdId: String?

    public init(
        id: String = UUID().uuidString.lowercased(),
        ownerId: String = "",
        recipeId: String,
        label rawLabel: String,
        sharedWithHouseholdId: String? = nil
    ) throws {
        let normalized = Self.normalizeLabel(rawLabel)
        guard !normalized.isEmpty else {
            throw DomainError.emptyTagLabel
        }
        self.id = id
        self.ownerId = ownerId
        self.recipeId = recipeId
        self.label = normalized
        self.sharedWithHouseholdId = sharedWithHouseholdId
    }

    public init(
        uncheckedId id: String,
        ownerId: String,
        recipeId: String,
        label: String,
        sharedWithHouseholdId: String? = nil
    ) {
        self.id = id
        self.ownerId = ownerId
        self.recipeId = recipeId
        self.label = label
        self.sharedWithHouseholdId = sharedWithHouseholdId
    }

    public static func normalizeLabel(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .lowercased()
    }
}
