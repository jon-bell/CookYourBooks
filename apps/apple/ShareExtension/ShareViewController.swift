import UIKit
import UniformTypeIdentifiers

/// Native iOS Share Extension for CookYourBooks.
///
/// Accepts (in priority order) a PDF, one or more images, a web URL, or recipe
/// text. Files are copied into the `group.app.cookyourbooks` container and the
/// host app is opened with:
///
///     cookyourbooks://share?type=<mime>&url=<value>[&url=<value>…]
///
/// - `application/pdf` → one `url` (file URL in the app group)
/// - `image/jpeg`      → one `url` per image (multi-page scans)
/// - `text/plain`      → the shared link or text
///
/// `AppModel.handleDeepLink` turns that into a `SharePayload` and the Import
/// hub routes it to the PDF / scan / link / plain-text importer.
final class ShareViewController: UIViewController {
    static let appGroup = "group.app.cookyourbooks"
    static let maxImages = 10

    private var didComplete = false

    override func viewDidLoad() {
        super.viewDidLoad()

        let providers = (extensionContext?.inputItems as? [NSExtensionItem] ?? [])
            .flatMap { $0.attachments ?? [] }
        guard !providers.isEmpty else {
            complete()
            return
        }

        // Safety net: never leave the share sheet hanging if loading stalls.
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(15))
            self?.complete()
        }

        Task { @MainActor in
            guard let target = await resolveTarget(providers) else {
                complete()
                return
            }
            var comps = URLComponents()
            comps.scheme = "cookyourbooks"
            comps.host = "share"
            comps.queryItems = [URLQueryItem(name: "type", value: target.type)]
                + target.values.map { URLQueryItem(name: "url", value: $0) }
            if let deepLink = comps.url {
                openHostURL(deepLink)
            } else {
                complete()
            }
        }
    }

    // MARK: - Resolution

    private struct ShareTarget {
        let type: String
        let values: [String]
    }

    private func resolveTarget(_ providers: [NSItemProvider]) async -> ShareTarget? {
        // 1. A PDF wins (shared from Files / Safari "Print → Share").
        if let pdf = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.pdf.identifier) }),
           let path = await copyFile(pdf, type: .pdf, defaultExt: "pdf") {
            return ShareTarget(type: "application/pdf", values: [path])
        }

        // 2. Images — every one of them, for multi-page cookbook scans.
        let imageProviders = providers
            .filter { $0.hasItemConformingToTypeIdentifier(UTType.image.identifier) }
            .prefix(Self.maxImages)
        if !imageProviders.isEmpty {
            var paths: [String] = []
            for provider in imageProviders {
                if let path = await copyFile(provider, type: .image, defaultExt: "jpg") {
                    paths.append(path)
                }
            }
            if !paths.isEmpty {
                return ShareTarget(type: "image/jpeg", values: paths)
            }
        }

        // 3. A web URL (Safari, YouTube, TikTok, Instagram…).
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
            if let url = await loadURL(provider), !url.isFileURL {
                return ShareTarget(type: "text/plain", values: [url.absoluteString])
            }
        }

        // 4. Plain text (may itself contain a link; the app decides).
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
            if let text = await loadText(provider), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return ShareTarget(type: "text/plain", values: [text])
            }
        }
        return nil
    }

    // MARK: - Loading (completion-handler APIs: only Sendable values cross queues)

    private func copyFile(_ provider: NSItemProvider, type: UTType, defaultExt: String) async -> String? {
        guard let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: Self.appGroup) else {
            return nil
        }
        let dir = container.appendingPathComponent("SharedImports", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let fromFile: String? = await withCheckedContinuation { cont in
            _ = provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, _ in
                guard let url else {
                    cont.resume(returning: nil)
                    return
                }
                // The temp file only lives for the duration of this callback: copy now.
                let ext = url.pathExtension.isEmpty ? defaultExt : url.pathExtension.lowercased()
                let dest = dir.appendingPathComponent("\(UUID().uuidString).\(ext)")
                do {
                    try FileManager.default.copyItem(at: url, to: dest)
                    cont.resume(returning: dest.absoluteString)
                } catch {
                    cont.resume(returning: nil)
                }
            }
        }
        if let fromFile { return fromFile }

        // In-memory items (e.g. a screenshot) may only offer a data representation.
        return await withCheckedContinuation { cont in
            _ = provider.loadDataRepresentation(forTypeIdentifier: type.identifier) { data, _ in
                guard let data, !data.isEmpty else {
                    cont.resume(returning: nil)
                    return
                }
                let dest = dir.appendingPathComponent("\(UUID().uuidString).\(defaultExt)")
                do {
                    try data.write(to: dest, options: .atomic)
                    cont.resume(returning: dest.absoluteString)
                } catch {
                    cont.resume(returning: nil)
                }
            }
        }
    }

    private func loadURL(_ provider: NSItemProvider) async -> URL? {
        guard provider.canLoadObject(ofClass: URL.self) else { return nil }
        return await withCheckedContinuation { cont in
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                cont.resume(returning: url)
            }
        }
    }

    private func loadText(_ provider: NSItemProvider) async -> String? {
        guard provider.canLoadObject(ofClass: String.self) else { return nil }
        return await withCheckedContinuation { cont in
            _ = provider.loadObject(ofClass: String.self) { text, _ in
                cont.resume(returning: text)
            }
        }
    }

    // MARK: - Hand-off

    private func openHostURL(_ url: URL) {
        var responder: UIResponder? = self
        while let current = responder {
            if let app = current as? UIApplication {
                app.open(url, options: [:]) { [weak self] _ in
                    self?.complete()
                }
                return
            }
            responder = current.next
        }
        complete()
    }

    private func complete() {
        guard !didComplete else { return }
        didComplete = true
        extensionContext?.completeRequest(returningItems: [], completionHandler: nil)
    }
}
