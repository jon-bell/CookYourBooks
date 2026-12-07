import UIKit
import UniformTypeIdentifiers

/// Native iOS Share Extension for CookYourBooks.
/// Accepts web URLs, PDFs, images, and recipe text, copies shared files into
/// `group.app.cookyourbooks`, and opens the host app via `cookyourbooks://`.
final class ShareViewController: UIViewController {
    private var didComplete = false

    override func viewDidLoad() {
        super.viewDidLoad()

        guard let item = extensionContext?.inputItems.first as? NSExtensionItem,
              let attachments = item.attachments, !attachments.isEmpty
        else {
            complete()
            return
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self] in
            self?.complete()
        }

        Task {
            var sharedTarget: (type: String, value: String)?
            for attachment in attachments {
                if attachment.hasItemConformingToTypeIdentifier(UTType.pdf.identifier) {
                    if let url = await copyAttachment(attachment, type: .pdf, ext: "pdf") {
                        sharedTarget = ("application/pdf", url)
                        break
                    }
                } else if attachment.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
                    if let url = try? await attachment.loadItem(forTypeIdentifier: UTType.url.identifier) as? URL {
                        sharedTarget = ("text/plain", url.absoluteString)
                        break
                    }
                } else if attachment.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
                    if let text = try? await attachment.loadItem(forTypeIdentifier: UTType.plainText.identifier) as? String {
                        sharedTarget = ("text/plain", text)
                        break
                    }
                } else if attachment.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                    if let url = await copyAttachment(attachment, type: .image, ext: "jpg") {
                        sharedTarget = ("image/jpeg", url)
                        break
                    }
                }
            }

            guard let target = sharedTarget else {
                complete()
                return
            }

            var comps = URLComponents(string: "cookyourbooks://share")!
            comps.queryItems = [
                URLQueryItem(name: "type", value: target.type),
                URLQueryItem(name: "url", value: target.value),
            ]
            if let deepLink = comps.url {
                openHostURL(deepLink)
            } else {
                complete()
            }
        }
    }

    private func copyAttachment(_ attachment: NSItemProvider, type: UTType, ext: String) async -> String? {
        guard let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.app.cookyourbooks") else {
            return nil
        }
        guard let raw = try? await attachment.loadItem(forTypeIdentifier: type.identifier) else { return nil }
        let dest = container.appendingPathComponent("\(UUID().uuidString).\(ext)")
        if let fileURL = raw as? URL {
            try? FileManager.default.copyItem(at: fileURL, to: dest)
            return dest.absoluteString
        }
        if let data = raw as? Data {
            try? data.write(to: dest)
            return dest.absoluteString
        }
        if let image = raw as? UIImage, let data = image.jpegData(compressionQuality: 0.9) {
            try? data.write(to: dest)
            return dest.absoluteString
        }
        return nil
    }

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
