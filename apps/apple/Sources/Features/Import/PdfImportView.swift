import CookYourBooksDomain
import CookYourBooksSync
import CoreGraphics
import SwiftUI
import UniformTypeIdentifiers
#if canImport(PDFKit)
import PDFKit
#endif

/// Single-recipe import from a PDF (print-to-PDF of a web recipe, a shared
/// recipe card…) via the `pdf-import` Edge Function — parity with web
/// `ImportPdfPage`. Long cookbook PDFs can instead be sent to the bulk OCR
/// queue as individual pages.
struct PdfImportView: View {
    @Environment(AppModel.self) private var model

    @State private var pdfURL: URL?
    @State private var filename: String?
    @State private var rendered: PdfRenderResult?
    @State private var sourceUrlText = ""
    @State private var isRendering = false
    @State private var isExtracting = false
    @State private var showImporter = false
    @State private var errorMessage: String?
    @State private var result: PdfImportResult?
    @State private var editor: ImportDraftEditorState?
    @State private var collectionSelection = ImportCollectionChoice.automatic
    @State private var savedMessage: String?
    @State private var showBulk = false
    private let removeAfterUse: Bool

    /// `initialURL` is set when arriving from the Share Extension (a file in
    /// the app-group container, deleted once the import is saved).
    init(initialURL: URL? = nil) {
        _pdfURL = State(initialValue: initialURL)
        removeAfterUse = initialURL != nil
    }

    var body: some View {
        Form {
            Section {
                Button {
                    showImporter = true
                } label: {
                    Label(pdfURL == nil ? "Choose PDF…" : "Choose a Different PDF…", systemImage: "doc.richtext")
                }
                if let filename {
                    LabeledContent("File", value: filename)
                }
                if isRendering {
                    HStack { ProgressView().controlSize(.small); Text("Rendering pages…") }
                }
                if let rendered {
                    LabeledContent("Pages", value: "\(rendered.pages.count)\(rendered.truncated ? " (first \(PdfRenderer.maxPages))" : "")")
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(Array(rendered.pages.enumerated()), id: \.offset) { _, page in
                                ImportJPEGThumbnail(data: page.thumbJpeg)
                                    .frame(width: 60, height: 80)
                                    .clipShape(RoundedRectangle(cornerRadius: 4))
                                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(.secondary.opacity(0.3)))
                            }
                        }
                    }
                }
            } header: {
                Text("PDF")
            }

            if rendered != nil {
                Section {
                    TextField("Source URL (optional)", text: $sourceUrlText)
                        .autocorrectionDisabled()
                    #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                    #endif
                    Button(action: extract) {
                        HStack {
                            if isExtracting { ProgressView().controlSize(.small) }
                            Label(isExtracting ? "Extracting…" : "Extract Recipe", systemImage: "sparkles")
                        }
                    }
                    .disabled(isExtracting || !model.canUseCloudImport)
                    Button {
                        showBulk = true
                    } label: {
                        Label("Import as Cookbook Pages (Bulk OCR)", systemImage: "books.vertical")
                    }
                } header: {
                    Text("Extract")
                } footer: {
                    if !model.canUseCloudImport {
                        Text(ImportSaveError.notSignedIn.localizedDescription)
                    } else {
                        Text("All pages are read together as one recipe. For a cookbook with many recipes, use bulk OCR instead.")
                    }
                }
            }

            if let errorMessage {
                Section { Label(errorMessage, systemImage: "exclamationmark.triangle").foregroundStyle(.red) }
            }

            if let result, editor != nil {
                Section("Destination") {
                    ImportCollectionPicker(
                        selection: $collectionSelection,
                        allowAutomatic: true,
                        automaticLabel: "“\(result.platformTitle)” collection"
                    )
                    if let src = result.sourceUrl, let url = URL(string: src) {
                        Link(src, destination: url).font(.footnote).lineLimit(2)
                    }
                }
                ImportDraftEditorSections(
                    state: Binding(get: { editor! }, set: { editor = $0 }),
                    leftover: result.drafts.first?.leftover ?? []
                )
                Section {
                    Button(action: save) {
                        Label("Save to Library", systemImage: "tray.and.arrow.down")
                    }
                }
            }

            if let savedMessage {
                Section { Label(savedMessage, systemImage: "checkmark.circle").foregroundStyle(.green) }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Import PDF")
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.pdf]) { res in
            switch res {
            case .success(let url):
                pdfURL = url
            case .failure(let err):
                errorMessage = err.localizedDescription
            }
        }
        .navigationDestination(isPresented: $showBulk) {
            ScanPagesView(initialPages: rendered?.pages ?? [], sourceKind: .pdf, suggestedName: filename.map { ($0 as NSString).deletingPathExtension } ?? "")
        }
        .task(id: pdfURL) {
            guard let pdfURL else { return }
            await render(pdfURL)
        }
    }

    private func render(_ url: URL) async {
        isRendering = true
        errorMessage = nil
        result = nil
        editor = nil
        rendered = nil
        filename = url.lastPathComponent
        defer { isRendering = false }
        do {
            let data = try ImportSharedFiles.readData(at: url)
            let r = try await Task.detached(priority: .userInitiated) { try PdfRenderer.render(pdfData: data) }.value
            rendered = r
            if sourceUrlText.isEmpty, let found = r.sourceUrl { sourceUrlText = found }
        } catch {
            errorMessage = importErrorMessage(error)
        }
    }

    private func extract() {
        guard let rendered, !isExtracting else { return }
        isExtracting = true
        errorMessage = nil
        savedMessage = nil
        let src = sourceUrlText.trimmingCharacters(in: .whitespacesAndNewlines)
        let pages = rendered.pages.map { $0.fullJpeg.base64EncodedString() }
        Task {
            defer { isExtracting = false }
            do {
                let r = try await model.supabaseClient.importFromPdf(
                    pagesBase64: pages,
                    sourceUrl: src.lowercased().hasPrefix("http") ? src : nil,
                    filename: filename
                )
                guard let first = r.drafts.first else {
                    errorMessage = "No recipe found in that PDF."
                    return
                }
                result = r
                editor = ImportDraftEditorState(draft: first)
            } catch {
                errorMessage = importErrorMessage(error)
            }
        }
    }

    private func save() {
        guard let result, let editor, let draft = result.drafts.first else { return }
        do {
            let collectionId = try ImportSaver.resolveCollection(
                model: model, selection: collectionSelection,
                platformTitle: result.platformTitle, sourceUrl: result.sourceUrl
            )
            let recipe = editor.recipe(from: draft, sourceUrl: result.sourceUrl)
            try ImportSaver.save(recipe, model: model, collectionId: collectionId)
            ImportSaver.syncSoon(model: model)
            savedMessage = "Saved “\(recipe.title)”."
            if removeAfterUse, let pdfURL { ImportSharedFiles.remove([pdfURL]) }
            self.result = nil
            self.editor = nil
        } catch {
            errorMessage = importErrorMessage(error)
        }
    }
}

// MARK: - Rendering

struct PdfRenderResult: Sendable {
    let pages: [ImportPreparedPage]
    let sourceUrl: String?
    let truncated: Bool
}

enum PdfRenderError: LocalizedError {
    case unreadable
    case empty
    case unsupported

    var errorDescription: String? {
        switch self {
        case .unreadable: "That file couldn't be opened as a PDF."
        case .empty: "That PDF has no pages."
        case .unsupported: "PDF rendering isn't available on this platform."
        }
    }
}

enum PdfRenderer {
    /// `pdf-import` caps at 20 pages / 24 MB of base64.
    static let maxPages = 20
    static let maxTotalBase64Bytes = 22 * 1024 * 1024

    static func render(pdfData: Data) throws -> PdfRenderResult {
        #if canImport(PDFKit)
        guard let doc = PDFDocument(data: pdfData) else { throw PdfRenderError.unreadable }
        guard doc.pageCount > 0 else { throw PdfRenderError.empty }
        let count = min(doc.pageCount, maxPages)
        var images: [(CGImage, Int)] = []
        for i in 0..<count {
            guard let page = doc.page(at: i), let cg = cgImage(for: page, width: ImportImageProcessor.pageWidth) else { continue }
            images.append((cg, i + 1))
        }
        guard !images.isEmpty else { throw PdfRenderError.unreadable }

        // Encode; step quality down if the payload would exceed the function's cap.
        var pages: [ImportPreparedPage] = []
        for quality in [ImportImageProcessor.jpegQuality, 0.7, 0.55] {
            pages = images.compactMap { cg, pageNo in
                guard let full = ImportImageProcessor.jpegData(cg, quality: quality),
                      let src = CGImageSourceCreateWithData(full as CFData, nil),
                      let thumbCG = ImportImageProcessor.downscaled(source: src, targetWidth: ImportImageProcessor.thumbWidth),
                      let thumb = ImportImageProcessor.jpegData(thumbCG)
                else { return nil }
                return ImportPreparedPage(fullJpeg: full, thumbJpeg: thumb, sourcePdfPage: pageNo)
            }
            let b64 = pages.reduce(0) { $0 + ($1.fullJpeg.count * 4 + 2) / 3 }
            if b64 <= maxTotalBase64Bytes { break }
        }

        // Print-to-PDF stamps the source URL in the footer/header of the first or last page.
        var sourceUrl: String?
        for idx in Set([0, doc.pageCount - 1]).sorted() {
            guard let text = doc.page(at: idx)?.string else { continue }
            let lines = text.components(separatedBy: .newlines)
            if let found = PdfSourceURLExtractor.findSourceURL(pageLines: lines) {
                sourceUrl = found
                break
            }
        }
        return PdfRenderResult(pages: pages, sourceUrl: sourceUrl, truncated: doc.pageCount > maxPages)
        #else
        throw PdfRenderError.unsupported
        #endif
    }

    #if canImport(PDFKit)
    /// Rasterize a page into an sRGB bitmap `width` px wide (white background,
    /// page rotation applied) without UIKit/AppKit.
    static func cgImage(for page: PDFPage, width targetWidth: CGFloat) -> CGImage? {
        let box = page.bounds(for: .mediaBox)
        let rotated = page.rotation % 180 != 0
        let pageW = rotated ? box.height : box.width
        let pageH = rotated ? box.width : box.height
        guard pageW > 0, pageH > 0 else { return nil }
        let scale = targetWidth / pageW
        let w = Int((pageW * scale).rounded())
        let h = Int((pageH * scale).rounded())
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                  space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              )
        else { return nil }
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.interpolationQuality = .high
        ctx.scaleBy(x: scale, y: scale)
        page.transform(ctx, for: .mediaBox)
        page.draw(with: .mediaBox, to: ctx)
        return ctx.makeImage()
    }
    #endif
}
