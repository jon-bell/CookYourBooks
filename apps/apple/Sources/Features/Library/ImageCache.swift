import CryptoKit
import Foundation
import ImageIO
import SwiftUI

// Persistent two-tier image cache for covers (and any other remote image).
//
// - Memory: `NSCache` of decoded `CGImage`s keyed by URL + decode size, so a
//   view that re-appears renders synchronously on its first frame (no flash).
// - Disk: raw response bytes under `Caches/CookYourBooksImages/<sha256(url)>`
//   plus a small JSON sidecar (`ETag`, `Last-Modified`, expiry). Entries are
//   served immediately even when stale — offline keeps working — and stale
//   entries are revalidated in the background with `If-None-Match` /
//   `If-Modified-Since` (a 304 just refreshes the expiry). Freshness honours
//   `Cache-Control: max-age` (covers are content-addressed and long-lived),
//   defaulting to 7 days. A 150 MB soft cap trims least-recently-used files.
// - Decoding is pure ImageIO (`CGImageSourceCreateThumbnailAtIndex`, with the
//   EXIF orientation baked in), so iOS and macOS share one code path with no
//   UIKit/AppKit branching.

/// A decoded image. `CGImage` is immutable; the box only exists so it can
/// cross actor boundaries and live in `NSCache`.
final class CachedImage: @unchecked Sendable {
    let cgImage: CGImage
    init(cgImage: CGImage) { self.cgImage = cgImage }

    var cost: Int { cgImage.bytesPerRow * cgImage.height }
}

final class ImageCache: Sendable {
    static let shared = ImageCache()

    /// Decode size used when a caller doesn't say (long edge, pixels).
    static let defaultMaxPixelSize = 1600

    private let memory = MemoryStore()
    private let disk: DiskStore

    init(directoryName: String = "CookYourBooksImages", softLimitBytes: Int64 = 150 * 1024 * 1024) {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        disk = DiskStore(
            directory: base.appendingPathComponent(directoryName, isDirectory: true),
            softLimitBytes: softLimitBytes
        )
    }

    /// Synchronous memory-tier lookup for a first-frame render.
    func memoryImage(for url: URL, maxPixelSize: Int) -> CachedImage? {
        memory.image(for: Self.memoryKey(url, maxPixelSize))
    }

    /// First URL that yields a decodable image (memory → disk → network).
    /// Later URLs are fallbacks, e.g. the plain public object when the image
    /// render transform is unavailable.
    func image(for urls: [URL], maxPixelSize: Int) async -> CachedImage? {
        for url in urls {
            if let hit = memoryImage(for: url, maxPixelSize: maxPixelSize) { return hit }
            guard let data = await disk.data(for: url) else { continue }
            guard !Task.isCancelled else { return nil }
            let decoded = await Task.detached(priority: .userInitiated) {
                Self.decode(data, maxPixelSize: maxPixelSize)
            }.value
            if let decoded {
                memory.insert(decoded, for: Self.memoryKey(url, maxPixelSize))
                return decoded
            }
            // Undecodable bytes (e.g. an HTML error page) must not stick around.
            await disk.remove(url)
        }
        return nil
    }

    /// Warms the disk tier without decoding (e.g. for a grid about to scroll in).
    func prefetch(_ urls: [URL]) {
        let disk = disk
        Task.detached(priority: .utility) {
            for url in urls { _ = await disk.data(for: url) }
        }
    }

    func diskUsageBytes() async -> Int64 {
        await disk.usageBytes()
    }

    func removeAll() async {
        memory.removeAll()
        await disk.removeAll()
    }

    private static func memoryKey(_ url: URL, _ maxPixelSize: Int) -> String {
        "\(maxPixelSize)|\(url.absoluteString)"
    }

    /// ImageIO downsample + orientation fix. Never upscales.
    static func decode(_ data: Data, maxPixelSize: Int) -> CachedImage? {
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions),
              CGImageSourceGetCount(source) > 0 else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, maxPixelSize),
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return CachedImage(cgImage: cg)
    }

    static func isDecodable(_ data: Data) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return false }
        return CGImageSourceGetCount(source) > 0 && CGImageSourceGetType(source) != nil
    }
}

// MARK: - Memory tier

/// `NSCache` is internally synchronized.
private final class MemoryStore: @unchecked Sendable {
    private let cache: NSCache<NSString, CachedImage> = {
        let cache = NSCache<NSString, CachedImage>()
        cache.totalCostLimit = 96 * 1024 * 1024
        cache.countLimit = 600
        return cache
    }()

    func image(for key: String) -> CachedImage? { cache.object(forKey: key as NSString) }
    func insert(_ image: CachedImage, for key: String) { cache.setObject(image, forKey: key as NSString, cost: image.cost) }
    func removeAll() { cache.removeAllObjects() }
}

// MARK: - Disk tier

private struct DiskEntryMeta: Codable, Sendable {
    var url: String
    var etag: String?
    var lastModified: String?
    /// Seconds since 1970 after which the entry should be revalidated.
    var expiresAt: TimeInterval
}

private actor DiskStore {
    static let defaultTTL: TimeInterval = 7 * 24 * 60 * 60
    /// Bytes written between LRU sweeps.
    static let trimEvery: Int64 = 8 * 1024 * 1024

    let directory: URL
    let softLimitBytes: Int64
    private let session: URLSession
    private var inFlight: [String: Task<Data?, Never>] = [:]
    private var revalidating: Set<String> = []
    private var bytesSinceTrim: Int64 = 0
    private var didInitialTrim = false

    init(directory: URL, softLimitBytes: Int64) {
        self.directory = directory
        self.softLimitBytes = softLimitBytes
        let config = URLSessionConfiguration.default
        // This store *is* the cache; don't double-store in URLCache.
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 30
        session = URLSession(configuration: config)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    /// Disk hit (fresh or stale — stale ones revalidate in the background),
    /// else a coalesced network fetch. Nil when unavailable.
    func data(for url: URL) async -> Data? {
        let key = Self.key(url)
        if let hit = read(key) {
            let (data, meta) = hit
            touch(key)
            if meta.expiresAt < Date().timeIntervalSince1970 { revalidate(url, key: key, meta: meta) }
            return data
        }
        if let task = inFlight[key] { return await task.value }
        let task = Task { await self.download(url, key: key) }
        inFlight[key] = task
        let result = await task.value
        inFlight[key] = nil
        return result
    }

    func remove(_ url: URL) {
        let key = Self.key(url)
        try? FileManager.default.removeItem(at: dataURL(key))
        try? FileManager.default.removeItem(at: metaURL(key))
    }

    func removeAll() {
        let fm = FileManager.default
        for file in (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [] {
            try? fm.removeItem(at: file)
        }
        bytesSinceTrim = 0
    }

    func usageBytes() -> Int64 {
        entries().reduce(0) { $0 + $1.size }
    }

    // MARK: Network

    private func download(_ url: URL, key: String) async -> Data? {
        var request = URLRequest(url: url)
        request.setValue("image/*", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              !data.isEmpty, ImageCache.isDecodable(data)
        else { return nil }
        write(data, meta: Self.meta(for: url, response: http), key: key)
        return data
    }

    private func revalidate(_ url: URL, key: String, meta: DiskEntryMeta) {
        guard !revalidating.contains(key) else { return }
        revalidating.insert(key)
        Task {
            await self.performRevalidation(url, key: key, meta: meta)
        }
    }

    private func performRevalidation(_ url: URL, key: String, meta: DiskEntryMeta) async {
        defer { revalidating.remove(key) }
        var request = URLRequest(url: url)
        request.setValue("image/*", forHTTPHeaderField: "Accept")
        if let etag = meta.etag { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }
        if let lastModified = meta.lastModified { request.setValue(lastModified, forHTTPHeaderField: "If-Modified-Since") }
        // Offline / failure: keep serving the stale copy.
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse else { return }
        if http.statusCode == 304 {
            var refreshed = Self.meta(for: url, response: http)
            refreshed.etag = refreshed.etag ?? meta.etag
            refreshed.lastModified = refreshed.lastModified ?? meta.lastModified
            writeMeta(refreshed, key: key)
        } else if (200..<300).contains(http.statusCode), !data.isEmpty, ImageCache.isDecodable(data) {
            write(data, meta: Self.meta(for: url, response: http), key: key)
        }
    }

    private static func meta(for url: URL, response: HTTPURLResponse) -> DiskEntryMeta {
        DiskEntryMeta(
            url: url.absoluteString,
            etag: response.value(forHTTPHeaderField: "ETag"),
            lastModified: response.value(forHTTPHeaderField: "Last-Modified"),
            expiresAt: Date().timeIntervalSince1970 + ttl(cacheControl: response.value(forHTTPHeaderField: "Cache-Control"))
        )
    }

    /// `max-age` from Cache-Control (`no-cache`/`no-store` → revalidate every
    /// time, while still keeping an offline copy), else the default TTL.
    static func ttl(cacheControl: String?) -> TimeInterval {
        guard let cacheControl else { return defaultTTL }
        var maxAge: TimeInterval?
        for directive in cacheControl.lowercased().split(separator: ",") {
            let part = directive.trimmingCharacters(in: .whitespaces)
            if part == "no-cache" || part == "no-store" { return 0 }
            if part.hasPrefix("max-age="), let value = TimeInterval(part.dropFirst("max-age=".count)) {
                maxAge = value
            }
        }
        return max(0, maxAge ?? defaultTTL)
    }

    // MARK: Files

    private static func key(_ url: URL) -> String {
        SHA256.hash(data: Data(url.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func dataURL(_ key: String) -> URL { directory.appendingPathComponent(key, isDirectory: false) }
    private func metaURL(_ key: String) -> URL { directory.appendingPathComponent("\(key).meta", isDirectory: false) }

    private func read(_ key: String) -> (Data, DiskEntryMeta)? {
        guard let data = try? Data(contentsOf: dataURL(key)), !data.isEmpty else { return nil }
        let meta = (try? Data(contentsOf: metaURL(key))).flatMap { try? JSONDecoder().decode(DiskEntryMeta.self, from: $0) }
            ?? DiskEntryMeta(url: "", etag: nil, lastModified: nil, expiresAt: 0)
        return (data, meta)
    }

    private func write(_ data: Data, meta: DiskEntryMeta, key: String) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard (try? data.write(to: dataURL(key), options: .atomic)) != nil else { return }
        writeMeta(meta, key: key)
        bytesSinceTrim += Int64(data.count)
        if !didInitialTrim || bytesSinceTrim >= Self.trimEvery {
            didInitialTrim = true
            bytesSinceTrim = 0
            trim()
        }
    }

    private func writeMeta(_ meta: DiskEntryMeta, key: String) {
        if let encoded = try? JSONEncoder().encode(meta) {
            try? encoded.write(to: metaURL(key), options: .atomic)
        }
    }

    /// Bumps the LRU clock, at most once a day per file to keep reads cheap.
    private func touch(_ key: String) {
        let url = dataURL(key)
        let fm = FileManager.default
        let modified = (try? fm.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        if let modified, Date().timeIntervalSince(modified) < 24 * 60 * 60 { return }
        try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
    }

    private struct Entry {
        let url: URL
        let size: Int64
        let modified: Date
    }

    private func entries() -> [Entry] {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys)) ?? []
        return files.compactMap { file in
            guard let values = try? file.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { return nil }
            return Entry(url: file, size: Int64(values.fileSize ?? 0), modified: values.contentModificationDate ?? .distantPast)
        }
    }

    /// LRU sweep down to 80% of the soft limit once it is exceeded.
    private func trim() {
        let all = entries()
        var total = all.reduce(0) { $0 + $1.size }
        guard total > softLimitBytes else { return }
        let target = softLimitBytes * 8 / 10
        let fm = FileManager.default
        for entry in all.filter({ $0.url.pathExtension != "meta" }).sorted(by: { $0.modified < $1.modified }) {
            guard total > target else { break }
            try? fm.removeItem(at: entry.url)
            let sidecar = entry.url.appendingPathExtension("meta")
            let sidecarSize = (try? sidecar.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            try? fm.removeItem(at: sidecar)
            total -= entry.size + Int64(sidecarSize)
        }
    }
}

// MARK: - View

/// Drop-in `AsyncImage` replacement backed by `ImageCache`: renders a cached
/// image on the very first frame, survives offline launches, and tries each
/// URL in order (fallbacks) until one decodes.
struct CachedAsyncImage<Content: View, Placeholder: View>: View {
    let urls: [URL]
    let maxPixelSize: Int
    @ViewBuilder let content: (Image) -> Content
    @ViewBuilder let placeholder: () -> Placeholder

    @State private var loaded: CachedImage?
    @State private var loadedKey: [URL]?

    init(
        urls: [URL],
        maxPixelSize: Int = ImageCache.defaultMaxPixelSize,
        @ViewBuilder content: @escaping (Image) -> Content,
        @ViewBuilder placeholder: @escaping () -> Placeholder
    ) {
        self.urls = urls
        self.maxPixelSize = maxPixelSize
        self.content = content
        self.placeholder = placeholder
        let hit = urls.lazy.compactMap { ImageCache.shared.memoryImage(for: $0, maxPixelSize: maxPixelSize) }.first
        _loaded = State(initialValue: hit)
        _loadedKey = State(initialValue: hit == nil ? nil : urls)
    }

    init(
        url: URL?,
        maxPixelSize: Int = ImageCache.defaultMaxPixelSize,
        @ViewBuilder content: @escaping (Image) -> Content,
        @ViewBuilder placeholder: @escaping () -> Placeholder
    ) {
        self.init(urls: url.map { [$0] } ?? [], maxPixelSize: maxPixelSize, content: content, placeholder: placeholder)
    }

    var body: some View {
        Group {
            if let loaded, loadedKey == urls {
                content(Image(decorative: loaded.cgImage, scale: 1))
            } else {
                placeholder()
            }
        }
        .task(id: urls) {
            guard loadedKey != urls || loaded == nil else { return }
            let requested = urls
            if let hit = requested.lazy.compactMap({ ImageCache.shared.memoryImage(for: $0, maxPixelSize: maxPixelSize) }).first {
                loaded = hit
                loadedKey = requested
                return
            }
            let image = await ImageCache.shared.image(for: requested, maxPixelSize: maxPixelSize)
            guard !Task.isCancelled, requested == urls else { return }
            loaded = image
            loadedKey = image == nil ? nil : requested
        }
    }
}
