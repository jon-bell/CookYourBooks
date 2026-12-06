import Foundation

public struct CollectionNote: Sendable, Codable, Hashable, Identifiable {
    public let id: String
    public let collectionId: String?
    public let ownerId: String
    public let importItemId: String?
    public let title: String
    public let body: String
    public let pageNumbers: [Int]?
    public let sourceImageText: String?
    public let sortOrder: Int
    public let sharedWithHouseholdId: String?

    public init(
        id: String = UUID().uuidString.lowercased(),
        collectionId: String?,
        ownerId: String = "",
        importItemId: String? = nil,
        title: String? = nil,
        body: String,
        pageNumbers: [Int]? = nil,
        sourceImageText: String? = nil,
        sortOrder: Int = 0,
        sharedWithHouseholdId: String? = nil
    ) {
        self.id = id
        self.collectionId = collectionId
        self.ownerId = ownerId
        self.importItemId = importItemId
        let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.title = trimmed.isEmpty ? "Note" : trimmed
        self.body = body
        self.pageNumbers = pageNumbers
        self.sourceImageText = sourceImageText
        self.sortOrder = sortOrder
        self.sharedWithHouseholdId = sharedWithHouseholdId
    }
}
