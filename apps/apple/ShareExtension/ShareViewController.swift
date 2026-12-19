import ImageIO
import UIKit
import UniformTypeIdentifiers

/// Stages a share in the App Group (`SharedImports/<uuid>/share.json` + files),
/// then hands off to the main app via `cookyourbooks://share?...` so it opens
/// straight into the import flow (Capacitor Share Extension parity). The
/// manifest stays behind as the fallback: if the app can't be opened, the
/// Import tab consumes it the next time the user opens CookYourBooks.
final class ShareViewController: UIViewController {
    private static let appGroup = "group.app.cookyourbooks"
    private nonisolated static let fileLimit = 64 * 1024 * 1024
    private nonisolated static let textLimit = 1024 * 1024
    private static let maxImages = 10

    private var finished = false
    private var timeout: Task<Void, Never>?
    private var shareDirectory: URL?
    private var preparation: Task<Void, Never>?

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        let label = UILabel()
        label.text = "Preparing import…"
        label.textAlignment = .center
        label.numberOfLines = 0
        label.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: view.layoutMarginsGuide.leadingAnchor),
            label.trailingAnchor.constraint(equalTo: view.layoutMarginsGuide.trailingAnchor),
            label.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        ])

        let items = extensionContext?.inputItems as? [NSExtensionItem] ?? []
        let providers = items.flatMap { $0.attachments ?? [] }
        let inlineText = items.compactMap { $0.attributedContentText?.string }
            .first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.utf8.count <= Self.textLimit }
        guard !providers.isEmpty || inlineText != nil,
              let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: Self.appGroup) else {
            showResult("No supported items were shared.", success: false)
            return
        }
        let directory = container.appendingPathComponent("SharedImports", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            showResult("The shared import folder could not be opened.", success: false)
            return
        }
        shareDirectory = directory

        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
            self?.showResult("Preparing the share took too long. Try sharing the file again.", success: false)
        }

        preparation = Task { [weak self] in
            let target = await Self.resolveTarget(providers, in: directory)
                ?? inlineText.map { ShareTarget(kind: "text", values: [$0]) }
            guard let target, let self, !self.finished else {
                self?.showResult("The shared items could not be read, or exceed the import limits.", success: false)
                return
            }
            do {
                try JSONEncoder().encode(target).write(to: directory.appendingPathComponent("share.json"), options: .atomic)
            } catch {
                self.showResult("The share could not be saved.", success: false)
                return
            }
            if await self.handOff(target, directory: directory), !self.finished {
                self.finishAfterHandOff()
            } else {
                self.showResult("Ready to import. Open CookYourBooks and tap Import.", success: true)
            }
        }
    }

    private struct ShareTarget: Encodable {
        let kind: String
        let values: [String]
    }

    private static func resolveTarget(_ providers: [NSItemProvider], in directory: URL) async -> ShareTarget? {
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.pdf.identifier) {
            if let name = await stageFile(provider, type: .pdf, in: directory) {
                return ShareTarget(kind: "pdf", values: [name])
            }
        }

        let images = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.image.identifier) }
        if !images.isEmpty {
            guard images.count <= maxImages else { return nil }
            var names: [String] = []
            for provider in images {
                guard let name = await stageFile(provider, type: .image, in: directory) else { return nil }
                names.append(name)
            }
            return ShareTarget(kind: "images", values: names)
        }

        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
            guard !Task.isCancelled,
                  let value = await loadText(provider, type: .url), let url = URL(string: value) else { continue }
            if url.isFileURL, let type = UTType(filenameExtension: url.pathExtension) {
                let isPDF = type.conforms(to: .pdf)
                if isPDF || type.conforms(to: .image) {
                    let name = isPDF ? pdfFilename(url.lastPathComponent) : UUID().uuidString + ".jpg"
                    let destination = directory.appendingPathComponent(name)
                    let staged = await Task.detached {
                        stageURL(url, to: destination, isPDF: isPDF)
                    }.value
                    if staged { return ShareTarget(kind: isPDF ? "pdf" : "images", values: [name]) }
                }
            } else if let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme), url.host != nil {
                return ShareTarget(kind: "link", values: [url.absoluteString])
            }
        }

        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
            if let text = await loadText(provider, type: .plainText), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return ShareTarget(kind: "text", values: [text])
            }
        }
        return nil
    }

    private static func stageFile(_ provider: NSItemProvider, type: UTType, in directory: URL) async -> String? {
        guard !Task.isCancelled else { return nil }
        let format = provider.registeredTypeIdentifiers.compactMap { UTType($0) }
            .first { $0.conforms(to: type) } ?? type
        let isPDF = type == .pdf
        let name = isPDF ? pdfFilename(provider.suggestedName) : UUID().uuidString + ".jpg"
        let destination = directory.appendingPathComponent(name)
        let fromFile = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            _ = provider.loadFileRepresentation(for: format, openInPlace: true) { @Sendable url, _, _ in
                continuation.resume(returning: url.map { stageURL($0, to: destination, isPDF: isPDF) } ?? false)
            }
        }
        if fromFile { return name }
        guard !Task.isCancelled else { return nil }

        let fromData = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            _ = provider.loadDataRepresentation(for: format) { @Sendable data, _ in
                let saved = autoreleasepool {
                    guard let data, !data.isEmpty, data.count <= 24 * 1024 * 1024 else { return false }
                    if isPDF { return (try? data.write(to: destination, options: .atomic)) != nil }
                    guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return false }
                    return stageImage(source, to: destination)
                }
                continuation.resume(returning: saved)
            }
        }
        if fromData { return name }
        guard !isPDF, !Task.isCancelled, provider.canLoadObject(ofClass: UIImage.self) else { return nil }

        let fromImage = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            _ = provider.loadObject(ofClass: UIImage.self as any NSItemProviderReading.Type) { @Sendable object, _ in
                let saved = autoreleasepool {
                    guard let image = object as? UIImage, image.size.width > 0, image.size.height > 0,
                          image.size.width * image.size.height * image.scale * image.scale <= 12_000_000 else { return false }
                    let scale = min(1, 1_800 / max(image.size.width, image.size.height))
                    let size = CGSize(width: max(1, image.size.width * scale), height: max(1, image.size.height * scale))
                    let format = UIGraphicsImageRendererFormat()
                    format.scale = 1
                    format.opaque = true
                    let jpeg = UIGraphicsImageRenderer(size: size, format: format).jpegData(withCompressionQuality: 0.88) { context in
                        let rect = CGRect(origin: .zero, size: size)
                        context.cgContext.setFillColor(CGColor(gray: 1, alpha: 1))
                        context.cgContext.fill(rect)
                        image.draw(in: rect)
                    }
                    return (try? jpeg.write(to: destination, options: .atomic)) != nil
                }
                continuation.resume(returning: saved)
            }
        }
        return fromImage ? name : nil
    }

    private static func pdfFilename(_ name: String?) -> String {
        let component = (name ?? "") as NSString
        let last = component.lastPathComponent
        let stem = ((last as NSString).pathExtension.lowercased() == "pdf" ? (last as NSString).deletingPathExtension : last)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (stem.isEmpty ? "Shared Recipe" : String(stem.prefix(55))) + ".pdf"
    }

    private nonisolated static func stageURL(_ url: URL, to destination: URL, isPDF: Bool) -> Bool {
        guard url.isFileURL else { return false }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, let size = values.fileSize, size > 0, size <= fileLimit else { return false }
        if isPDF { return (try? FileManager.default.copyItem(at: url, to: destination)) != nil }
        return autoreleasepool {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return false }
            return stageImage(source, to: destination)
        }
    }

    private nonisolated static func stageImage(_ source: CGImageSource, to destination: URL) -> Bool {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: 1_800,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let output = CGImageDestinationCreateWithURL(destination as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
        else { return false }
        let properties: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.88,
                                          kCGImageDestinationBackgroundColor: CGColor(gray: 1, alpha: 1)]
        CGImageDestinationAddImage(output, image, properties as CFDictionary)
        if CGImageDestinationFinalize(output) { return true }
        try? FileManager.default.removeItem(at: destination)
        return false
    }

    private static func loadText(_ provider: NSItemProvider, type: UTType) async -> String? {
        if type == .url, provider.canLoadObject(ofClass: URL.self) {
            let url: URL? = await withCheckedContinuation { continuation in
                _ = provider.loadObject(ofClass: URL.self) { @Sendable url, _ in continuation.resume(returning: url) }
            }
            if let url, url.absoluteString.utf8.count <= textLimit { return url.absoluteString }
        }
        if provider.canLoadObject(ofClass: String.self) {
            let text: String? = await withCheckedContinuation { continuation in
                _ = provider.loadObject(ofClass: String.self) { @Sendable text, _ in continuation.resume(returning: text) }
            }
            if let text, text.utf8.count <= textLimit { return text }
        }
        guard !Task.isCancelled else { return nil }
        let format = provider.registeredTypeIdentifiers.compactMap { UTType($0) }
            .first { $0.conforms(to: type) } ?? type
        return await withCheckedContinuation { continuation in
            _ = provider.loadDataRepresentation(for: format) { @Sendable data, _ in
                guard let data, data.count <= textLimit else {
                    continuation.resume(returning: nil)
                    return
                }
                let encoding: String.Encoding = format == .utf16PlainText || format == .utf16ExternalPlainText ? .utf16 : .utf8
                continuation.resume(returning: String(data: data, encoding: encoding))
            }
        }
    }

    // MARK: Auto-handoff

    /// Longest link/text value sent inline in the deep link; longer text stays
    /// manifest-only (the Import tab picks it up when the app is opened).
    private static let maxInlineValue = 16 * 1024

    /// Open the main app on `cookyourbooks://share?title=&type=&url=…` — the
    /// shape `AppModel.handleDeepLink` (and the Capacitor extension) use. File
    /// shares are hard-linked next to the manifest folder (directly under
    /// `SharedImports/`, where the app's deep-link validator accepts them).
    /// On success the manifest folder is removed so the share is routed once;
    /// on failure the links are removed and the manifest remains as fallback.
    private func handOff(_ target: ShareTarget, directory: URL) async -> Bool {
        let root = directory.deletingLastPathComponent()
        let fm = FileManager.default
        var values: [String] = []
        var linked: [URL] = []
        let mimeType: String
        switch target.kind {
        case "link", "text":
            guard let value = target.values.first, value.utf8.count <= Self.maxInlineValue else { return false }
            mimeType = "text/plain"
            values = [value]
        case "pdf", "images":
            mimeType = target.kind == "pdf" ? "application/pdf" : "image/jpeg"
            for name in target.values {
                let source = directory.appendingPathComponent(name)
                var destination = root.appendingPathComponent(name)
                if fm.fileExists(atPath: destination.path) {
                    let ext = (name as NSString).pathExtension
                    let stem = (name as NSString).deletingPathExtension
                    let suffix = UUID().uuidString.prefix(8).lowercased()
                    destination = root.appendingPathComponent("\(stem)-\(suffix)" + (ext.isEmpty ? "" : ".\(ext)"))
                }
                do {
                    do { try fm.linkItem(at: source, to: destination) } catch { try fm.copyItem(at: source, to: destination) }
                } catch {
                    linked.forEach { try? fm.removeItem(at: $0) }
                    return false
                }
                linked.append(destination)
                values.append(destination.absoluteString)
            }
        default:
            return false
        }
        guard let url = Self.deepLink(type: mimeType, values: values) else {
            linked.forEach { try? fm.removeItem(at: $0) }
            return false
        }
        let opened = await openHostApp(url)
        if opened {
            try? fm.removeItem(at: directory)
        } else {
            linked.forEach { try? fm.removeItem(at: $0) }
        }
        return opened
    }

    /// Pre-encode each value (so `&`/`=` inside a shared URL can't split the
    /// query) and set `percentEncodedQueryItems` so nothing is double-encoded
    /// — the fix the Capacitor extension landed for Sentry CYB-CAPACITOR-D.
    static func deepLink(type: String, values: [String]) -> URL? {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'()")
        func enc(_ s: String) -> String { s.addingPercentEncoding(withAllowedCharacters: allowed) ?? "" }
        var components = URLComponents()
        components.scheme = "cookyourbooks"
        components.host = "share"
        components.percentEncodedQueryItems = [
            URLQueryItem(name: "title", value: ""),
            URLQueryItem(name: "type", value: enc(type)),
        ] + values.map { URLQueryItem(name: "url", value: enc($0)) }
        return components.url
    }

    /// Walk the responder chain to the host `UIApplication` and call
    /// `openURL:options:completionHandler:` dynamically (the static API is
    /// marked unavailable in app extensions). Resolves `false` when no
    /// application is reachable or the open is refused.
    private func openHostApp(_ url: URL) async -> Bool {
        var responder: UIResponder? = self
        while let current = responder, !(current is UIApplication) { responder = current.next }
        guard let application = responder as? UIApplication else { return false }
        let selector = NSSelectorFromString("openURL:options:completionHandler:")
        guard application.responds(to: selector) else { return false }
        typealias OpenURL = @convention(c) (AnyObject, Selector, NSURL, NSDictionary, @escaping @convention(block) (Bool) -> Void) -> Void
        let open = unsafeBitCast(application.method(for: selector), to: OpenURL.self)
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            open(application, selector, url as NSURL, NSDictionary(), { ok in continuation.resume(returning: ok) })
        }
    }

    /// The main app is opening — dismiss the sheet without an alert.
    private func finishAfterHandOff() {
        guard !finished else { return }
        finished = true
        timeout?.cancel()
        extensionContext?.completeRequest(returningItems: [], completionHandler: nil)
    }

    private func showResult(_ message: String, success: Bool) {
        guard !finished else { return }
        finished = true
        timeout?.cancel()
        if !success {
            preparation?.cancel()
            if let shareDirectory { try? FileManager.default.removeItem(at: shareDirectory) }
        }

        let alert = UIAlertController(title: success ? "Saved to CookYourBooks" : "Couldn’t Save Share",
                                      message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Done", style: .default) { [weak self] _ in
            self?.extensionContext?.completeRequest(returningItems: [], completionHandler: nil)
        })
        // viewDidLoad can finish before the extension's view is on screen.
        if view.window != nil { present(alert, animated: true) }
        else { pendingAlert = alert }
    }

    private var pendingAlert: UIAlertController?

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if let alert = pendingAlert {
            pendingAlert = nil
            present(alert, animated: true)
        }
    }
}
