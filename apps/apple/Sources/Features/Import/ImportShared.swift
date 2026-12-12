import CookYourBooksData
import CookYourBooksDomain
import CookYourBooksSync
import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

// Shared building blocks for every import surface (scan, link, PDF, review).
// Image work uses ImageIO/CoreGraphics only, so it compiles identically on
// iOS and macOS without UIKit/AppKit.

// MARK: - Image processing

/// One page prepared for upload: full-size + thumbnail JPEG.
struct ImportPreparedPage: Identifiable, Hashable, Sendable {
    let id: UUID
    let fullJpeg: Data
    let thumbJpeg: Data
    var joinsPrevious: Bool = false
    var kind: ImportPageKind = .recipe
    var sourcePdfPage: Int?

    init(id: UUID = UUID(), fullJpeg: Data, thumbJpeg: Data, joinsPrevious: Bool = false, kind: ImportPageKind = .recipe, sourcePdfPage: Int? = nil) {
        self.id = id
        self.fullJpeg = fullJpeg
        self.thumbJpeg = thumbJpeg
        self.joinsPrevious = joinsPrevious
        self.kind = kind
        self.sourcePdfPage = sourcePdfPage
    }

    var upload: ImportPageUpload {
        ImportPageUpload(fullJpeg: fullJpeg, thumbJpeg: thumbJpeg, kind: kind, joinsPrevious: joinsPrevious, sourcePdfPage: sourcePdfPage)
    }
}

/// Mirrors `apps/web/src/import/imageProcessing.ts`: 1500px-wide pages, 256px
/// thumbs, JPEG quality 0.85, EXIF orientation baked in.
enum ImportImageProcessor {
    static let pageWidth: CGFloat = 1500
    static let thumbWidth: CGFloat = 256
    static let jpegQuality: CGFloat = 0.85

    static func prepare(imageData: Data) -> ImportPreparedPage? {
        guard let source = CGImageSourceCreateWithData(imageData as CFData, nil) else { return nil }
        guard let full = downscaled(source: source, targetWidth: pageWidth),
              let thumb = downscaled(source: source, targetWidth: thumbWidth),
              let fullJpeg = jpegData(full),
              let thumbJpeg = jpegData(thumb)
        else { return nil }
        return ImportPreparedPage(fullJpeg: fullJpeg, thumbJpeg: thumbJpeg)
    }

    static func prepare(cgImage: CGImage, sourcePdfPage: Int? = nil) -> ImportPreparedPage? {
        guard let data = jpegData(cgImage), var page = prepare(imageData: data) else { return nil }
        page.sourcePdfPage = sourcePdfPage
        return page
    }

    /// Thumbnail-API downscale (applies EXIF orientation, never upscales).
    static func downscaled(source: CGImageSource, targetWidth: CGFloat) -> CGImage? {
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        var w = (props?[kCGImagePropertyPixelWidth] as? CGFloat) ?? targetWidth
        var h = (props?[kCGImagePropertyPixelHeight] as? CGFloat) ?? targetWidth
        if let orientation = props?[kCGImagePropertyOrientation] as? UInt32, (5...8).contains(orientation) {
            swap(&w, &h)
        }
        let scale = min(1, targetWidth / max(w, 1))
        let maxPixel = max(1, Int((max(w, h) * scale).rounded()))
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, opts as CFDictionary)
    }

    static func jpegData(_ image: CGImage, quality: CGFloat = jpegQuality) -> Data? {
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    static func cgImage(from data: Data) -> CGImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(src, 0, nil)
    }
}

/// Displays JPEG bytes without UIImage/NSImage.
struct ImportJPEGThumbnail: View {
    let data: Data
    var body: some View {
        if let cg = ImportImageProcessor.cgImage(from: data) {
            Image(decorative: cg, scale: 1)
                .resizable()
                .scaledToFill()
        } else {
            Color.secondary.opacity(0.2)
        }
    }
}

/// Signed-URL thumbnail for a page stored in the private `imports` bucket.
struct ImportStorageThumbnail: View {
    @Environment(AppModel.self) private var model
    let path: String?
    @State private var url: URL?

    var body: some View {
        Group {
            if let url {
                AsyncImage(url: url) { phase in
                    switch phase {
                    case .success(let image): image.resizable().scaledToFill()
                    case .failure: Image(systemName: "photo").foregroundStyle(.secondary)
                    default: ProgressView()
                    }
                }
            } else {
                Color.secondary.opacity(0.15)
                    .overlay(Image(systemName: "doc.text.image").foregroundStyle(.secondary))
            }
        }
        .task(id: path) {
            guard let path, !path.isEmpty else { return }
            url = try? await model.supabaseClient.importImageURL(path: path)
        }
    }
}

// MARK: - Draft editing

/// Editable text projection of a `ParsedRecipeDraft` (one ingredient / step per line).
struct ImportDraftEditorState: Equatable {
    var title: String
    var servings: String
    var timeEstimate: String
    var description: String
    var ingredientsText: String
    var instructionsText: String

    init(draft: ParsedRecipeDraft) {
        title = draft.title ?? ""
        servings = draft.servings.map { Quantity.formatNumber($0.amount) } ?? ""
        timeEstimate = draft.timeEstimate ?? ""
        description = draft.description ?? ""
        ingredientsText = draft.ingredients.map(Self.line(for:)).joined(separator: "\n")
        instructionsText = draft.instructions.map(\.text).joined(separator: "\n")
    }

    static func line(for ing: Ingredient) -> String {
        let prep = ing.preparation.map { ", \($0)" } ?? ""
        if ing.isMeasured, let qty = ing.quantity {
            return "\(qty.formatted) \(ing.name)\(prep)"
        }
        let desc = ing.description.map { " \($0)" } ?? ""
        return "\(ing.name)\(desc)\(prep)"
    }

    /// Rebuild a recipe. Ingredients/steps whose line text is unchanged keep their
    /// original parsed structure (ids, quantities, step refs); edited lines are re-parsed.
    func recipe(from original: ParsedRecipeDraft, sourceUrl: String?) -> Recipe {
        let origIngredients = Dictionary(original.ingredients.map { (Self.line(for: $0), $0) }, uniquingKeysWith: { a, _ in a })
        let ingredients: [Ingredient] = ingredientsText
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .compactMap { origIngredients[$0] ?? IngredientParser.parseLine($0) }
        let keptIds = Set(ingredients.map(\.id))
        let origSteps = Dictionary(original.instructions.map { ($0.text, $0) }, uniquingKeysWith: { a, _ in a })
        let instructions: [Instruction] = instructionsText
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .enumerated()
            .map { idx, text in
                if let orig = origSteps[text] {
                    return Instruction(
                        id: orig.id, stepNumber: idx + 1, text: text,
                        ingredientRefs: orig.ingredientRefs.filter { keptIds.contains($0.ingredientId) },
                        temperature: orig.temperature, subInstructions: orig.subInstructions,
                        simplifiedSteps: orig.simplifiedSteps, notes: orig.notes
                    )
                }
                return Instruction(stepNumber: idx + 1, text: text)
            }
        let servingsValue = Double(servings.trimmingCharacters(in: .whitespaces)).flatMap { $0 > 0 ? $0 : nil }
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return Recipe(
            title: trimmedTitle.isEmpty ? "Untitled Recipe" : trimmedTitle,
            servings: servingsValue.map { Servings(uncheckedAmount: $0, description: original.servings?.description) },
            ingredients: ingredients,
            instructions: instructions,
            description: description.isEmpty ? nil : description,
            timeEstimate: timeEstimate.isEmpty ? nil : timeEstimate,
            equipment: original.equipment,
            bookTitle: original.bookTitle,
            pageNumbers: original.pageNumbers,
            sourceImageText: original.sourceImageText,
            sourceUrl: sourceUrl
        )
    }
}

/// Form sections for editing a draft in place.
struct ImportDraftEditorSections: View {
    @Binding var state: ImportDraftEditorState
    var leftover: [String] = []

    var body: some View {
        Section("Recipe") {
            TextField("Title", text: $state.title)
            TextField("Servings", text: $state.servings)
            #if os(iOS)
                .keyboardType(.decimalPad)
            #endif
            TextField("Time estimate", text: $state.timeEstimate)
            TextField("Description", text: $state.description, axis: .vertical)
                .lineLimit(1...4)
        }
        Section {
            TextEditor(text: $state.ingredientsText)
                .frame(minHeight: 140)
                .font(.callout)
        } header: {
            Text("Ingredients (one per line)")
        }
        Section {
            TextEditor(text: $state.instructionsText)
                .frame(minHeight: 160)
                .font(.callout)
        } header: {
            Text("Instructions (one step per line)")
        }
        if !leftover.isEmpty {
            Section {
                ForEach(Array(leftover.enumerated()), id: \.offset) { _, line in
                    Text(line).font(.footnote).foregroundStyle(.secondary)
                }
            } header: {
                Text("Unplaced lines")
            } footer: {
                Text("The model couldn't place these lines. Copy anything useful into the fields above.")
            }
        }
    }
}

/// Read-only summary of a draft (for list rows and previews).
struct ImportDraftSummaryView: View {
    let draft: ParsedRecipeDraft

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(draft.title ?? "Untitled Recipe").font(.headline)
            HStack(spacing: 12) {
                Label("\(draft.ingredients.count)", systemImage: "list.bullet")
                Label("\(draft.instructions.count)", systemImage: "list.number")
                if let s = draft.servings { Label(s.formatted, systemImage: "person.2") }
                if draft.complete == false {
                    Label("Partial", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }
}

// MARK: - Collection targeting

/// Sentinel picker values.
enum ImportCollectionChoice {
    /// Auto: find-or-create the per-platform WEBSITE collection (web parity).
    static let automatic = "__auto__"
}

struct ImportCollectionPicker: View {
    @Environment(AppModel.self) private var model
    @Binding var selection: String
    var allowAutomatic: Bool = false
    var automaticLabel: String = "Automatic (by source)"

    var body: some View {
        Picker("Save to", selection: $selection) {
            if allowAutomatic {
                Text(automaticLabel).tag(ImportCollectionChoice.automatic)
            }
            ForEach(ownedCollections) { c in
                Text(c.title).tag(c.id)
            }
        }
    }

    private var ownedCollections: [CollectionSummary] {
        model.collectionSummaries.filter { $0.ownerId == model.currentOwnerId }
    }
}

// MARK: - Saving

@MainActor
enum ImportSaver {
    /// Port of `findOrCreateWebCollectionByPlatform`: oldest owned WEBSITE
    /// collection titled `platformTitle`, else create one.
    static func findOrCreateWebCollection(model: AppModel, platformTitle: String, sourceUrl: String?) throws -> String {
        guard let repo = model.repository else { throw ImportSaveError.noLibrary }
        let owner = model.currentOwnerId
        let existing = model.collectionSummaries
            .filter { $0.ownerId == owner && $0.sourceType == SourceType.website.rawValue && $0.title == platformTitle }
            .min { $0.updatedAt < $1.updatedAt }
        if let existing { return existing.id }
        let collection = RecipeCollection.web(ownerId: owner, title: platformTitle, siteName: platformTitle)
        try repo.saveCollection(collection, ownerId: owner)
        return collection.id
    }

    /// Resolve the picker value to a concrete collection id.
    static func resolveCollection(model: AppModel, selection: String, platformTitle: String, sourceUrl: String?) throws -> String {
        if selection.isEmpty || selection == ImportCollectionChoice.automatic {
            return try findOrCreateWebCollection(model: model, platformTitle: platformTitle, sourceUrl: sourceUrl)
        }
        return selection
    }

    static func save(_ recipe: Recipe, model: AppModel, collectionId: String) throws {
        guard let repo = model.repository else { throw ImportSaveError.noLibrary }
        try repo.saveRecipe(recipe, collectionId: collectionId)
        model.refreshOutboxCount()
    }

    /// Kick a background sync so the save reaches Supabase.
    static func syncSoon(model: AppModel) {
        Task { await model.syncNow() }
    }
}

enum ImportSaveError: LocalizedError {
    case noLibrary
    case notSignedIn

    var errorDescription: String? {
        switch self {
        case .noLibrary: "Your library isn't open yet. Try again in a moment."
        case .notSignedIn: "Sign in to use AI import — it runs on your account's server-side key."
        }
    }
}

extension AppModel {
    /// AI import needs a real Supabase session (offline mode can't reach Edge Functions).
    var canUseCloudImport: Bool {
        guard let session else { return false }
        return !session.accessToken.isEmpty
    }
}

func importErrorMessage(_ error: Error) -> String {
    (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
}

/// Removes files the Share Extension copied into the app-group container once consumed.
enum ImportSharedFiles {
    static func remove(_ urls: [URL]) {
        for url in urls where url.isFileURL {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// Reads a shared file, tolerating security-scoped URLs (fileImporter on macOS/iOS).
    static func readData(at url: URL) throws -> Data {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        return try Data(contentsOf: url)
    }
}
