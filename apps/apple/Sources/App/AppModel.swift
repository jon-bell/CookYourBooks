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
    public var selectedShoppingRecipeIds: Set<String> = []
    public var pendingSharedURL: URL?

    private var observationTask: Task<Void, Never>?

    public enum SidebarItem: Hashable, Sendable {
        case library
        case allRecipes
        case starred
        case recentlyViewed
        case search
        case shoppingList
        case cookingTracker
        case importHub
        case settings
        case collection(String)
    }

    public init(config: SupabaseConfig = AppModel.defaultSupabaseConfig()) {
        self.supabaseClient = SupabaseClient(config: config)
        installSessionRefreshHandler()
        if let restored = KeychainSessionStore.load() {
            // An expired access token is fine here: the client refreshes it before the
            // first authenticated request and reports the rotated session back to us.
            Task { await activateSession(restored) }
        }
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
        pendingSharedURL = url
        selectedSidebarItem = .importHub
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
