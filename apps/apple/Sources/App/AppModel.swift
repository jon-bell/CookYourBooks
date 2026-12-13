import CookYourBooksData
import CookYourBooksDomain
import CookYourBooksSearch
import CookYourBooksSync
import Foundation
import Observation
import OSLog
import Security

/// Root `@Observable` coordinator for both iOS and macOS.
///
/// Owns:
/// - Keychain-persisted `AuthSession`
/// - Per-account GRDB WAL `CookYourBooksDatabase`
/// - Live `ValueObservation` subscription on `collectionSummaries`
/// - `HybridSearchEngine` and `SyncEngine`
@Observable
@MainActor
public final class AppModel {
    public private(set) var session: AuthSession?
    public private(set) var database: CookYourBooksDatabase?
    public private(set) var repository: LibraryRepository?
    public private(set) var searchEngine: HybridSearchEngine?
    public private(set) var syncEngine: SyncEngine?
    public private(set) var supabaseClient: SupabaseClient
    private(set) var isRestoringSession = false
    private(set) var sessionSetupError: String?
    private(set) var importNavigationID = UUID()

    var canSync: Bool { syncEngine != nil && session?.accessToken.isEmpty == false && !isSyncing }

    public var collectionSummaries: [CollectionSummary] = []
    public var isSyncing = false
    public var lastSyncReport: SyncCycleReport?
    public var lastSyncError: String?
    public var pendingOutboxCount = 0

    public var selectedSidebarItem: SidebarItem? = .library
    public var selectedIOSTab: IOSTab = .library
    public var selectedShoppingRecipeIds: Set<String> = [] {
        didSet { persistShoppingRecipeIds() }
    }
    public var pendingSharedURL: URL?
    public var pendingSharePayload: SharePayload?
    public var pendingHouseholdInviteToken: String?
    public var appearanceMode: AppearanceMode = AppearanceMode.load() {
        didSet { appearanceMode.save() }
    }

    @ObservationIgnored private var observationTask: Task<Void, Never>?
    @ObservationIgnored private var sessionUpdatesTask: Task<Void, Never>?
    @ObservationIgnored private var syncTask: Task<Void, Never>?
    @ObservationIgnored private var authAttempt = UUID()
    @ObservationIgnored private let sessionPersistence = SessionPersistence()
    @ObservationIgnored private var lastSyncStartedAt: ContinuousClock.Instant?
    private static let shoppingDefaultsKey = "cookyourbooks.shoppingRecipeIds"

    public enum IOSTab: Hashable, Sendable {
        case library
        case search
        case importHub
        case cook
        case settings
    }

    public enum AppearanceMode: String, CaseIterable, Hashable, Sendable {
        case system
        case light
        case dark

        public var label: String {
            switch self {
            case .system: "System"
            case .light: "Light"
            case .dark: "Dark"
            }
        }

        private static let defaultsKey = "cookyourbooks.appearanceMode"
        static func load() -> AppearanceMode {
            guard let raw = UserDefaults.standard.string(forKey: defaultsKey),
                  let mode = AppearanceMode(rawValue: raw) else { return .system }
            return mode
        }
        func save() {
            UserDefaults.standard.set(rawValue, forKey: Self.defaultsKey)
        }
    }

    public struct SharePayload: Equatable, Sendable {
        public enum Kind: String, Sendable {
            case link
            case text
            case pdf
            case images
        }
        public let kind: Kind
        public let value: String
        public let fileURLs: [URL]

        public init(kind: Kind, value: String, fileURLs: [URL] = []) {
            self.kind = kind
            self.value = value
            self.fileURLs = fileURLs
        }
    }

    public enum SidebarItem: Hashable, Sendable {
        case library
        case allRecipes
        case starred
        case recentlyViewed
        case tags
        case discover
        case search
        case shoppingList
        case cookingTracker
        case importHub
        case household
        case settings
        case collection(String)
    }

    public init(config: SupabaseConfig = AppModel.defaultSupabaseConfig()) {
        self.supabaseClient = SupabaseClient(config: config)
        if let restored = KeychainSessionStore.load(backend: config.url) {
            isRestoringSession = true
            Task { [weak self] in
                guard let self else { return }
                defer { self.isRestoringSession = false }
                do {
                    let client = SupabaseClient(config: config, session: restored.accessToken.isEmpty ? nil : restored)
                    try await self.activateSession(restored, client: client, attempt: self.authAttempt, restoring: true)
                } catch is CancellationError {
                    return
                } catch {
                    self.sessionSetupError = error.localizedDescription
                }
            }
        }
    }

    private func persistShoppingRecipeIds() {
        guard let ownerId = session?.userId else { return }
        UserDefaults.standard.set(selectedShoppingRecipeIds.sorted(), forKey: "\(Self.shoppingDefaultsKey).\(ownerId)")
    }

    public static func defaultSupabaseConfig() -> SupabaseConfig {
        let env = ProcessInfo.processInfo.environment
        let info = Bundle.main.infoDictionary ?? [:]
        func configuredValue(_ raw: String?) -> String? {
            guard let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !value.isEmpty, !value.contains("$(") else { return nil }
            return value
        }
        let sources = [
            (env["SUPABASE_URL"], env["SUPABASE_ANON_KEY"]),
            (info["SUPABASE_URL"] as? String, info["SUPABASE_ANON_KEY"] as? String),
        ]
        for (rawURL, rawKey) in sources {
            guard let value = configuredValue(rawURL), let url = URL(string: value),
                  let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
                  let host = url.host, !host.isEmpty,
                  url.user == nil, url.password == nil, url.query == nil, url.fragment == nil
            else { continue }
            return SupabaseConfig(url: url, anonKey: configuredValue(rawKey) ?? "")
        }
        return SupabaseConfig(url: URL(string: "http://127.0.0.1:54421")!, anonKey: configuredValue(env["SUPABASE_ANON_KEY"]) ?? "")
    }

    public var currentOwnerId: String {
        session?.userId ?? "local-offline"
    }

    // MARK: - Auth Lifecycle

    public func signIn(email: String, password: String) async throws {
        _ = try await authenticate { client in
            try await client.signInWithPassword(email: email, password: password)
        }
    }

    /// Returns `true` if signed in immediately, `false` if email confirmation is required.
    public func signUp(email: String, password: String) async throws -> Bool {
        try await authenticate { client in
            try await client.signUp(email: email, password: password)
        }
    }

    public func resetPassword(email: String) async throws {
        try await supabaseClient.resetPasswordForEmail(email)
    }

    public func refreshSession() async throws {
        let client = supabaseClient
        _ = try await client.refreshSession()
        guard let refreshed = await client.session, client === supabaseClient else { throw CancellationError() }
        publishRefreshedSession(refreshed)
    }

    public func signInWithApple(idToken: String, nonce: String?) async throws {
        _ = try await authenticate { client in
            try await client.signInWithApple(idToken: idToken, nonce: nonce)
        }
    }

    private func authenticate(_ signIn: (SupabaseClient) async throws -> AuthSession?) async throws -> Bool {
        let attempt = UUID()
        authAttempt = attempt
        sessionSetupError = nil
        let client = SupabaseClient(config: supabaseClient.config)
        guard let newSession = try await signIn(client) else { return false }
        try await activateSession(newSession, client: client, attempt: attempt)
        return true
    }

    /// Starts an offline-only local workspace (great for demos or local-only cooking).
    public func continueOffline() async {
        let attempt = UUID()
        authAttempt = attempt
        sessionSetupError = nil
        let localSession = AuthSession(
            accessToken: "",
            refreshToken: "",
            expiresAt: .distantFuture,
            userId: "local-offline",
            email: "Local Library"
        )
        do {
            let client = SupabaseClient(config: supabaseClient.config)
            try await activateSession(localSession, client: client, attempt: attempt)
        } catch is CancellationError {
            return
        } catch {
            sessionSetupError = error.localizedDescription
        }
    }

    public func signOut() async {
        authAttempt = UUID()
        let client = supabaseClient
        let runningSync = syncTask
        supabaseClient = SupabaseClient(config: client.config)
        resetWorkspace()
        sessionSetupError = nil
        pendingSharedURL = nil
        pendingSharePayload = nil
        pendingHouseholdInviteToken = nil
        sessionPersistence.clear()
        await client.signOut()
        await runningSync?.value
    }

    private func resetWorkspace() {
        observationTask?.cancel()
        observationTask = nil
        sessionUpdatesTask?.cancel()
        sessionUpdatesTask = nil
        syncTask?.cancel()
        syncTask = nil
        session = nil
        database = nil
        repository = nil
        searchEngine = nil
        syncEngine = nil
        collectionSummaries = []
        selectedShoppingRecipeIds = []
        selectedSidebarItem = .library
        selectedIOSTab = .library
        isSyncing = false
        lastSyncStartedAt = nil
        lastSyncReport = nil
        lastSyncError = nil
        pendingOutboxCount = 0
    }

    private func activateSession(
        _ newSession: AuthSession,
        client: SupabaseClient,
        attempt: UUID,
        restoring: Bool = false
    ) async throws {
        guard authAttempt == attempt else { throw CancellationError() }
        let appSupport = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        )
        let dbDir = appSupport.appendingPathComponent("CookYourBooks/Databases", isDirectory: true)
        let db = try CookYourBooksDatabase.open(directory: dbDir, accountId: newSession.userId)
        let repo = LibraryRepository(database: db)
        let search = HybridSearchEngine(repository: repo)

        let (updates, continuation) = AsyncStream.makeStream(of: AuthSession.self, bufferingPolicy: .bufferingNewest(1))
        let persistence = sessionPersistence
        let backend = client.config.url
        await client.setSessionRefreshHandler { refreshed in
            persistence.save(refreshed, backend: backend, attempt: attempt)
            continuation.yield(refreshed)
        }
        try Task.checkCancellation()
        guard authAttempt == attempt else { throw CancellationError() }

        let previousClient = supabaseClient
        if let session, session.userId != newSession.userId {
            pendingSharedURL = nil
            pendingSharePayload = nil
            pendingHouseholdInviteToken = nil
        }
        resetWorkspace()
        supabaseClient = client
        database = db
        repository = repo
        searchEngine = search
        if !newSession.accessToken.isEmpty {
            syncEngine = SyncEngine(client: client, repository: repo, searchEngine: search)
        }
        session = newSession
        persistence.activate(newSession, backend: backend, attempt: attempt)

        let defaults = UserDefaults.standard
        let shoppingKey = "\(Self.shoppingDefaultsKey).\(newSession.userId)"
        let legacySelection = restoring ? defaults.stringArray(forKey: Self.shoppingDefaultsKey) : nil
        if let shopping = defaults.stringArray(forKey: shoppingKey) {
            selectedShoppingRecipeIds = Set(shopping)
        } else if let legacySelection {
            selectedShoppingRecipeIds = Set(legacySelection.filter { (try? repo.fetchRecipe(id: $0)) != nil })
        }
        defaults.removeObject(forKey: Self.shoppingDefaultsKey)
        routePendingDeepLink()
        startObservingCollections(repo: repo, ownerId: newSession.userId)
        refreshOutboxCount()

        sessionUpdatesTask = Task { [weak self] in
            for await refreshed in updates {
                guard let self, !Task.isCancelled, client === self.supabaseClient else { break }
                if await client.session == refreshed, !Task.isCancelled, client === self.supabaseClient {
                    self.publishRefreshedSession(refreshed)
                }
            }
        }

        await previousClient.setSession(nil)
        if client === supabaseClient { startSync() }
    }

    private func publishRefreshedSession(_ refreshed: AuthSession) {
        guard session?.userId == refreshed.userId, session != refreshed else { return }
        session = refreshed
    }

    private func startObservingCollections(repo: LibraryRepository, ownerId: String) {
        observationTask?.cancel()
        observationTask = Task { [weak self] in
            do {
                for try await summaries in repo.observeCollectionSummaries(ownerId: ownerId) {
                    guard !Task.isCancelled else { break }
                    self?.collectionSummaries = summaries
                    self?.refreshOutboxCount()
                }
            } catch {
                if !Task.isCancelled { self?.lastSyncError = error.localizedDescription }
            }
        }
    }

    public func refreshOutboxCount() {
        pendingOutboxCount = (try? repository?.countPendingOutbox()) ?? 0
    }

    public func syncNow() async {
        startSync()
        await syncTask?.value
    }

    func syncOnForeground() {
        if let lastSyncStartedAt, lastSyncStartedAt.duration(to: .now) < .seconds(60) { return }
        startSync()
    }

    private func startSync() {
        guard syncTask == nil, let syncEngine, canSync else { return }
        isSyncing = true
        lastSyncError = nil
        lastSyncStartedAt = .now
        let client = supabaseClient
        syncTask = Task { [weak self] in
            defer {
                if let self, client === self.supabaseClient {
                    self.syncTask = nil
                    self.isSyncing = false
                    self.refreshOutboxCount()
                }
            }
            do {
                let report = try await syncEngine.syncNow()
                guard let self, !Task.isCancelled, client === self.supabaseClient else { return }
                self.lastSyncReport = report
                if let pushError = report.pushError {
                    self.lastSyncError = "Some changes couldn't be uploaded yet: \(pushError)"
                }
            } catch {
                guard let self, !Task.isCancelled, client === self.supabaseClient else { return }
                self.lastSyncError = error.localizedDescription
            }
        }
    }

    public func handleDeepLink(_ url: URL) {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased()
        else { return }
        let host = components.host?.lowercased()
        let path = url.pathComponents.filter { $0 != "/" }.map { $0.lowercased() }
        let route: [String]
        switch scheme {
        case "cookyourbooks":
            route = host.map { [$0] + path } ?? path
        case "https" where host == "cookyourbooks.app" && components.user == nil && components.port == nil:
            route = path
        default:
            return
        }
        let query = components.queryItems ?? []

        if route == ["household", "join"],
           let token = query.first(where: { $0.name == "token" || $0.name == "code" })?.value,
           !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            pendingHouseholdInviteToken = token
            pendingSharePayload = nil
            pendingSharedURL = nil
            routePendingDeepLink()
            return
        }

        guard route == ["share"] else { return }
        let mimeType = query.first(where: { $0.name == "type" })?.value?.lowercased() ?? "text/plain"
        let values = query.filter { $0.name == "url" }.compactMap(\.value)
        guard let primary = values.first, !primary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }

        let payload: SharePayload
        if mimeType == "application/pdf" || mimeType.hasPrefix("image/") {
            guard scheme == "cookyourbooks" else { return }
            let files = values.compactMap(Self.sharedImportFile)
            guard files.count == values.count else { return }
            payload = SharePayload(kind: mimeType == "application/pdf" ? .pdf : .images, value: primary, fileURLs: files)
        } else if let link = URL(string: primary), let linkScheme = link.scheme?.lowercased(),
                  ["http", "https"].contains(linkScheme), link.host != nil {
            payload = SharePayload(kind: .link, value: primary)
        } else {
            payload = SharePayload(kind: .text, value: primary)
        }
        pendingHouseholdInviteToken = nil
        pendingSharedURL = nil
        pendingSharePayload = payload
        importNavigationID = UUID()
        routePendingDeepLink()
    }

    private func routePendingDeepLink() {
        guard session != nil else { return }
        if pendingHouseholdInviteToken != nil {
            selectedSidebarItem = .household
            selectedIOSTab = .settings
        } else if pendingSharePayload != nil || pendingSharedURL != nil {
            selectedSidebarItem = .importHub
            selectedIOSTab = .importHub
        }
    }

    private nonisolated static func sharedImportFile(_ raw: String) -> URL? {
        guard let url = URL(string: raw), url.isFileURL,
              let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.app.cookyourbooks")
        else { return nil }
        let imports = container.appendingPathComponent("SharedImports", isDirectory: true).resolvingSymlinksInPath()
        let file = url.resolvingSymlinksInPath()
        guard file.deletingLastPathComponent().path == imports.path,
              (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        else { return nil }
        return file
    }
}

// MARK: - Keychain Persistence

/// Rotate credentials synchronously while preventing a retired client from
/// writing over a newer session or restoring one after sign-out.
private final class SessionPersistence: @unchecked Sendable {
    private let lock = NSLock()
    private var activeAttempt: UUID?

    func activate(_ session: AuthSession, backend: URL, attempt: UUID) {
        lock.withLock {
            activeAttempt = attempt
            KeychainSessionStore.save(session, backend: backend)
        }
    }

    func save(_ session: AuthSession, backend: URL, attempt: UUID) {
        lock.withLock {
            guard activeAttempt == attempt else { return }
            KeychainSessionStore.save(session, backend: backend)
        }
    }

    func clear() {
        lock.withLock {
            activeAttempt = nil
            KeychainSessionStore.clear()
        }
    }
}

private enum KeychainSessionStore {
    private struct StoredSession: Codable {
        let session: AuthSession
        let backend: URL
    }

    private static let logger = Logger(subsystem: "app.cookyourbooks", category: "Session")
    private static let legacyQuery: [String: String] = [
        kSecClass as String: kSecClassGenericPassword as String,
        kSecAttrService as String: "app.cookyourbooks.session",
        kSecAttrAccount as String: "primary",
    ]

    private static var query: [String: Any] {
        var query: [String: Any] = legacyQuery
        query[kSecUseDataProtectionKeychain as String] = true
        return query
    }

    @discardableResult
    static func save(_ session: AuthSession, backend: URL) -> Bool {
        guard let data = try? JSONEncoder().encode(StoredSession(session: session, backend: backend)) else { return false }
        let attrs: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        var status = SecItemUpdate(query as CFDictionary, attrs as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(attrs) { _, value in value } as CFDictionary, nil)
        }
        if status != errSecSuccess {
            logger.error("Could not store session, Keychain status \(status)")
        }
        return status == errSecSuccess
    }

    static func load(backend: URL) -> AuthSession? {
        let (status, data) = loadData(matching: query)
        #if os(macOS)
        if status == errSecItemNotFound,
           let legacyData = loadData(matching: legacyQuery).data,
           let legacy = try? JSONDecoder().decode(AuthSession.self, from: legacyData) {
            if save(legacy, backend: backend) { delete(matching: legacyQuery) }
            return legacy
        }
        #endif
        guard status == errSecSuccess, let data else { return nil }
        if let stored = try? JSONDecoder().decode(StoredSession.self, from: data) {
            return stored.session.accessToken.isEmpty || stored.backend == backend ? stored.session : nil
        }
        return try? JSONDecoder().decode(AuthSession.self, from: data)
    }

    private static func loadData(matching item: [String: Any]) -> (status: OSStatus, data: Data?) {
        var query = item
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        return (status, out as? Data)
    }

    static func clear() {
        delete(matching: query)
        #if os(macOS)
        delete(matching: legacyQuery)
        #endif
    }

    private static func delete(matching query: [String: Any]) {
        let status = SecItemDelete(query as CFDictionary)
        if status != errSecSuccess, status != errSecItemNotFound {
            logger.error("Could not clear session, Keychain status \(status)")
        }
    }
}
