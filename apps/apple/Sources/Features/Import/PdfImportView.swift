import CookYourBooksDomain
import CookYourBooksSync
import CoreGraphics
import Foundation
import ImageIO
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
    @State private var firstBulkPage = 1
    @State private var lastBulkPage = 1
    @State private var bulkPages: [ImportPreparedPage] = []
    @State private var work: Task<Void, Never>?
    private let initialSharedURL: URL?

    /// `initialURL` is set when arriving from the Share Extension (a file in
    /// the app-group container, deleted once the import is saved).
    init(initialURL: URL? = nil) {
        _pdfURL = State(initialValue: initialURL)
        initialSharedURL = initialURL
    }

    var body: some View {
        Form {
            Section {
                Button {
                    showImporter = true
                } label: {
                    Label(pdfURL == nil ? "Choose PDF…" : "Choose a Different PDF…", systemImage: "doc.richtext")
                }
                .disabled(isExtracting || isRendering)
                if let filename {
                    LabeledContent("File", value: filename)
                }
                if isRendering {
                    HStack { ProgressView().controlSize(.small); Text("Rendering pages…") }
                }
                if let rendered {
                    LabeledContent("Pages", value: String(rendered.pageCount))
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

            if let rendered, !rendered.pages.isEmpty {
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

            if let rendered {
                Section("Cookbook Pages") {
                    if rendered.pageCount > PdfRenderer.maxPages {
                        Text("Single-recipe import accepts up to \(PdfRenderer.maxPages) pages. Choose a range for bulk OCR.")
                            .font(.footnote)
                    }
                    Stepper("First page: \(firstBulkPage)", value: $firstBulkPage, in: 1...rendered.pageCount)
                    Stepper("Last page: \(lastBulkPage)", value: $lastBulkPage, in: 1...rendered.pageCount)
                    Button("Prepare Pages for Bulk OCR", systemImage: "books.vertical") { prepareBulk() }
                        .disabled(isRendering || isExtracting || firstBulkPage > lastBulkPage ||
                                  lastBulkPage - firstBulkPage >= PdfRenderer.maxBulkPages)
                    Text("Choose up to \(PdfRenderer.maxBulkPages) consecutive pages.")
                        .font(.footnote)
                }
            }

            if let errorMessage {
                Section { Label(errorMessage, systemImage: "exclamationmark.triangle").foregroundStyle(.red) }
            }

            if let result, let currentEditor = editor {
                Section("Destination") {
                    ImportCollectionPicker(
                        selection: $collectionSelection,
                        allowAutomatic: true,
                        automaticLabel: "“\(result.platformTitle)” collection"
                    )
                    if let src = result.sourceUrl, let url = importWebURL(src) {
                        Link(src, destination: url).font(.footnote).lineLimit(2)
                    }
                }
                ImportDraftEditorSections(
                    state: Binding(get: { editor ?? currentEditor }, set: { editor = $0 }),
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
                if let shared = initialSharedURL, pdfURL == shared, url != shared { ImportSharedFiles.remove([shared]) }
                pdfURL = url
            case .failure(let err):
                errorMessage = err.localizedDescription
            }
        }
        .navigationDestination(isPresented: $showBulk) {
            ScanPagesView(initialPages: bulkPages, sourceKind: .pdf, suggestedName: filename.map { ($0 as NSString).deletingPathExtension } ?? "")
        }
        .task(id: pdfURL) {
            guard let pdfURL else { return }
            await render(pdfURL)
        }
        .onChange(of: showBulk) { _, shown in if !shown { bulkPages = [] } }
        .onDisappear { work?.cancel() }
    }

    private func render(_ url: URL) async {
        isRendering = true
        errorMessage = nil
        savedMessage = nil
        result = nil
        editor = nil
        rendered = nil
        sourceUrlText = ""
        filename = url.lastPathComponent
        defer { if pdfURL == url { isRendering = false } }
        do {
            let response = try await PdfRenderer.prepare(url: url)
            try Task.checkCancellation()
            guard pdfURL == url else { return }
            rendered = response
            sourceUrlText = response.sourceUrl ?? ""
            firstBulkPage = 1
            lastBulkPage = min(response.pageCount, PdfRenderer.maxBulkPages)
        } catch {
            if !Task.isCancelled, pdfURL == url { errorMessage = importErrorMessage(error) }
        }
    }

    private func prepareBulk() {
        guard let pdfURL, !isRendering, !isExtracting, firstBulkPage <= lastBulkPage else { return }
        let range = firstBulkPage...lastBulkPage
        errorMessage = nil
        isRendering = true
        work = Task {
            defer { isRendering = false }
            do {
                let response = try await PdfRenderer.prepare(url: pdfURL, range: range)
                try Task.checkCancellation()
                bulkPages = response.pages
                showBulk = true
            } catch {
                if !Task.isCancelled { errorMessage = importErrorMessage(error) }
            }
        }
    }

    private func extract() {
        guard let rendered, !rendered.pages.isEmpty, !isExtracting, model.canUseCloudImport else { return }
        let src = sourceUrlText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard src.isEmpty || importWebURL(src) != nil else {
            errorMessage = "Enter a valid website URL or leave the source empty."
            return
        }
        isExtracting = true
        errorMessage = nil
        savedMessage = nil
        result = nil
        editor = nil
        work = Task {
            defer { isExtracting = false }
            do {
                let images = rendered.pages
                let pages = await Task.detached { images.map { $0.fullJpeg.base64EncodedString() } }.value
                try Task.checkCancellation()
                let r = try await model.supabaseClient.importFromPdf(
                    pagesBase64: pages, sourceUrl: src.isEmpty ? nil : src, filename: filename
                )
                try Task.checkCancellation()
                guard let first = r.drafts.first else {
                    errorMessage = "No recipe found in that PDF."
                    return
                }
                collectionSelection = ImportCollectionChoice.automatic
                result = r
                editor = ImportDraftEditorState(draft: first)
            } catch {
                if !Task.isCancelled { errorMessage = importErrorMessage(error) }
            }
        }
    }

    private func save() {
        guard let result, let editor, var draft = result.recipeDrafts.first else { return }
        do {
            let collectionId = try ImportSaver.resolveCollection(
                model: model, selection: collectionSelection,
                platformTitle: result.platformTitle, sourceUrl: result.sourceUrl
            )
            draft.draft = editor.editedDraft(draft.draft)
            let recipe = draft.recipe(sourceUrl: result.sourceUrl)
            try ImportSaver.save(recipe, model: model, collectionId: collectionId)
            ImportSaver.syncSoon(model: model)
            savedMessage = "Saved “\(recipe.title)”."
            if let shared = initialSharedURL, pdfURL == shared {
                ImportSharedFiles.remove([shared])
                pdfURL = nil
                rendered = nil
                filename = nil
            }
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
    let pageCount: Int
}

enum PdfRenderError: LocalizedError {
    case unreadable
    case empty
    case blank
    case locked
    case tooLarge
    case unsupported
    case page(Int)

    var errorDescription: String? {
        switch self {
        case .unreadable: "That file couldn't be opened as a PDF."
        case .empty: "That PDF has no pages."
        case .blank: "The selected PDF pages are blank."
        case .locked: "Unlock the PDF before importing it."
        case .tooLarge: "The PDF exceeds the import size limit. Try a smaller file or page range."
        case .unsupported: "PDF rendering isn't available on this platform."
        case .page(let number): "PDF page \(number) couldn't be rendered."
        }
    }
}

enum PdfRenderer {
    static let maxPages = 20
    static let maxBulkPages = 60
    private static let maxFileBytes = 128 * 1024 * 1024
    private static let singleBase64Budget = 22 * 1024 * 1024
    private static let bulkJpegBudget = 40 * 1024 * 1024

    static func prepare(url: URL, range: ClosedRange<Int>? = nil) async throws -> PdfRenderResult {
        let task = Task.detached(priority: .userInitiated) { try render(url: url, range: range) }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private static func render(url: URL, range: ClosedRange<Int>?) throws -> PdfRenderResult {
        #if canImport(PDFKit)
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let info = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard info.isRegularFile == true, let fileSize = info.fileSize else { throw PdfRenderError.unreadable }
        guard fileSize <= maxFileBytes else { throw PdfRenderError.tooLarge }
        guard let pdf = CGPDFDocument(url as CFURL) else { throw PdfRenderError.unreadable }
        guard !pdf.isEncrypted || pdf.isUnlocked else { throw PdfRenderError.locked }
        let pageCount = pdf.numberOfPages
        guard pageCount > 0 else { throw PdfRenderError.empty }

        var sourceUrl: String?
        if range == nil, let textDocument = PDFDocument(url: url) {
            for index in pageCount == 1 ? [0] : [0, pageCount - 1] {
                let found = autoreleasepool {
                    guard let text = textDocument.page(at: index)?.string else { return nil as String? }
                    return PdfSourceURLExtractor.findSourceURL(pageLines: text.components(separatedBy: .newlines))
                }
                if let found {
                    sourceUrl = found
                    break
                }
            }
        }
        if range == nil, pageCount > maxPages {
            return PdfRenderResult(pages: [], sourceUrl: sourceUrl, pageCount: pageCount)
        }
        let selected = range ?? 1...pageCount
        guard selected.lowerBound > 0, selected.upperBound <= pageCount,
              selected.count <= (range == nil ? maxPages : maxBulkPages) else { throw PdfRenderError.tooLarge }

        let budget = (range == nil ? singleBase64Budget : bulkJpegBudget) / selected.count
        var pages: [ImportPreparedPage] = []
        var hasContent = false
        for number in selected {
            try Task.checkCancellation()
            let prepared: ImportPreparedPage = try autoreleasepool {
                guard let page = pdf.page(at: number) else { throw PdfRenderError.page(number) }
                for width: CGFloat in [1500, 1200, 900] {
                    guard let (image, pageHasContent) = cgImage(
                        for: page, targetWidth: width, checkContent: !hasContent
                    ) else { throw PdfRenderError.page(number) }
                    hasContent = hasContent || pageHasContent
                    for quality: CGFloat in [0.85, 0.7, 0.55] {
                        guard let data = ImportImageProcessor.jpegData(image, quality: quality) else { continue }
                        let size = range == nil ? 4 * ((data.count + 2) / 3) : data.count
                        guard size <= budget else { continue }
                        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                              let image = ImportImageProcessor.downscaled(source: source, targetWidth: ImportImageProcessor.thumbWidth),
                              let thumb = ImportImageProcessor.jpegData(image) else { throw PdfRenderError.page(number) }
                        return ImportPreparedPage(fullJpeg: data, thumbJpeg: thumb, sourcePdfPage: number)
                    }
                }
                throw PdfRenderError.tooLarge
            }
            pages.append(prepared)
        }
        guard hasContent else { throw PdfRenderError.blank }
        return PdfRenderResult(pages: pages, sourceUrl: sourceUrl, pageCount: pageCount)
        #else
        throw PdfRenderError.unsupported
        #endif
    }

    private static func cgImage(for page: CGPDFPage, targetWidth: CGFloat, checkContent: Bool) -> (CGImage, Bool)? {
        let box = page.getBoxRect(.cropBox)
        let rotated = page.rotationAngle % 180 != 0
        let pageWidth = rotated ? box.height : box.width
        let pageHeight = rotated ? box.width : box.height
        guard box.origin.x.isFinite, box.origin.y.isFinite,
              pageWidth.isFinite, pageHeight.isFinite, pageWidth > 0, pageHeight > 0 else { return nil }
        let scale = min(targetWidth / max(1, pageWidth), 2_400 / max(1, pageWidth, pageHeight))
        let width = max(1, Int((pageWidth * scale).rounded()))
        let height = max(1, Int((pageHeight * scale).rounded()))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue |
                                          CGBitmapInfo.byteOrder32Big.rawValue) else { return nil }
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(rect)
        context.interpolationQuality = .high
        context.concatenate(page.getDrawingTransform(.cropBox, rect: rect, rotate: 0, preserveAspectRatio: true))
        context.drawPDFPage(page)
        guard let image = context.makeImage() else { return nil }
        return (image, checkContent && hasNonWhitePixels(context))
    }

    private static func hasNonWhitePixels(_ context: CGContext) -> Bool {
        guard let data = context.data?.assumingMemoryBound(to: UInt8.self) else { return true }
        for y in 0..<context.height {
            let row = data.advanced(by: y * context.bytesPerRow)
            for x in stride(from: 0, to: context.width * 4, by: 4) {
                if row[x] != 255 || row[x + 1] != 255 || row[x + 2] != 255 { return true }
            }
        }
        return false
    }
}
