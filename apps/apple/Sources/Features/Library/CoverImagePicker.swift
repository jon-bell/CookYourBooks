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

/// Falls back to the public object when image transforms are unavailable.
struct RemoteCoverImage<Placeholder: View>: View {
    @Environment(AppModel.self) private var model
    let path: String
    let width: Int
    @ViewBuilder let placeholder: () -> Placeholder

    var body: some View {
        let config = model.supabaseClient.config
        AsyncImage(url: config.coverImageURL(path: path, width: width)) { phase in
            switch phase {
            case .success(let image):
                image.resizable().scaledToFill()
            case .failure:
                AsyncImage(url: config.url.appendingPathComponent("storage/v1/object/public/covers/\(path)")) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    placeholder()
                }
            default:
                placeholder()
            }
        }
    }
}
