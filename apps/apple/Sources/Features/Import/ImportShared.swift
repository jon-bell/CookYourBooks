import CookYourBooksData
import CookYourBooksDomain
import CookYourBooksSync
import CryptoKit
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
        return prepare(source: source)
    }

    static func prepare(fileURL: URL) -> ImportPreparedPage? {
        let scoped = fileURL.startAccessingSecurityScopedResource()
        defer { if scoped { fileURL.stopAccessingSecurityScopedResource() } }
        guard let source = CGImageSourceCreateWithURL(fileURL as CFURL, nil) else { return nil }
        return prepare(source: source)
    }

    private static func prepare(source: CGImageSource) -> ImportPreparedPage? {
        guard let full = downscaled(source: source, targetWidth: pageWidth),
              let thumb = downscaled(source: source, targetWidth: thumbWidth),
              let fullJpeg = jpegData(full),
              let thumbJpeg = jpegData(thumb)
        else { return nil }
        return ImportPreparedPage(fullJpeg: fullJpeg, thumbJpeg: thumbJpeg)
    }

    static func prepare(cgImage: CGImage, sourcePdfPage: Int? = nil) -> ImportPreparedPage? {
        guard let data = jpegData(cgImage),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let thumb = downscaled(source: source, targetWidth: thumbWidth),
              let thumbData = jpegData(thumb) else { return nil }
        return ImportPreparedPage(fullJpeg: data, thumbJpeg: thumbData, sourcePdfPage: sourcePdfPage)
    }

    /// Thumbnail-API downscale (applies EXIF orientation, never upscales).
    static func downscaled(source: CGImageSource, targetWidth: CGFloat) -> CGImage? {
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        var w = (props?[kCGImagePropertyPixelWidth] as? CGFloat) ?? targetWidth
        var h = (props?[kCGImagePropertyPixelHeight] as? CGFloat) ?? targetWidth
        if let orientation = props?[kCGImagePropertyOrientation] as? UInt32, (5...8).contains(orientation) {
            swap(&w, &h)
        }
        guard w.isFinite, h.isFinite, w > 0, h > 0 else { return nil }
        let scale = min(1, targetWidth / w, (targetWidth * 2) / max(w, h))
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
    var fits = false
    @State private var url: URL?

    var body: some View {
        Group {
            if let url {
                AsyncImage(url: url) { phase in
                    switch phase {
                    case .success(let image): image.resizable().aspectRatio(contentMode: fits ? .fit : .fill)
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
            url = nil
            guard let path, !path.isEmpty else { return }
            let signed = try? await model.supabaseClient.importImageURL(path: path)
            if !Task.isCancelled { url = signed }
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

    /// Reuse unchanged fields verbatim, including folded steps and serving ranges.
    func editedDraft(_ original: ParsedRecipeDraft) -> ParsedRecipeDraft {
        let baseline = Self(draft: original)
        var edited = original
        edited.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if edited.title?.isEmpty == true { edited.title = nil }
        if servings != baseline.servings {
            let amount = Double(servings.trimmingCharacters(in: .whitespaces))
            edited.servings = amount.flatMap { try? Servings(amount: $0, description: original.servings?.description) }
        }
        edited.description = description.isEmpty ? nil : description
        edited.timeEstimate = timeEstimate.isEmpty ? nil : timeEstimate
        if ingredientsText != baseline.ingredientsText {
            var existing = Dictionary(grouping: original.ingredients, by: Self.line(for:))
            edited.ingredients = Self.lines(ingredientsText).compactMap { text in
                existing[text]?.isEmpty == false ? existing[text]?.removeFirst() : IngredientParser.parseLine(text)
            }
        }
        if instructionsText != baseline.instructionsText {
            var existing = Dictionary(grouping: original.instructions, by: \.text)
            edited.instructions = Self.lines(instructionsText).enumerated().map { index, text in
                let step = existing[text]?.isEmpty == false ? existing[text]?.removeFirst() : nil
                return Instruction(
                    id: step?.id ?? UUID().uuidString.lowercased(), stepNumber: index + 1, text: text,
                    ingredientRefs: step?.ingredientRefs ?? [], temperature: step?.temperature,
                    subInstructions: step?.subInstructions, simplifiedSteps: step?.simplifiedSteps, notes: step?.notes
                )
            }
        }
        return edited
    }

    func recipe(from original: ParsedRecipeDraft, sourceUrl: String?) -> Recipe {
        ImportRecipeDraft(draft: editedDraft(original)).recipe(sourceUrl: sourceUrl)
    }

    private static func lines(_ text: String) -> [String] {
        text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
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
        let existing = try repo.listCollectionSummaries(ownerId: owner, includeHousehold: false)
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
        guard let collection = try repo.fetchCollectionRecord(id: collectionId),
              !collection.deleted, collection.ownerId == model.currentOwnerId else {
            throw ImportSaveError.collectionNotWritable
        }
        try repo.saveRecipe(recipe, collectionId: collectionId)
        model.refreshOutboxCount()
    }

    static func destination(for item: ImportItem, batch: ImportBatch?, model: AppModel) -> String? {
        [item.assignedCollectionId, batch?.targetCollectionId].compactMap { $0 }.first { id in
            model.collectionSummaries.contains { $0.id == id && $0.ownerId == model.currentOwnerId }
        }
    }

    static func promote(
        _ item: ImportItem, index: Int, editor: ImportDraftEditorState? = nil,
        model: AppModel, collectionId: String
    ) throws -> String {
        let entry = item.recipeDrafts[index]
        var draft = entry
        if let editor { draft.draft = editor.editedDraft(entry.draft) }
        let target = model.collectionSummaries.first { $0.id == collectionId }
        let usesAssignment = item.assignedCollectionId == nil || item.assignedCollectionId == collectionId
        let assignedPage = usesAssignment ? item.assignedPageNumber.map { [$0] } : nil
        var assignedId: String?
        if usesAssignment, index == 0, item.createdRecipeIds.isEmpty, let id = item.assignedRecipeId,
           let existing = try model.repository?.fetchRecipeRecord(id: id),
           !existing.deleted, existing.collectionId == collectionId {
            assignedId = id
        }
        // A failed or ambiguous acknowledgement can be retried against the
        // same draft revision without creating a second local recipe.
        let fingerprint = "\(item.id)|\(item.updatedAt ?? "")|\(index)"
        let digest = Array(SHA256.hash(data: Data(fingerprint.utf8)).prefix(16))
        let stableId = UUID(uuid: (
            digest[0], digest[1], digest[2], digest[3], digest[4], digest[5], (digest[6] & 0x0f) | 0x80, digest[7],
            (digest[8] & 0x3f) | 0x80, digest[9], digest[10], digest[11], digest[12], digest[13], digest[14], digest[15]
        )).uuidString.lowercased()
        let recipe = draft.recipe(
            id: assignedId ?? stableId,
            bookTitle: target?.sourceType == SourceType.publishedBook.rawValue ? target?.title : nil,
            pageNumbers: assignedPage
        )
        try save(recipe, model: model, collectionId: collectionId)
        return recipe.id
    }

    /// Keep the OCR drafts available until the saved recipes have synced.
    static func syncBeforeReview(model: AppModel) async throws {
        let owner = model.currentOwnerId
        while model.isSyncing { try await Task.sleep(for: .milliseconds(200)) }
        guard model.canUseCloudImport, model.currentOwnerId == owner else { throw ImportSaveError.notSignedIn }
        await model.syncNow()
        guard model.currentOwnerId == owner else { throw ImportSaveError.notSignedIn }
        if let error = model.lastSyncError { throw ImportSaveError.syncFailed(error) }
    }

    /// Kick a background sync so a single-source import reaches Supabase.
    static func syncSoon(model: AppModel) {
        let owner = model.currentOwnerId
        Task {
            while model.isSyncing { try? await Task.sleep(for: .milliseconds(200)) }
            if model.currentOwnerId == owner, model.pendingOutboxCount > 0 { await model.syncNow() }
        }
    }
}

enum ImportSaveError: LocalizedError {
    case noLibrary
    case notSignedIn
    case collectionNotWritable
    case syncFailed(String)

    var errorDescription: String? {
        switch self {
        case .syncFailed(let details): "The recipe is saved on this device. Retry to sync it and finish review. \(details)"
        case .collectionNotWritable: "Choose a collection you own to save this recipe."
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

/// App Group shares are published atomically by the extension as share.json.
enum ImportSharedFiles {
    struct Share: Decodable {
        let kind: String
        let values: [String]
    }

    static var directory: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.app.cookyourbooks")?
            .appendingPathComponent("SharedImports", isDirectory: true).resolvingSymlinksInPath()
    }

    static func pending() -> [(folder: URL, share: Share)] {
        guard let root = directory, let children = try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles]
        ) else { return [] }
        var shares: [(URL, Share, Date)] = []
        let cutoff = Date().addingTimeInterval(-7 * 24 * 60 * 60)
        for child in children {
            guard child.standardizedFileURL.path == child.resolvingSymlinksInPath().path else { continue }
            let date = (try? child.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if date < cutoff {
                try? FileManager.default.removeItem(at: child)
                continue
            }
            guard UUID(uuidString: child.lastPathComponent) != nil,
                  let data = try? Data(contentsOf: child.appendingPathComponent("share.json")),
                  let share = try? JSONDecoder().decode(Share.self, from: data) else { continue }
            shares.append((child, share, date))
        }
        return shares.sorted { $0.2 < $1.2 }.map { ($0.0, $0.1) }
    }

    static func validatedFile(_ url: URL) -> URL? {
        guard url.isFileURL, let root = directory else { return nil }
        let resolved = url.resolvingSymlinksInPath().standardizedFileURL
        let immediate = resolved.deletingLastPathComponent()
        guard immediate.path == root.path ||
            (immediate.deletingLastPathComponent().path == root.path && UUID(uuidString: immediate.lastPathComponent) != nil),
            (try? resolved.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { return nil }
        return resolved
    }

    static func remove(_ urls: [URL]) {
        for url in urls.compactMap(validatedFile) {
            let parent = url.deletingLastPathComponent()
            if parent.path != directory?.path, UUID(uuidString: parent.lastPathComponent) != nil {
                try? FileManager.default.removeItem(at: parent)
            } else {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }
}


func importWebURL(_ text: String) -> URL? {
    let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard value.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
          let url = URL(string: value), let scheme = url.scheme?.lowercased(),
          ["http", "https"].contains(scheme), url.host?.isEmpty == false else { return nil }
    return url
}
