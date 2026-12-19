import CryptoKit
import Foundation
import ImageIO
import SwiftUI

// Persistent two-tier image cache for covers (and any other remote image).
//
// - Memory: `NSCache` of decoded `CGImage`s keyed by URL + decode size, so a
//   view that re-appears renders synchronously on its first frame (no flash).
//   Each memory entry carries the disk entry's content revision and expiry:
//   expired hits are revalidated through the disk tier, every decoded size of
//   a URL is dropped when its bytes change, and late decodes of an older
//   revision are rejected.
// - Disk: raw response bytes under `Caches/CookYourBooksImages/<sha256(url)>`
//   plus a small JSON sidecar (`ETag`, `Last-Modified`, expiry, revision).
//   Entries are served immediately even when stale — offline keeps working —
//   and stale entries are revalidated in the background with `If-None-Match` /
//   `If-Modified-Since` (a 304 just refreshes the expiry). Freshness honours
//   `Cache-Control: max-age` (covers are content-addressed and long-lived),
//   defaulting to 7 days; `no-store` responses are shown but never persisted.
//   A 150 MB soft cap trims least-recently-used files.
// - Every response is capped at `maxEncodedBytes` while streaming, and both
//   downloads and decodes run under small concurrency limits, so a hostile or
//   broken server can't balloon memory past the cache limits.
// - `removeAll()` bumps a generation: in-flight downloads, revalidations and
//   decodes started before the clear can't repopulate either tier.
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
    /// Largest encoded image accepted from the network (checked against the
    /// declared length up front and enforced while streaming).
    static let maxEncodedBytes = 20 * 1024 * 1024

    private let memory: MemoryStore
    private let disk: DiskStore
    private let decodeLimiter = AsyncLimiter(permits: 4)

    init(directoryName: String = "CookYourBooksImages", softLimitBytes: Int64 = 150 * 1024 * 1024) {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let memory = MemoryStore()
        self.memory = memory
        disk = DiskStore(
            directory: base.appendingPathComponent(directoryName, isDirectory: true),
            softLimitBytes: softLimitBytes,
            memory: memory
        )
    }

    /// Synchronous memory-tier lookup for a first-frame render. May return an
    /// expired entry (rendering it beats a placeholder flash); callers then
    /// go through `image(for:maxPixelSize:)` to revalidate.
    func memoryImage(for url: URL, maxPixelSize: Int) -> CachedImage? {
        memory.entry(url: url.absoluteString, size: maxPixelSize)?.image
    }

    /// First URL in `urls` with any memory entry, fresh or not.
    func memoryImage(for urls: [URL], maxPixelSize: Int) -> CachedImage? {
        urls.lazy.compactMap { self.memoryImage(for: $0, maxPixelSize: maxPixelSize) }.first
    }

    /// Like `memoryImage(for:maxPixelSize:)` but only when the first URL with a
    /// memory entry is still fresh; nil means "go revalidate".
    func freshMemoryImage(for urls: [URL], maxPixelSize: Int) -> CachedImage? {
        for url in urls {
            if let entry = memory.entry(url: url.absoluteString, size: maxPixelSize) {
                return entry.isExpired ? nil : entry.image
            }
        }
        return nil
    }

    /// First URL that yields a decodable image (memory → disk → network).
    /// Later URLs are fallbacks, e.g. the plain public object when the image
    /// render transform is unavailable.
    func image(for urls: [URL], maxPixelSize: Int) async -> CachedImage? {
        for url in urls {
            guard !Task.isCancelled else { return nil }
            let urlString = url.absoluteString
            let generation = memory.generation
            let cached = memory.entry(url: urlString, size: maxPixelSize)
            if let cached, !cached.isExpired { return cached.image }

            guard let fetch = await disk.data(for: url) else {
                // Offline / evicted: a stale decoded copy still beats nothing.
                if let cached { return cached.image }
                continue
            }
            guard !Task.isCancelled else { return cached?.image }

            if let cached, cached.revision == fetch.revision {
                // Same bytes as what's decoded; just carry the refreshed expiry.
                if fetch.storable {
                    memory.insert(
                        MemoryEntry(image: cached.image, revision: fetch.revision, expiresAt: fetch.expiresAt),
                        url: urlString, size: maxPixelSize, generation: generation
                    )
                }
                return cached.image
            }

            if let decoded = await decodeBounded(fetch.data, maxPixelSize: maxPixelSize) {
                if fetch.storable {
                    memory.insert(
                        MemoryEntry(image: decoded, revision: fetch.revision, expiresAt: fetch.expiresAt),
                        url: urlString, size: maxPixelSize, generation: generation
                    )
                }
                return decoded
            }
            // Undecodable bytes (e.g. an HTML error page) must not stick around —
            // but only if nobody replaced them while we were decoding.
            if fetch.storable {
                await disk.removeIfCurrent(key: fetch.key, revision: fetch.revision)
            }
        }
        return nil
    }

    /// Warms the disk tier without decoding (e.g. for a grid about to scroll in).
    func prefetch(_ urls: [URL]) {
        let disk = disk
        Task.detached(priority: .utility) {
            for url in urls {
                guard !Task.isCancelled else { return }
                _ = await disk.data(for: url)
            }
        }
    }

    func diskUsageBytes() async -> Int64 {
        await disk.usageBytes()
    }

    func removeAll() async {
        memory.removeAll()
        await disk.removeAll()
    }

    private func decodeBounded(_ data: Data, maxPixelSize: Int) async -> CachedImage? {
        await decodeLimiter.acquire()
        let decoded = await Task.detached(priority: .userInitiated) {
            Self.decode(data, maxPixelSize: maxPixelSize)
        }.value
        await decodeLimiter.release()
        return decoded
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

// MARK: - Concurrency limit

/// FIFO counting semaphore for bounding concurrent downloads / decodes.
private actor AsyncLimiter {
    private var available: Int
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(permits: Int) { available = max(1, permits) }

    func acquire() async {
        if available > 0 {
            available -= 1
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        if waiters.isEmpty {
            available += 1
        } else {
            waiters.removeFirst().resume()
        }
    }
}

// MARK: - Memory tier

/// A decoded image plus the disk revision it came from and when it expires.
private final class MemoryEntry: @unchecked Sendable {
    let image: CachedImage
    let revision: String
    let expiresAt: TimeInterval

    init(image: CachedImage, revision: String, expiresAt: TimeInterval) {
        self.image = image
        self.revision = revision
        self.expiresAt = expiresAt
    }

    var isExpired: Bool { expiresAt < Date().timeIntervalSince1970 }
}

/// `NSCache` is internally synchronized; the bookkeeping around it (which
/// sizes exist per URL, the current revision per URL, the clear generation)
/// is guarded by `lock`.
private final class MemoryStore: @unchecked Sendable {
    private let lock = NSLock()
    private let cache: NSCache<NSString, MemoryEntry> = {
        let cache = NSCache<NSString, MemoryEntry>()
        cache.totalCostLimit = 96 * 1024 * 1024
        cache.countLimit = 600
        return cache
    }()
    private var sizesByURL: [String: Set<Int>] = [:]
    private var revisionByURL: [String: String] = [:]
    private var _generation = 0

    var generation: Int { lock.withLock { _generation } }

    private static func key(_ url: String, _ size: Int) -> NSString { "\(size)|\(url)" as NSString }

    func entry(url: String, size: Int) -> MemoryEntry? {
        cache.object(forKey: Self.key(url, size))
    }

    /// Inserts unless the cache was cleared since `generation` was read, or the
    /// URL's bytes have since moved to a different revision (a late decode).
    @discardableResult
    func insert(_ entry: MemoryEntry, url: String, size: Int, generation: Int) -> Bool {
        lock.withLock {
            guard generation == _generation else { return false }
            if let current = revisionByURL[url], current != entry.revision { return false }
            revisionByURL[url] = entry.revision
            sizesByURL[url, default: []].insert(size)
            cache.setObject(entry, forKey: Self.key(url, size), cost: entry.image.cost)
            return true
        }
    }

    /// The bytes behind `url` changed (or went away): drop every decoded size
    /// and only accept decodes of `newRevision` from here on.
    func invalidate(url: String, newRevision: String) {
        lock.withLock {
            for size in sizesByURL.removeValue(forKey: url) ?? [] {
                cache.removeObject(forKey: Self.key(url, size))
            }
            revisionByURL[url] = newRevision
        }
    }

    func removeAll() {
        lock.withLock {
            _generation += 1
            sizesByURL.removeAll()
            revisionByURL.removeAll()
            cache.removeAllObjects()
        }
    }
}

// MARK: - Disk tier

private struct DiskEntryMeta: Codable, Sendable {
    var url: String
    var etag: String?
    var lastModified: String?
    /// Seconds since 1970 after which the entry should be revalidated.
    var expiresAt: TimeInterval
    /// Changes whenever the data file's bytes are rewritten (kept across 304
    /// refreshes). Nil for sidecars written before revisions existed.
    var revision: String?
}

/// Bytes for one URL plus the identity of the disk entry they came from.
private struct DiskFetch: Sendable {
    let data: Data
    let key: String
    let revision: String
    let expiresAt: TimeInterval
    /// False for `no-store` responses: show once, never cache.
    let storable: Bool
}

/// Parsed `Cache-Control`: storage permission is separate from freshness.
struct ImageCachePolicy: Equatable, Sendable {
    var storable: Bool
    var ttl: TimeInterval
}

private actor DiskStore {
    static let defaultTTL: TimeInterval = 7 * 24 * 60 * 60
    /// Bytes written between LRU sweeps.
    static let trimEvery: Int64 = 8 * 1024 * 1024
    /// Revision reported for entries whose sidecar predates revisions.
    static let legacyRevision = "legacy"

    let directory: URL
    let softLimitBytes: Int64
    private let session: URLSession
    private let memory: MemoryStore
    private let networkLimiter = AsyncLimiter(permits: 6)
    private var inFlight: [String: (id: UUID, task: Task<DiskFetch?, Never>)] = [:]
    private var revalidating: [String: (id: UUID, task: Task<Void, Never>)] = [:]
    /// Bumped by `removeAll()`; work started under an older generation must
    /// not write anything.
    private var generation = 0
    private var bytesSinceTrim: Int64 = 0
    private var didInitialTrim = false

    init(directory: URL, softLimitBytes: Int64, memory: MemoryStore) {
        self.directory = directory
        self.softLimitBytes = softLimitBytes
        self.memory = memory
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
    func data(for url: URL) async -> DiskFetch? {
        let key = Self.key(url)
        if let hit = read(key) {
            let (data, meta) = hit
            touch(key)
            if meta.expiresAt < Date().timeIntervalSince1970 { revalidate(url, key: key, meta: meta) }
            return DiskFetch(
                data: data, key: key, revision: meta.revision ?? Self.legacyRevision,
                expiresAt: meta.expiresAt, storable: true
            )
        }
        if let existing = inFlight[key] { return await existing.task.value }
        let id = UUID()
        let generation = generation
        let task = Task { await self.download(url, key: key, generation: generation) }
        inFlight[key] = (id, task)
        let result = await task.value
        if inFlight[key]?.id == id { inFlight[key] = nil }
        return result
    }

    /// Removes the entry only if it is still the revision the caller read.
    func removeIfCurrent(key: String, revision: String) {
        guard currentRevision(key) == revision else { return }
        removeFiles(key)
    }

    func removeAll() {
        generation += 1
        for (_, entry) in inFlight { entry.task.cancel() }
        for (_, entry) in revalidating { entry.task.cancel() }
        inFlight.removeAll()
        revalidating.removeAll()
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

    private func download(_ url: URL, key: String, generation: Int) async -> DiskFetch? {
        var request = URLRequest(url: url)
        request.setValue("image/*", forHTTPHeaderField: "Accept")
        guard let (data, http) = await boundedFetch(request),
              (200..<300).contains(http.statusCode),
              !data.isEmpty, ImageCache.isDecodable(data),
              !Task.isCancelled, generation == self.generation
        else { return nil }
        let policy = Self.policy(cacheControl: http.value(forHTTPHeaderField: "Cache-Control"))
        let meta = Self.meta(for: url, response: http, policy: policy)
        guard policy.storable else {
            // Show it this once; make sure no older copy keeps being served.
            let revision = meta.revision ?? UUID().uuidString
            removeFiles(key)
            memory.invalidate(url: meta.url, newRevision: revision)
            return DiskFetch(data: data, key: key, revision: revision, expiresAt: 0, storable: false)
        }
        guard write(data, meta: meta, key: key) else {
            return DiskFetch(data: data, key: key, revision: UUID().uuidString, expiresAt: 0, storable: false)
        }
        return DiskFetch(
            data: data, key: key, revision: meta.revision ?? Self.legacyRevision,
            expiresAt: meta.expiresAt, storable: true
        )
    }

    private func revalidate(_ url: URL, key: String, meta: DiskEntryMeta) {
        guard revalidating[key] == nil else { return }
        let id = UUID()
        let generation = generation
        let task = Task {
            await self.performRevalidation(url, key: key, meta: meta, generation: generation)
            await self.finishRevalidation(key: key, id: id)
        }
        revalidating[key] = (id, task)
    }

    private func finishRevalidation(key: String, id: UUID) {
        if revalidating[key]?.id == id { revalidating[key] = nil }
    }

    private func performRevalidation(_ url: URL, key: String, meta: DiskEntryMeta, generation: Int) async {
        let expectedRevision = meta.revision ?? Self.legacyRevision
        var request = URLRequest(url: url)
        request.setValue("image/*", forHTTPHeaderField: "Accept")
        if let etag = meta.etag { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }
        if let lastModified = meta.lastModified { request.setValue(lastModified, forHTTPHeaderField: "If-Modified-Since") }
        // Offline / failure: keep serving the stale copy.
        guard let (data, http) = await boundedFetch(request) else { return }
        // Cleared, cancelled, evicted or rewritten while we were waiting:
        // this response no longer describes what's on disk.
        guard !Task.isCancelled, generation == self.generation,
              currentRevision(key) == expectedRevision else { return }
        let policy = Self.policy(cacheControl: http.value(forHTTPHeaderField: "Cache-Control"))
        if http.statusCode == 304 {
            guard policy.storable else {
                removeFiles(key)
                memory.invalidate(url: url.absoluteString, newRevision: UUID().uuidString)
                return
            }
            var refreshed = Self.meta(for: url, response: http, policy: policy)
            refreshed.etag = refreshed.etag ?? meta.etag
            refreshed.lastModified = refreshed.lastModified ?? meta.lastModified
            // Same bytes: keep the revision so decoded copies stay valid.
            refreshed.revision = meta.revision
            if refreshed.revision == nil {
                // Legacy sidecar: adopt a real revision; memory re-keys on it.
                refreshed.revision = UUID().uuidString
                memory.invalidate(url: url.absoluteString, newRevision: refreshed.revision!)
            }
            writeMeta(refreshed, key: key)
        } else if (200..<300).contains(http.statusCode), !data.isEmpty, ImageCache.isDecodable(data) {
            if policy.storable {
                write(data, meta: Self.meta(for: url, response: http, policy: policy), key: key)
            } else {
                removeFiles(key)
                memory.invalidate(url: url.absoluteString, newRevision: UUID().uuidString)
            }
        }
    }

    /// One GET with the shared concurrency limit and the encoded-size cap.
    /// 304s come back with empty data; other non-2xx statuses return nil.
    private func boundedFetch(_ request: URLRequest) async -> (Data, HTTPURLResponse)? {
        await networkLimiter.acquire()
        let result: (Data, HTTPURLResponse)?
        if Task.isCancelled {
            result = nil
        } else {
            result = await Self.streamBounded(session: session, request: request, limit: ImageCache.maxEncodedBytes)
        }
        await networkLimiter.release()
        return result
    }

    /// Streams the body off the actor, rejecting oversized declared lengths up
    /// front and cancelling the transfer as soon as it crosses `limit`.
    private static func streamBounded(
        session: URLSession, request: URLRequest, limit: Int
    ) async -> (Data, HTTPURLResponse)? {
        guard let (bytes, response) = try? await session.bytes(for: request),
              let http = response as? HTTPURLResponse else { return nil }
        if http.statusCode == 304 {
            bytes.task.cancel()
            return (Data(), http)
        }
        guard (200..<300).contains(http.statusCode),
              http.expectedContentLength <= Int64(limit) else {
            bytes.task.cancel()
            return nil
        }
        var data = Data()
        if http.expectedContentLength > 0 { data.reserveCapacity(Int(http.expectedContentLength)) }
        do {
            for try await byte in bytes {
                data.append(byte)
                if data.count > limit {
                    bytes.task.cancel()
                    return nil
                }
            }
        } catch {
            return nil
        }
        return (data, http)
    }

    private static func meta(for url: URL, response: HTTPURLResponse, policy: ImageCachePolicy) -> DiskEntryMeta {
        DiskEntryMeta(
            url: url.absoluteString,
            etag: response.value(forHTTPHeaderField: "ETag"),
            lastModified: response.value(forHTTPHeaderField: "Last-Modified"),
            expiresAt: Date().timeIntervalSince1970 + policy.ttl,
            revision: UUID().uuidString
        )
    }

    /// `no-store` → never persist. `no-cache` → keep an offline copy but
    /// revalidate every time. Else `max-age`, falling back to the default TTL.
    static func policy(cacheControl: String?) -> ImageCachePolicy {
        guard let cacheControl else { return ImageCachePolicy(storable: true, ttl: defaultTTL) }
        var storable = true
        var noCache = false
        var maxAge: TimeInterval?
        for directive in cacheControl.lowercased().split(separator: ",") {
            let part = directive.trimmingCharacters(in: .whitespaces)
            if part == "no-store" { storable = false }
            if part == "no-cache" { noCache = true }
            if part.hasPrefix("max-age="), let value = TimeInterval(part.dropFirst("max-age=".count)) {
                maxAge = value
            }
        }
        let ttl: TimeInterval = noCache || !storable ? 0 : max(0, maxAge ?? defaultTTL)
        return ImageCachePolicy(storable: storable, ttl: ttl)
    }

    // MARK: Files

    private static func key(_ url: URL) -> String {
        SHA256.hash(data: Data(url.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func dataURL(_ key: String) -> URL { directory.appendingPathComponent(key, isDirectory: false) }
    private func metaURL(_ key: String) -> URL { directory.appendingPathComponent("\(key).meta", isDirectory: false) }

    private func readMeta(_ key: String) -> DiskEntryMeta? {
        (try? Data(contentsOf: metaURL(key))).flatMap { try? JSONDecoder().decode(DiskEntryMeta.self, from: $0) }
    }

    private func read(_ key: String) -> (Data, DiskEntryMeta)? {
        guard let data = try? Data(contentsOf: dataURL(key)), !data.isEmpty else { return nil }
        let meta = readMeta(key) ?? DiskEntryMeta(url: "", etag: nil, lastModified: nil, expiresAt: 0, revision: nil)
        return (data, meta)
    }

    /// Revision of the entry currently on disk; nil when the data file is gone.
    private func currentRevision(_ key: String) -> String? {
        guard FileManager.default.fileExists(atPath: dataURL(key).path) else { return nil }
        return readMeta(key)?.revision ?? Self.legacyRevision
    }

    private func removeFiles(_ key: String) {
        try? FileManager.default.removeItem(at: dataURL(key))
        try? FileManager.default.removeItem(at: metaURL(key))
    }

    /// Writes bytes + sidecar and invalidates decoded copies of the old bytes.
    /// Callers check the generation first (no suspension in between).
    @discardableResult
    private func write(_ data: Data, meta: DiskEntryMeta, key: String) -> Bool {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard (try? data.write(to: dataURL(key), options: .atomic)) != nil else { return false }
        guard writeMeta(meta, key: key) else {
            // Bytes without a matching sidecar would report a bogus revision.
            removeFiles(key)
            return false
        }
        memory.invalidate(url: meta.url, newRevision: meta.revision ?? Self.legacyRevision)
        bytesSinceTrim += Int64(data.count)
        if !didInitialTrim || bytesSinceTrim >= Self.trimEvery {
            didInitialTrim = true
            bytesSinceTrim = 0
            trim()
        }
        return true
    }

    @discardableResult
    private func writeMeta(_ meta: DiskEntryMeta, key: String) -> Bool {
        guard let encoded = try? JSONEncoder().encode(meta) else { return false }
        return (try? encoded.write(to: metaURL(key), options: .atomic)) != nil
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

    /// Drops `.meta` sidecars whose data file is gone, then LRU-sweeps down to
    /// 80% of the soft limit once it is exceeded. Usage only drops for files
    /// that were actually removed.
    private func trim() {
        let fm = FileManager.default
        let all = entries()
        let metas = all.filter { $0.url.pathExtension == "meta" }
        let dataFiles = all.filter { $0.url.pathExtension != "meta" }
        let dataNames = Set(dataFiles.map { $0.url.lastPathComponent })
        var metaSizeByData: [String: Int64] = [:]
        var total = all.reduce(0) { $0 + $1.size }

        for meta in metas {
            let base = meta.url.deletingPathExtension().lastPathComponent
            if dataNames.contains(base) {
                metaSizeByData[base] = meta.size
            } else if (try? fm.removeItem(at: meta.url)) != nil {
                total -= meta.size
            }
        }

        guard total > softLimitBytes else { return }
        let target = softLimitBytes * 8 / 10
        for entry in dataFiles.sorted(by: { $0.modified < $1.modified }) {
            guard total > target else { break }
            guard (try? fm.removeItem(at: entry.url)) != nil else { continue }
            total -= entry.size
            let name = entry.url.lastPathComponent
            if let sidecarSize = metaSizeByData[name],
               (try? fm.removeItem(at: entry.url.appendingPathExtension("meta"))) != nil {
                total -= sidecarSize
            }
        }
    }
}

// MARK: - View

/// Drop-in `AsyncImage` replacement backed by `ImageCache`: renders a cached
/// image on the very first frame, survives offline launches, and tries each
/// URL in order (fallbacks) until one decodes.
struct CachedAsyncImage<Content: View, Placeholder: View>: View {
    /// Everything that determines which decoded image is shown. A change to
    /// either the URLs or the decode size is a new request.
    struct Request: Hashable {
        let urls: [URL]
        let maxPixelSize: Int
    }

    let urls: [URL]
    let maxPixelSize: Int
    @ViewBuilder let content: (Image) -> Content
    @ViewBuilder let placeholder: () -> Placeholder

    @State private var loaded: CachedImage?
    @State private var loadedRequest: Request?

    private var request: Request { Request(urls: urls, maxPixelSize: maxPixelSize) }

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
        let hit = ImageCache.shared.memoryImage(for: urls, maxPixelSize: maxPixelSize)
        _loaded = State(initialValue: hit)
        _loadedRequest = State(initialValue: hit == nil ? nil : Request(urls: urls, maxPixelSize: maxPixelSize))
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
            if let loaded, loadedRequest == request {
                content(Image(decorative: loaded.cgImage, scale: 1))
            } else {
                placeholder()
            }
        }
        .task(id: request) {
            let requested = request
            let cache = ImageCache.shared
            if let fresh = cache.freshMemoryImage(for: requested.urls, maxPixelSize: requested.maxPixelSize) {
                loaded = fresh
                loadedRequest = requested
                return
            }
            // Show a stale decoded copy (if any) while revalidating.
            if loadedRequest != requested,
               let stale = cache.memoryImage(for: requested.urls, maxPixelSize: requested.maxPixelSize) {
                loaded = stale
                loadedRequest = requested
            }
            let image = await cache.image(for: requested.urls, maxPixelSize: requested.maxPixelSize)
            guard !Task.isCancelled, requested == request else { return }
            if let image {
                loaded = image
                loadedRequest = requested
            } else if loadedRequest != requested {
                loaded = nil
                loadedRequest = nil
            }
        }
    }
}
