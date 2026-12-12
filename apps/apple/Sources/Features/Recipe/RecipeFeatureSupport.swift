import CookYourBooksData
import CookYourBooksDomain
import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

// Shared helpers for the Recipe / Cook Mode / Cooking Tracker / Shopping List
// features. Names are deliberately specific to avoid colliding with other
// feature folders in the single app module.

extension String {
    /// Trimmed, or `nil` when blank.
    var trimmedNonEmpty: String? {
        let t = trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }
}

// MARK: - Mutable recipe fields

/// Every `Recipe` field as a `var`, so edits never silently drop a field
/// (refs, links, simplified steps, cover, …) the way a hand-rolled init can.
struct RecipeFields: Sendable, Hashable {
    var id: String
    var title: String
    var servings: Servings?
    var ingredients: [Ingredient]
    var instructions: [Instruction]
    var notes: String?
    var parentRecipeId: String?
    var description: String?
    var timeEstimate: String?
    var equipment: [String]?
    var bookTitle: String?
    var pageNumbers: [Int]?
    var sourceImageText: String?
    var sourceUrl: String?
    var starred: Bool
    var coverImagePath: String?

    init(_ r: Recipe) {
        id = r.id
        title = r.title
        servings = r.servings
        ingredients = r.ingredients
        instructions = r.instructions
        notes = r.notes
        parentRecipeId = r.parentRecipeId
        description = r.description
        timeEstimate = r.timeEstimate
        equipment = r.equipment
        bookTitle = r.bookTitle
        pageNumbers = r.pageNumbers
        sourceImageText = r.sourceImageText
        sourceUrl = r.sourceUrl
        starred = r.starred
        coverImagePath = r.coverImagePath
    }

    var recipe: Recipe {
        Recipe(
            id: id,
            title: title,
            servings: servings,
            ingredients: ingredients,
            instructions: instructions,
            notes: notes,
            parentRecipeId: parentRecipeId,
            description: description,
            timeEstimate: timeEstimate,
            equipment: equipment,
            bookTitle: bookTitle,
            pageNumbers: pageNumbers,
            sourceImageText: sourceImageText,
            sourceUrl: sourceUrl,
            starred: starred,
            coverImagePath: coverImagePath
        )
    }
}

extension Recipe {
    /// A full copy with fresh recipe / ingredient / instruction ids (step refs
    /// remapped). Unlike `adapted()` it keeps the title, links and cover.
    func duplicatedForCopy() -> Recipe {
        var idMap: [String: String] = [:]
        let newIngredients = ingredients.map { ing -> Ingredient in
            let newId = UUID().uuidString.lowercased()
            idMap[ing.id] = newId
            return Ingredient(
                id: newId,
                type: ing.type,
                name: ing.name,
                quantity: ing.quantity,
                preparation: ing.preparation,
                notes: ing.notes,
                description: ing.description,
                linkedRecipeId: ing.linkedRecipeId,
                linkSource: ing.linkSource
            )
        }
        let newInstructions = instructions.map { step in
            Instruction(
                stepNumber: step.stepNumber,
                text: step.text,
                ingredientRefs: step.ingredientRefs.compactMap { ref in
                    idMap[ref.ingredientId].map { IngredientRef(ingredientId: $0, quantity: ref.quantity) }
                },
                temperature: step.temperature,
                subInstructions: step.subInstructions,
                simplifiedSteps: step.simplifiedSteps,
                notes: step.notes
            )
        }
        var fields = RecipeFields(self)
        fields.id = UUID().uuidString.lowercased()
        fields.ingredients = newIngredients
        fields.instructions = newInstructions
        fields.starred = false
        return fields.recipe
    }

    /// "1 cup flour, sifted" style line.
    var ingredientLines: [String] {
        ingredients.map { RecipeIngredientText.line($0) }
    }
}

enum RecipeIngredientText {
    static func line(_ ing: Ingredient) -> String {
        var parts: [String] = []
        if ing.isMeasured, let q = ing.quantity { parts.append(q.formatted) }
        parts.append(ing.name)
        var s = parts.joined(separator: " ")
        if let prep = ing.preparation, !prep.isEmpty { s += ", \(prep)" }
        if !ing.isMeasured, let desc = ing.description, !desc.isEmpty { s += " (\(desc))" }
        return s
    }
}

// MARK: - Day-only ISO dates (`cooking_events.event_date`)

enum CookingDay {
    static func iso(_ date: Date) -> String {
        let c = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 1970, c.month ?? 1, c.day ?? 1)
    }

    static func date(_ iso: String) -> Date? {
        let parts = iso.prefix(10).split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return Calendar.current.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
    }

    static var todayISO: String { iso(Date()) }

    static func addingDays(_ days: Int, to iso: String) -> String {
        guard let d = date(iso), let next = Calendar.current.date(byAdding: .day, value: days, to: d) else { return iso }
        return self.iso(next)
    }

    /// "Today", "Tomorrow", "Yesterday", else e.g. "Sat, Dec 14".
    static func display(_ iso: String) -> String {
        guard let d = date(iso) else { return iso }
        let cal = Calendar.current
        if cal.isDateInToday(d) { return "Today" }
        if cal.isDateInTomorrow(d) { return "Tomorrow" }
        if cal.isDateInYesterday(d) { return "Yesterday" }
        return d.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
    }
}

extension MealSlot {
    var label: String {
        switch self {
        case .breakfast: "Breakfast"
        case .lunch: "Lunch"
        case .dinner: "Dinner"
        case .snack: "Snack"
        }
    }

    var symbol: String {
        switch self {
        case .breakfast: "sunrise"
        case .lunch: "sun.max"
        case .dinner: "moon.stars"
        case .snack: "carrot"
        }
    }
}

extension OccasionCategory {
    var label: String {
        switch self {
        case .meal: "Meal"
        case .celebration: "Celebration"
        case .practice: "Practice"
        case .mealPrep: "Meal prep"
        case .other: "Other"
        }
    }
}

// MARK: - Image encoding (ImageIO: identical on iOS and macOS)

enum RecipeImageEncoding {
    /// `COVER_MAX_EDGE` / `COVER_THUMB_MAX_EDGE` in `coverImage.ts`.
    static let coverMaxEdge = 1280
    static let thumbMaxEdge = 640
    /// Cooking photos (`FULL_WIDTH` in `cooking/photos.tsx`).
    static let photoMaxEdge = 1280

    /// Downscale (respecting EXIF orientation) and re-encode as JPEG.
    static func jpeg(from data: Data, maxPixelSize: Int, quality: Double = 0.82) -> Data? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            out as CFMutableData,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }
}

// MARK: - Reading text size (persisted)

enum RecipeTextScale {
    static let storageKey = "cookyourbooks.recipe.textScale"
    static let steps: [Double] = [0.85, 1.0, 1.15, 1.3, 1.5, 1.75, 2.0]

    #if os(macOS)
    static let bodyBase: CGFloat = 13
    #else
    static let bodyBase: CGFloat = 17
    #endif

    static func larger(_ s: Double) -> Double { steps.first { $0 > s + 0.001 } ?? steps.last! }
    static func smaller(_ s: Double) -> Double { steps.last { $0 < s - 0.001 } ?? steps.first! }

    static func font(_ scale: Double, relative: CGFloat = 1, weight: Font.Weight = .regular) -> Font {
        .system(size: bodyBase * relative * CGFloat(scale), weight: weight)
    }
}

// MARK: - Recipe picker data

/// A pickable recipe row (cards are cheap; bodies are loaded on demand).
struct PickableRecipe: Identifiable, Hashable, Sendable {
    let id: String
    let title: String
    let collectionTitle: String?
    let hasContent: Bool
}

@MainActor
enum RecipeLibraryIndex {
    static func all(_ model: AppModel, limit: Int = 5000) -> [PickableRecipe] {
        guard let repo = model.repository else { return [] }
        let cards = (try? repo.listAllRecipeCards(ownerId: model.currentOwnerId, limit: limit)) ?? []
        return cards
            .map { PickableRecipe(id: $0.id, title: $0.title, collectionTitle: $0.collectionTitle, hasContent: $0.hasContent) }
            .sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
    }

    static func filter(_ items: [PickableRecipe], query: String) -> [PickableRecipe] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return items }
        return items.filter {
            $0.title.localizedCaseInsensitiveContains(q) || ($0.collectionTitle?.localizedCaseInsensitiveContains(q) ?? false)
        }
    }
}

extension AppModel {
    /// Signed in with a real (non-offline) Supabase session.
    var isOnlineAccount: Bool { !(session?.accessToken.isEmpty ?? true) }
}
