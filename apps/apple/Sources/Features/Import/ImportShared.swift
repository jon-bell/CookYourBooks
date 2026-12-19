import CookYourBooksData
import CookYourBooksDomain
import CookYourBooksSync
import CoreGraphics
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

    func rotated(by quarterTurns: Int) -> ImportPreparedPage? {
        guard let rotated = ImportImageProcessor.rotate(jpegData: fullJpeg, quarterTurns: quarterTurns) else { return nil }
        return ImportPreparedPage(
            id: id,
            fullJpeg: rotated.fullJpeg,
            thumbJpeg: rotated.thumbJpeg,
            joinsPrevious: joinsPrevious,
            kind: kind,
            sourcePdfPage: sourcePdfPage
        )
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

    /// Rotate JPEG bytes by `quarterTurns` × 90° clockwise (negative = CCW) and
    /// produce fresh full + thumbnail JPEGs. Pure CoreGraphics/ImageIO so it runs
    /// identically on iOS and macOS.
    static func rotate(jpegData data: Data, quarterTurns: Int) -> (fullJpeg: Data, thumbJpeg: Data)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let original = downscaled(source: source, targetWidth: pageWidth) else { return nil }
        let turns = ((quarterTurns % 4) + 4) % 4
        let rotatedImage: CGImage
        if turns == 0 {
            rotatedImage = original
        } else {
            let w = original.width
            let h = original.height
            let newW = (turns == 1 || turns == 3) ? h : w
            let newH = (turns == 1 || turns == 3) ? w : h
            guard let space = original.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB),
                  let ctx = CGContext(
                      data: nil,
                      width: newW,
                      height: newH,
                      bitsPerComponent: 8,
                      bytesPerRow: 0,
                      space: space,
                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
                  ) else { return nil }
            ctx.interpolationQuality = .high
            ctx.translateBy(x: CGFloat(newW) / 2, y: CGFloat(newH) / 2)
            let angle: CGFloat = switch turns {
            case 1: -.pi / 2   // 90° CW in bottom-left CGContext coordinates
            case 2: -.pi       // 180°
            default: .pi / 2   // 90° CCW
            }
            ctx.rotate(by: angle)
            ctx.draw(original, in: CGRect(x: -CGFloat(w) / 2, y: -CGFloat(h) / 2, width: CGFloat(w), height: CGFloat(h)))
            guard let out = ctx.makeImage() else { return nil }
            rotatedImage = out
        }
        guard let fullJpeg = jpegData(rotatedImage),
              let fullSource = CGImageSourceCreateWithData(fullJpeg as CFData, nil),
              let thumb = downscaled(source: fullSource, targetWidth: thumbWidth),
              let thumbJpeg = jpegData(thumb) else { return nil }
        return (fullJpeg, thumbJpeg)
    }
}

/// Adjustable thumbnail size for the page organizer (persisted per-device, matching web S/M/L).
enum ImportThumbSize: String, CaseIterable, Identifiable, Sendable {
    case sm, md, lg
    var id: String { rawValue }

    var label: String {
        switch self {
        case .sm: "S"
        case .md: "M"
        case .lg: "L"
        }
    }

    var width: CGFloat {
        switch self {
        case .sm: 84
        case .md: 112
        case .lg: 152
        }
    }

    var height: CGFloat { width * 4 / 3 }

    private static let defaultsKey = "cookyourbooks.import.thumbSize"

    static func load() -> ImportThumbSize {
        guard let raw = UserDefaults.standard.string(forKey: defaultsKey),
              let value = ImportThumbSize(rawValue: raw) else { return .md }
        return value
    }

    func save() {
        UserDefaults.standard.set(rawValue, forKey: Self.defaultsKey)
    }
}

/// Displays JPEG bytes without UIImage/NSImage.
struct ImportJPEGThumbnail: View {
    let data: Data
    var fits = false
    var body: some View {
        if let cg = ImportImageProcessor.cgImage(from: data) {
            Image(decorative: cg, scale: 1)
                .resizable()
                .aspectRatio(contentMode: fits ? .fit : .fill)
        } else {
            Color.secondary.opacity(0.2)
        }
    }
}

/// Pinch-to-zoom, drag-to-pan, double-tap-to-reset container for full-screen page inspection.
struct ImportZoomableContainer<Content: View>: View {
    let resetID: AnyHashable
    @ViewBuilder let content: () -> Content

    @State private var scale: CGFloat = 1
    @State private var lastScale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero

    private let minScale: CGFloat = 1
    private let maxScale: CGFloat = 6

    var body: some View {
        GeometryReader { geo in
            content()
                .frame(width: geo.size.width, height: geo.size.height)
                .scaleEffect(scale)
                .offset(offset)
                .contentShape(Rectangle())
                .gesture(magnificationGesture)
                .simultaneousGesture(scale > 1.01 ? dragGesture : nil)
                .onTapGesture(count: 2) {
                    withAnimation(.spring(duration: 0.25)) {
                        if scale > 1.05 {
                            resetTransform()
                        } else {
                            scale = 2.5
                            lastScale = 2.5
                        }
                    }
                }
        }
        .clipped()
        .onChange(of: resetID) { _, _ in resetTransform() }
    }

    private var magnificationGesture: some Gesture {
        MagnifyGesture()
            .onChanged { value in
                let proposed = lastScale * value.magnification
                scale = min(max(proposed, minScale), maxScale)
                if scale <= 1.01 { offset = .zero }
            }
            .onEnded { _ in
                if scale <= 1.05 {
                    withAnimation(.spring(duration: 0.2)) { resetTransform() }
                } else {
                    lastScale = scale
                }
            }
    }

    private var dragGesture: some Gesture {
        DragGesture()
            .onChanged { value in
                offset = CGSize(
                    width: lastOffset.width + value.translation.width,
                    height: lastOffset.height + value.translation.height
                )
            }
            .onEnded { _ in
                lastOffset = offset
            }
    }

    private func resetTransform() {
        scale = 1
        lastScale = 1
        offset = .zero
        lastOffset = .zero
    }
}

/// Signed-URL thumbnail for a page stored in the private `imports` bucket.
struct ImportStorageThumbnail: View {
    @Environment(AppModel.self) private var model
    let path: String?
    var fits = false
    var reloadToken: Int = 0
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
        .task(id: "\(path ?? "")#\(reloadToken)") {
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
        model: AppModel, collectionId: String, excluding: Set<String> = []
    ) throws -> String {
        try promoteDetailed(item, index: index, editor: editor, model: model, collectionId: collectionId, excluding: excluding).recipeId
    }

    /// Result of promoting one draft. `replaced` is the recipe that was
    /// overwritten in place (a ToC placeholder or planner binding), kept so an
    /// Undo can restore it instead of deleting it.
    struct PromoteOutcome {
        let recipeId: String
        let collectionId: String
        let replaced: Recipe?
    }

    /// Promote one OCR draft into `collectionId`. Resolution order for the
    /// recipe id: the item's planner binding → a ≥ 0.85 fuzzy title match
    /// against the cookbook's ToC *placeholders* (`TocMatcher.resolveTarget`
    /// with `placeholdersOnly`, so a placeholder fills in instead of
    /// duplicating — web `resolveTargetRecipe`) → a stable id derived from the
    /// draft revision. A fuzzy match never overwrites a recipe that has a
    /// body: the winner is re-read and must still be an undeleted placeholder
    /// in this cookbook, otherwise the draft lands as a new recipe.
    /// `excluding` keeps sibling drafts from the same pass (callers pass a
    /// batch-wide set) and earlier accepts from this page from folding
    /// together; it applies to every resolution path.
    static func promoteDetailed(
        _ item: ImportItem, index: Int, editor: ImportDraftEditorState? = nil,
        model: AppModel, collectionId: String, excluding: Set<String> = []
    ) throws -> PromoteOutcome {
        guard let repo = model.repository else { throw ImportSaveError.noLibrary }
        let entry = item.recipeDrafts[index]
        var draft = entry
        if let editor { draft.draft = editor.editedDraft(entry.draft) }
        let target = model.collectionSummaries.first { $0.id == collectionId }
        let usesAssignment = item.assignedCollectionId == nil || item.assignedCollectionId == collectionId
        let assignedPage = usesAssignment ? item.assignedPageNumber.map { [$0] } : nil
        var targetId: String?
        if usesAssignment, index == 0, item.createdRecipeIds.isEmpty, let id = item.assignedRecipeId,
           !excluding.contains(id),
           let existing = try repo.fetchRecipeRecord(id: id),
           !existing.deleted, existing.collectionId == collectionId {
            targetId = id
        }
        var placeholderPages: [Int]?
        if targetId == nil {
            // Only verified placeholders are eligible: a same-titled recipe
            // with content (or one accepted earlier from another page) must
            // never be silently replaced by a fuzzy match.
            let cards = try repo.listRecipeCards(collectionId: collectionId).filter { !$0.hasContent }
            let candidates = cards.map { TocMatchCandidate(id: $0.id, title: $0.title, hasContent: false) }
            let skip = excluding.union(item.createdRecipeIds)
            if let match = TocMatcher.resolveTarget(
                draftTitle: draft.draft.title, candidates: candidates, excluding: skip, placeholdersOnly: true
            ),
               let fresh = try repo.fetchRecipeRecord(id: match.id),
               !fresh.deleted, fresh.collectionId == collectionId, !fresh.hasContent {
                targetId = match.id
                placeholderPages = RecipeRecord.decodeIntArray(fresh.pageNumbers)
            }
        }
        // A failed or ambiguous acknowledgement can be retried against the
        // same draft revision without creating a second local recipe.
        let stableId = stableUUID("\(item.id)|\(item.updatedAt ?? "")|\(index)")
        let recipeId = targetId ?? stableId
        let replaced = targetId.flatMap { try? repo.fetchRecipe(id: $0) }.flatMap { $0.collectionId == collectionId ? $0.recipe : nil }
        // Keep the placeholder's page when neither the planner nor the OCR
        // read one, and its title when the draft has none (web `overwriteTitle`).
        let pages = assignedPage ?? (draft.draft.pageNumbers?.isEmpty == false ? nil : placeholderPages)
        if draft.draft.title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true, let replaced {
            draft.draft.title = replaced.title
        }
        let recipe = draft.recipe(
            id: recipeId,
            bookTitle: target?.sourceType == SourceType.publishedBook.rawValue ? target?.title : nil,
            pageNumbers: pages
        )
        try save(recipe, model: model, collectionId: collectionId)
        return PromoteOutcome(recipeId: recipe.id, collectionId: collectionId, replaced: replaced)
    }

    /// Deterministic RFC-4122-shaped UUID from a fingerprint (SHA-256 prefix),
    /// so a retried write lands on the same row instead of minting a twin.
    nonisolated static func stableUUID(_ fingerprint: String) -> String {
        let digest = Array(SHA256.hash(data: Data(fingerprint.utf8)).prefix(16))
        return UUID(uuid: (
            digest[0], digest[1], digest[2], digest[3], digest[4], digest[5], (digest[6] & 0x0f) | 0x80, digest[7],
            (digest[8] & 0x3f) | 0x80, digest[9], digest[10], digest[11], digest[12], digest[13], digest[14], digest[15]
        )).uuidString.lowercased()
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

extension SupabaseClient {
    /// `getEffectiveOcrConfig` with this device's "Fallback model" setting.
    /// An explicit "None" (`FallbackModelPrefs.resolved == nil`) is passed as
    /// `fallbackDisabled`, so it is never silently turned back into the
    /// GPT-5.4 default; an unset preference still resolves to the default.
    func effectiveOcrConfigWithDeviceFallback() async throws -> OcrBatchConfig? {
        let stored = FallbackModelPrefs.loadStored()
        return try await getEffectiveOcrConfig(
            fallback: stored?.resolved,
            fallbackDisabled: stored?.isExplicitlyDisabled == true
        )
    }
}
