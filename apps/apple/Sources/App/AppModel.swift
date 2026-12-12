import CookYourBooksData
import CookYourBooksDomain
import CookYourBooksSearch
import CookYourBooksSync
import Foundation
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

    private var observationTask: Task<Void, Never>?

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
        self.selectedShoppingRecipeIds = Set(UserDefaults.standard.stringArray(forKey: "cookyourbooks.shoppingRecipeIds") ?? [])
        installSessionRefreshHandler()
        if let restored = KeychainSessionStore.load() {
            // An expired access token is fine here: the client refreshes it before the
            // first authenticated request and reports the rotated session back to us.
            Task { await activateSession(restored) }
        }
    }

    private func persistShoppingRecipeIds() {
        UserDefaults.standard.set(Array(selectedShoppingRecipeIds), forKey: "cookyourbooks.shoppingRecipeIds")
    }

    /// Persist every rotated session (Supabase rotates refresh tokens, so a stale
    /// Keychain copy would fail its next refresh) and keep `session` current.
    private func installSessionRefreshHandler() {
        let client = supabaseClient
        let onRefresh: @Sendable (AuthSession) -> Void = { [weak self] refreshed in
            KeychainSessionStore.save(refreshed)
            Task { @MainActor [weak self] in
                guard let self, self.session?.userId == refreshed.userId else { return }
                self.session = refreshed
            }
        }
        Task { await client.setSessionRefreshHandler(onRefresh) }
    }

    public static func defaultSupabaseConfig() -> SupabaseConfig {
        let env = ProcessInfo.processInfo.environment
        let info = Bundle.main.infoDictionary ?? [:]
        let rawUrl = env["SUPABASE_URL"]
            ?? (info["SUPABASE_URL"] as? String)
            ?? "http://127.0.0.1:54421"
        let anonKey = env["SUPABASE_ANON_KEY"]
            ?? (info["SUPABASE_ANON_KEY"] as? String)
            ?? ""
        let url = URL(string: rawUrl) ?? URL(string: "http://127.0.0.1:54421")!
        return SupabaseConfig(url: url, anonKey: anonKey)
    }

    public var currentOwnerId: String {
        session?.userId ?? "local-offline"
    }

    // MARK: - Auth Lifecycle

    public func signIn(email: String, password: String) async throws {
        let newSession = try await supabaseClient.signInWithPassword(email: email, password: password)
        await activateSession(newSession)
    }

    /// Returns `true` if signed in immediately, `false` if email confirmation is required.
    public func signUp(email: String, password: String) async throws -> Bool {
        if let newSession = try await supabaseClient.signUp(email: email, password: password) {
            await activateSession(newSession)
            return true
        }
        return false
    }

    public func resetPassword(email: String) async throws {
        try await supabaseClient.resetPasswordForEmail(email)
    }

    public func refreshSession() async throws {
        let refreshed = try await supabaseClient.refreshSession()
        self.session = refreshed
        KeychainSessionStore.save(refreshed)
    }

    public func signInWithApple(idToken: String, nonce: String?) async throws {
        let newSession = try await supabaseClient.signInWithApple(idToken: idToken, nonce: nonce)
        await activateSession(newSession)
    }

    /// Starts an offline-only local workspace (great for demos or local-only cooking).
    public func continueOffline() async {
        let localSession = AuthSession(
            accessToken: "",
            refreshToken: "",
            expiresAt: .distantFuture,
            userId: "local-offline",
            email: "Local Library"
        )
        await activateSession(localSession, triggerSync: false)
    }

    public func signOut() async {
        observationTask?.cancel()
        observationTask = nil
        await supabaseClient.signOut()
        KeychainSessionStore.clear()
        session = nil
        database = nil
        repository = nil
        searchEngine = nil
        syncEngine = nil
        collectionSummaries = []
        lastSyncReport = nil
        lastSyncError = nil
        pendingOutboxCount = 0
    }

    private func activateSession(_ newSession: AuthSession, triggerSync: Bool = true) async {
        observationTask?.cancel()
        self.session = newSession
        if !newSession.accessToken.isEmpty {
            await supabaseClient.setSession(newSession)
            KeychainSessionStore.save(newSession)
        }

        do {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            let dbDir = appSupport.appendingPathComponent("CookYourBooks/Databases", isDirectory: true)
            let db = try CookYourBooksDatabase.open(directory: dbDir, accountId: newSession.userId)
            let repo = LibraryRepository(database: db)
            let search = HybridSearchEngine(repository: repo)
            let sync = SyncEngine(client: supabaseClient, repository: repo, searchEngine: search)

            self.database = db
            self.repository = repo
            self.searchEngine = search
            self.syncEngine = sync

            startObservingCollections(repo: repo, ownerId: newSession.userId)
            refreshOutboxCount()

            if triggerSync && !newSession.accessToken.isEmpty {
                await syncNow()
            }
        } catch {
            self.lastSyncError = "Database init failed: \(error.localizedDescription)"
        }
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
                self?.lastSyncError = error.localizedDescription
            }
        }
    }

    public func refreshOutboxCount() {
        pendingOutboxCount = (try? repository?.countPendingOutbox()) ?? 0
    }

    public func syncNow() async {
        guard let syncEngine, let session, !session.accessToken.isEmpty, !isSyncing else { return }
        isSyncing = true
        lastSyncError = nil
        defer {
            isSyncing = false
            refreshOutboxCount()
        }
        do {
            let report = try await syncEngine.syncNow()
            lastSyncReport = report
            if let pushError = report.pushError {
                lastSyncError = "Some changes couldn't be uploaded yet: \(pushError)"
            }
        } catch {
            lastSyncError = error.localizedDescription
        }
    }

    public func handleDeepLink(_ url: URL) {
        guard url.scheme?.lowercased() == "cookyourbooks" else { return }
        let host = url.host?.lowercased() ?? ""
        let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let queryItems = comps?.queryItems ?? []

        if host == "household" || url.path.lowercased().contains("/household/join") {
            if let token = queryItems.first(where: { $0.name == "token" || $0.name == "code" })?.value, !token.isEmpty {
                pendingHouseholdInviteToken = token
                selectedSidebarItem = .household
                selectedIOSTab = .settings
                return
            }
        }

        if host == "share" {
            let mimeType = queryItems.first(where: { $0.name == "type" })?.value ?? "text/plain"
            let rawValues = queryItems.filter { $0.name == "url" }.compactMap(\.value)
            let primary = rawValues.first ?? ""
            if mimeType == "application/pdf", let fileURL = URL(string: primary) {
                pendingSharePayload = SharePayload(kind: .pdf, value: primary, fileURLs: [fileURL])
            } else if mimeType.hasPrefix("image/") {
                let urls = rawValues.compactMap { URL(string: $0) }
                pendingSharePayload = SharePayload(kind: .images, value: primary, fileURLs: urls)
            } else if primary.lowercased().hasPrefix("http://") || primary.lowercased().hasPrefix("https://") {
                pendingSharePayload = SharePayload(kind: .link, value: primary)
                pendingSharedURL = URL(string: primary)
            } else if !primary.isEmpty {
                pendingSharePayload = SharePayload(kind: .text, value: primary)
            }
            selectedSidebarItem = .importHub
            selectedIOSTab = .importHub
            return
        }

        pendingSharedURL = url
        selectedSidebarItem = .importHub
        selectedIOSTab = .importHub
    }
}

// MARK: - Keychain Persistence

private enum KeychainSessionStore {
    private static let service = "app.cookyourbooks.session"
    private static let account = "primary"

    static func save(_ session: AuthSession) {
        guard let data = try? JSONEncoder().encode(session) else { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
        var attrs = query
        attrs[kSecValueData as String] = data
        SecItemAdd(attrs as CFDictionary, nil)
    }

    static func load() -> AuthSession? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data
        else { return nil }
        return try? JSONDecoder().decode(AuthSession.self, from: data)
    }

    static func clear() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}
