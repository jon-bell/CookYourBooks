import CookYourBooksData
import CookYourBooksSync
import Foundation
import ImageIO
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// Downscaled JPEG pair ready for the `covers` bucket (mirrors web
/// `prepareCoverImage`: 1280px long edge + 640px thumbnail). Uses ImageIO so
/// the same code runs on iOS and macOS without UIKit/AppKit.
struct PreparedCover: Sendable, Equatable {
    let full: Data
    let thumbnail: Data?

    static let maxEdge = 1280
    static let thumbMaxEdge = 640
    static let quality = 0.82

    static func prepare(from raw: Data) -> PreparedCover? {
        guard let full = jpeg(from: raw, maxEdge: maxEdge) else { return nil }
        return PreparedCover(full: full, thumbnail: jpeg(from: raw, maxEdge: thumbMaxEdge))
    }

    private static func jpeg(from raw: Data, maxEdge: Int) -> Data? {
        guard let source = CGImageSourceCreateWithData(raw as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            // Bakes EXIF orientation in, like `imageOrientation: 'from-image'` on the web.
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxEdge,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }
}

/// Cover thumbnail + PhotosPicker. Shows the staged image if one was picked,
/// otherwise the existing remote cover (if any).
struct CoverImagePickerRow: View {
    @Environment(AppModel.self) private var model
    let existingPath: String?
    @Binding var staged: PreparedCover?
    @Binding var removeExisting: Bool
    @Binding var isLoading: Bool

    @State private var item: PhotosPickerItem?
    @State private var errorMessage: String?

    private var canUpload: Bool { !(model.session?.accessToken.isEmpty ?? true) }

    var body: some View {
        HStack(spacing: 12) {
            preview
                .frame(width: 64, height: 86)
                .background(.orange.opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: 8))

            VStack(alignment: .leading, spacing: 6) {
                PhotosPicker(selection: $item, matching: .images) {
                    Label(hasCover ? "Replace Cover" : "Choose Cover Photo", systemImage: "photo")
                }
                .disabled(!canUpload || isLoading)

                if hasCover {
                    Button("Remove Cover", role: .destructive) {
                        staged = nil
                        item = nil
                        removeExisting = true
                        errorMessage = nil
                    }
                    .font(.caption)
                }
                if !canUpload {
                    Text("Sign in to upload cover photos.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let errorMessage {
                    Text(errorMessage).font(.caption).foregroundStyle(.red)
                }
            }
            if isLoading { ProgressView().controlSize(.small) }
        }
        .task(id: item) {
            guard let item else {
                isLoading = false
                return
            }
            await load(item)
        }
        .onDisappear { isLoading = false }
    }

    private var hasCover: Bool {
        staged != nil || (!removeExisting && !(existingPath ?? "").isEmpty)
    }

    @ViewBuilder
    private var preview: some View {
        if let staged, let image = Self.image(from: staged.thumbnail ?? staged.full) {
            image.resizable().scaledToFill()
        } else if !removeExisting, let path = existingPath, !path.isEmpty {
            RemoteCoverImage(path: path, width: 200) {
                Image(systemName: "photo").foregroundStyle(.orange)
            }
        } else {
            Image(systemName: "photo")
                .font(.title2)
                .foregroundStyle(.orange.opacity(0.6))
        }
    }

    private func load(_ pickerItem: PhotosPickerItem) async {
        isLoading = true
        errorMessage = nil
        defer { if item == pickerItem { isLoading = false } }
        do {
            let data = try await pickerItem.loadTransferable(type: Data.self)
            guard !Task.isCancelled, item == pickerItem else { return }
            guard let data else {
                errorMessage = "Couldn't read that image."
                return
            }
            let prepared = await Task.detached(priority: .userInitiated) {
                PreparedCover.prepare(from: data)
            }.value
            guard !Task.isCancelled, item == pickerItem else { return }
            guard let prepared else {
                errorMessage = "That image format isn't supported."
                return
            }
            staged = prepared
            removeExisting = false
        } catch {
            if !Task.isCancelled, item == pickerItem { errorMessage = error.localizedDescription }
        }
    }

    static func image(from data: Data) -> Image? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let cg = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { return nil }
        return Image(decorative: cg, scale: 1)
    }
}

extension AppModel {
    /// Resolves the cover path to persist after an edit: uploads a staged image
    /// (returning its content-addressed path), clears on removal, otherwise
    /// keeps the existing path.
    func resolveCoverPath(
        ownerId: String,
        entityId: String,
        existing: String?,
        staged: PreparedCover?,
        removeExisting: Bool
    ) async throws -> String? {
        if let staged {
            return try await supabaseClient.uploadCoverImage(
                ownerId: ownerId,
                entityId: entityId,
                jpegData: staged.full,
                thumbnailJpegData: staged.thumbnail
            )
        }
        return removeExisting ? nil : existing
    }
}

/// A remote `covers` object, served through `ImageCache` (memory + disk) so
/// covers render without flashing and stay available offline. Tries the
/// resized render-transform URL first and falls back to the public object
/// when image transforms are unavailable.
struct RemoteCoverImage<Placeholder: View>: View {
    @Environment(AppModel.self) private var model
    let path: String
    let width: Int
    @ViewBuilder let placeholder: () -> Placeholder

    var body: some View {
        let config = model.supabaseClient.config
        CachedAsyncImage(
            urls: [
                config.coverImageURL(path: path, width: width),
                config.url.appendingPathComponent("storage/v1/object/public/covers/\(path)"),
            ],
            // The fallback object can be full size; decode no larger than ~2× the slot.
            maxPixelSize: max(width, 160) * 2
        ) { image in
            image.resizable().scaledToFill()
        } placeholder: {
            placeholder()
        }
    }
}

// MARK: - AI cover generation

/// What an AI cover action queued, phrased like the web `GenerateCoversButton`
/// / `CollectionCoverDialog` status lines.
enum CoverGenerationOutcome: Equatable {
    case recipeCoversQueued(Int)
    case collectionCoverQueued

    var message: String {
        switch self {
        case .recipeCoversQueued(let n) where n > 0:
            "Queued \(n) cover\(n == 1 ? "" : "s") — they'll appear as the worker finishes."
        case .recipeCoversQueued:
            "No recipes needed a cover job."
        case .collectionCoverQueued:
            "Cover queued — it'll appear here once the worker finishes (usually under a minute)."
        }
    }
}

extension AppModel {
    var isOnlineSession: Bool { session?.accessToken.isEmpty == false }

    /// Gemini covers for the imported recipes in a collection that have **no
    /// cover yet**. The server's `cover_jobs_enqueue('collection', …)` scope
    /// selects every recipe with content — including ones that already have a
    /// photo, which the worker then deletes and replaces — so this enqueues
    /// per-recipe jobs only for the cover-less, non-placeholder cards, with
    /// bounded concurrency, and kicks the worker once at the end.
    func generateMissingRecipeCovers(cards: [RecipeCard]) async throws -> CoverGenerationOutcome {
        let missing = Self.recipesMissingCovers(cards)
        guard !missing.isEmpty else { return .recipeCoversQueued(0) }
        let client = supabaseClient
        let queued = try await Self.enqueueMissingCovers(client: client, ids: missing)
        if queued > 0 { try await client.kickCoverWorker() }
        return .recipeCoversQueued(queued)
    }

    private nonisolated static func enqueueMissingCovers(
        client: SupabaseClient, ids: [String], maxConcurrent: Int = 4
    ) async throws -> Int {
        var queued = 0
        var start = 0
        while start < ids.count {
            try Task.checkCancellation()
            let batch = Array(ids[start..<min(start + maxConcurrent, ids.count)])
            queued += try await withThrowingTaskGroup(of: Int.self) { group in
                for id in batch {
                    group.addTask { try await client.enqueueCoverJobs(scope: .recipe, targetId: id) }
                }
                var sum = 0
                for try await count in group { sum += count }
                return sum
            }
            start += maxConcurrent
        }
        return queued
    }

    /// Ids of cards that are real recipes (not placeholders) with no cover.
    nonisolated static func recipesMissingCovers(_ cards: [RecipeCard]) -> [String] {
        var seen = Set<String>()
        return cards.compactMap { card in
            guard card.hasContent,
                  (card.coverImagePath ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  seen.insert(card.id).inserted
            else { return nil }
            return card.id
        }
    }

    /// Gemini covers for the whole library (`cover_jobs_enqueue('library')`).
    func generateLibraryRecipeCovers() async throws -> CoverGenerationOutcome {
        .recipeCoversQueued(try await supabaseClient.generateCovers(scope: .library))
    }

    /// One AI cookbook cover from the collection title + table of contents
    /// (`collection_cover_enqueue`). Any pending local edits to the collection
    /// are pushed first so the worker sees the current title.
    func generateCollectionCover(collectionId: String) async throws -> CoverGenerationOutcome {
        guard let repo = repository else { throw CollectionCoverError.workspaceChanged }
        let ownerId = currentOwnerId
        if try repo.hasPendingCollectionWrite(id: collectionId) {
            try await waitForCurrentSync()
            try Task.checkCancellation()
            await syncNow()
            try Task.checkCancellation()
            // The account may have switched while we waited; never enqueue
            // against a different workspace.
            guard let current = repository, current === repo, currentOwnerId == ownerId else {
                throw CollectionCoverError.workspaceChanged
            }
            // `syncNow()` reports push failures via model state, so check the
            // outbox directly: if the edit is still queued the server would
            // render an outdated title (or a collection it has never seen).
            if try current.hasPendingCollectionWrite(id: collectionId) {
                throw CollectionCoverError.pendingWrite
            }
        }
        try await supabaseClient.enqueueCollectionCover(collectionId: collectionId)
        return .collectionCoverQueued
    }

    /// Polls `recipe_cover_jobs` while covers are in flight and pulls whenever
    /// one finishes, so generated covers stream in without a manual refresh.
    /// Stops when nothing is in flight, after ~10 minutes, or on cancellation.
    func followCoverJobs(pollEvery interval: Duration = .seconds(10), maxPolls: Int = 60) async {
        var lastDone: Int?
        for _ in 0..<maxPolls {
            try? await Task.sleep(for: interval)
            guard !Task.isCancelled, isOnlineSession,
                  let progress = try? await supabaseClient.fetchCoverJobProgress() else { return }
            let finishedSomething = lastDone.map { progress.done + progress.failed > $0 } ?? false
            lastDone = progress.done + progress.failed
            if finishedSomething || progress.inFlight == 0 {
                do { try await waitForCurrentSync() } catch { return }
                guard !Task.isCancelled, isOnlineSession else { return }
                await syncNow()
                guard !Task.isCancelled else { return }
            }
            if progress.inFlight == 0 { return }
        }
    }
}

/// Why a collection cover couldn't be queued (both retryable).
enum CollectionCoverError: LocalizedError, Equatable {
    case pendingWrite
    case workspaceChanged

    var errorDescription: String? {
        switch self {
        case .pendingWrite:
            "This collection's latest changes haven't synced yet. Check your connection and try again once sync finishes."
        case .workspaceChanged:
            "Your account changed while preparing the cover. Please try again."
        }
    }
}
