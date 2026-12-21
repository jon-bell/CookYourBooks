import CookYourBooksData
import CookYourBooksDomain
import CookYourBooksSearch
import CookYourBooksSync
import Foundation
import Network
import Observation
import OSLog
import Security

/// Root `@Observable` coordinator for both iOS and macOS.
///
/// Owns:
/// - Keychain-persisted `AuthSession`
/// - Per-account GRDB WAL `CookYourBooksDatabase`
/// - Live `ValueObservation` subscription on `collectionSummaries`
/// - `HybridSearchEngine` (with the `embed-query` gte-small embedder when signed in) and `SyncEngine`
/// - Live updates: Supabase Realtime subscription, `NWPathMonitor` reachability
///   auto-sync, and a slow foreground household poll
/// - Data-transfer metering (`TransferMeter`) and diagnostics wiring (`AppDiagnostics`)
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
    public private(set) var isOnline = true
    public private(set) var realtimeState: RealtimeSubscriber.State = .idle
    public private(set) var lastSyncFinishedAt: Date?
    /// Bumped when connectivity returns (after the embedder cooldown is reset) so a
    /// search showing literal-fallback results can re-run for semantic results.
    public private(set) var searchRecoveryRevision = 0

    public var selectedSidebarItem: SidebarItem? = .library {
        didSet {
            if oldValue != selectedSidebarItem, let item = selectedSidebarItem {
                AppDiagnostics.shared.trackRoute(Self.routeLabel(item))
            }
        }
    }
    public var selectedIOSTab: IOSTab = .library {
        didSet {
            if oldValue != selectedIOSTab { AppDiagnostics.shared.trackRoute("tab/\(selectedIOSTab)") }
        }
    }
    public var selectedShoppingRecipeIds: Set<String> = [] {
        didSet { persistShoppingRecipeIds() }
    }
    public var pendingSharedURL: URL?
    public var pendingSharePayload: SharePayload?
    public var pendingHouseholdInviteToken: String?
    public var pendingSharedRecipeId: String?
    public var pendingDeepLinkCollectionId: String?
    public var pendingDeepLinkRecipeId: String?
    /// Staged `cookyourbooks://auth/recovery` deep link captured at app level so cold launches
    /// (while session restore is still running) and signed-in/offline states never drop it.
    public var pendingPasswordRecoveryURL: URL?
    /// Shown on `AuthView` after a password reset completes while signed out.
    public var passwordRecoveryNotice: String?
    /// Re-opens a shared recipe after a signed-out user taps "Sign in to save" and completes auth.
    @ObservationIgnored private var deferredSharedRecipeIdForSignIn: String?
    public var appearanceMode: AppearanceMode = AppearanceMode.load() {
        didSet { appearanceMode.save() }
    }

    @ObservationIgnored private var observationTask: Task<Void, Never>?
    @ObservationIgnored private var sessionUpdatesTask: Task<Void, Never>?
    @ObservationIgnored private var syncTask: Task<Void, Never>?
    @ObservationIgnored private var authAttempt = UUID()
    @ObservationIgnored private let sessionPersistence = SessionPersistence()
    @ObservationIgnored private var lastSyncStartedAt: ContinuousClock.Instant?
    @ObservationIgnored private var resyncRequested = false
    @ObservationIgnored private var resyncForceReconcile = false
    @ObservationIgnored private var queryEmbedder: SupabaseQueryEmbedder?
    @ObservationIgnored private var realtime: RealtimeSubscriber?
    @ObservationIgnored private var realtimeKey: String?
    @ObservationIgnored private var realtimeGeneration: UUID?
    /// A live subscriber was torn down (backgrounding, household claim change) while the
    /// session continued: changes in the gap were never delivered, so the replacement
    /// subscriber's first join runs one forced catch-up sync.
    @ObservationIgnored private var realtimeWasInterrupted = false
    @ObservationIgnored private var householdPollTask: Task<Void, Never>?
    @ObservationIgnored private var pathMonitor: NWPathMonitor?
    @ObservationIgnored private var isForeground = true
    @ObservationIgnored private let reachability = ReachabilityFlag()
    private static let shoppingDefaultsKey = "cookyourbooks.shoppingRecipeIds"

    /// One meter for the app: every client's transport reports into it, but it only
    /// counts while a sync cycle has its window open.
    nonisolated static let transferMeter = TransferMeter()
    /// Foreground re-pull cadence for co-members' content (no per-row realtime signal
    /// reaches us for a freshly-shared back-catalog) and the fallback when realtime is down.
    static let householdPollInterval: Duration = .seconds(90)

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
        case multicook
        case cookingTracker
        case importHub
        case activity
        case household
        case settings
        case collection(String)
    }

    public init(config: SupabaseConfig = AppModel.defaultSupabaseConfig()) {
        self.supabaseClient = Self.makeClient(config: config)
        startMonitoringReachability()
        if let restored = KeychainSessionStore.load(backend: config.url) {
            isRestoringSession = true
            Task { [weak self] in
                guard let self else { return }
                defer { self.isRestoringSession = false }
                do {
                    let client = Self.makeClient(config: config, session: restored.accessToken.isEmpty ? nil : restored)
                    try await self.activateSession(restored, client: client, attempt: self.authAttempt, restoring: true)
                } catch is CancellationError {
                    return
                } catch {
                    self.sessionSetupError = error.localizedDescription
                    AppDiagnostics.shared.recordError(error, context: "session restore")
                }
            }
        }
    }

    /// Every client meters its traffic so sync cycles can report bytes to `/data-usage`.
    static func makeClient(config: SupabaseConfig, session: AuthSession? = nil) -> SupabaseClient {
        SupabaseClient(
            config: config,
            transport: MeteredHTTPTransport(wrapping: URLSessionHTTPTransport(), meter: transferMeter),
            session: session
        )
    }

    private static func routeLabel(_ item: SidebarItem) -> String {
        switch item {
        case .collection: "collection"
        default: String(describing: item)
        }
    }

    private func persistShoppingRecipeIds() {
        guard let ownerId = session?.userId else { return }
        UserDefaults.standard.set(selectedShoppingRecipeIds.sorted(), forKey: "\(Self.shoppingDefaultsKey).\(ownerId)")
    }

    /// Adds a recipe to the most recent active Multicook session (or starts a new one).
    @discardableResult
    public func quickAddToMulticook(
        recipeId: String,
        recipeTitle: String? = nil,
        scaleFactor: Double = 1.0
    ) -> MulticookSession? {
        guard let repo = repository else { return nil }
        let ownerId = currentOwnerId
        let all = (try? repo.listMulticookSessions(ownerId: ownerId)) ?? []
        let active = all.first { $0.status == .active && $0.ownerId == ownerId && $0.sharedWithHouseholdId == nil }
        let updated: MulticookSession
        if let active {
            updated = active.addingRecipe(recipeId, scaleFactor: scaleFactor)
        } else {
            let title = recipeTitle.map { "\($0) + …" } ?? "Quick Multicook"
            updated = MulticookSession(
                ownerId: ownerId,
                title: title,
                status: .active,
                recipes: [MulticookRecipeEntry(recipeId: recipeId, scaleFactor: scaleFactor, colorIndex: 0)]
            )
        }
        try? repo.saveMulticookSession(updated, ownerId: ownerId)
        syncCookingChanges()
        return updated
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

    /// Claim the auth attempt *before* an external browser flow (Google OAuth) opens, so a
    /// sign-in, sign-out or offline switch that completes while the browser is up
    /// supersedes it — a stale callback can then never replace the newer session.
    public func beginExternalAuthAttempt() -> UUID {
        let attempt = UUID()
        authAttempt = attempt
        sessionSetupError = nil
        return attempt
    }

    public func signInWithGoogle(authCode: String, codeVerifier: String, attempt: UUID) async throws {
        // Checked before the (single-use) code is exchanged, and again on activation.
        guard authAttempt == attempt else { throw CancellationError() }
        _ = try await authenticate(attempt: attempt) { client in
            try await client.exchangeCodeForSession(authCode: authCode, codeVerifier: codeVerifier)
        }
    }

    /// Remember a shared recipe id while dismissing `SharedRecipeView` to show `AuthView`
    /// so it automatically re-opens once the user signs in. From an offline workspace
    /// (which `RootView` would keep showing), close that workspace so `AuthView` appears —
    /// keeping the deferred id, which is consumed only by an authenticated activation.
    public func deferSharedRecipeForSignIn(_ recipeId: String) {
        pendingSharedRecipeId = nil
        if session?.accessToken.isEmpty == true {
            authAttempt = UUID()
            supabaseClient = Self.makeClient(config: supabaseClient.config)
            resetWorkspace()
            sessionSetupError = nil
            // Otherwise a relaunch would restore the offline workspace instead of AuthView.
            // The local library itself stays on disk under its own account file.
            sessionPersistence.clear()
        }
        deferredSharedRecipeIdForSignIn = recipeId
    }

    private func authenticate(
        attempt existing: UUID? = nil,
        _ signIn: (SupabaseClient) async throws -> AuthSession?
    ) async throws -> Bool {
        let attempt: UUID
        if let existing {
            guard authAttempt == existing else { throw CancellationError() }
            attempt = existing
        } else {
            attempt = UUID()
            authAttempt = attempt
        }
        sessionSetupError = nil
        let client = Self.makeClient(config: supabaseClient.config)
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
            let client = Self.makeClient(config: supabaseClient.config)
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
        supabaseClient = Self.makeClient(config: client.config)
        resetWorkspace()
        sessionSetupError = nil
        pendingSharedURL = nil
        pendingSharePayload = nil
        pendingHouseholdInviteToken = nil
        pendingSharedRecipeId = nil
        pendingDeepLinkCollectionId = nil
        pendingDeepLinkRecipeId = nil
        deferredSharedRecipeIdForSignIn = nil
        sessionPersistence.clear()
        await client.signOut()
        await runningSync?.value
    }

    private func resetWorkspace() {
        if session != nil {
            // Tearing down an account's workspace: its logs, breadcrumbs and last search
            // must never ride along in the next account's feedback / sync-debug export.
            // Bumps the diagnostics generation so late writes from this session drop.
            AppDiagnostics.shared.clear()
        }
        realtimeWasInterrupted = false
        observationTask?.cancel()
        observationTask = nil
        sessionUpdatesTask?.cancel()
        sessionUpdatesTask = nil
        syncTask?.cancel()
        syncTask = nil
        stopLiveUpdates()
        queryEmbedder = nil
        resyncRequested = false
        resyncForceReconcile = false
        if session != nil { SentryTelemetry.setUser(id: nil) }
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
        lastSyncFinishedAt = nil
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
        // Signed-in sessions embed queries server-side (gte-small via `embed-query`);
        // the engine degrades to literal FTS5 whenever that's offline/slow/undeployed.
        let embedder = newSession.accessToken.isEmpty ? nil : SupabaseQueryEmbedder(client: client)
        let search = HybridSearchEngine(
            repository: repo,
            embedder: embedder.map { ReachabilityGatedEmbedder(inner: $0, reachability: reachability) }
        )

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
        queryEmbedder = embedder
        if !newSession.accessToken.isEmpty {
            syncEngine = SyncEngine(client: client, repository: repo, searchEngine: search, transferMeter: Self.transferMeter)
        }
        session = newSession
        SentryTelemetry.setUser(id: newSession.accessToken.isEmpty ? nil : newSession.userId)
        AppDiagnostics.shared.logSync(.info, "session activated", data: [
            "restoring": String(restoring),
            "offline": String(newSession.accessToken.isEmpty),
            "householdClaim": String(newSession.householdId != nil),
        ])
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
        if client === supabaseClient {
            startSync()
            startLiveUpdates()
        }
    }

    private func publishRefreshedSession(_ refreshed: AuthSession) {
        guard session?.userId == refreshed.userId, session != refreshed else { return }
        let householdChanged = session?.householdId != refreshed.householdId
        session = refreshed
        if householdChanged {
            // The JWT household claim moved: re-subscribe with the new household bindings.
            AppDiagnostics.shared.logSync(.info, "household claim changed")
            if realtime != nil {
                // The replacement subscriber's first join catches up (forced sync).
                realtimeWasInterrupted = true
                startRealtime()
            }
        } else if let realtime {
            let token = refreshed.accessToken
            Task { await realtime.updateAccessToken(token) }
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
                if !Task.isCancelled { self?.lastSyncError = error.localizedDescription }
            }
        }
    }

    public func refreshOutboxCount() {
        pendingOutboxCount = (try? repository?.countPendingOutbox()) ?? 0
    }

    /// Run a sync and wait for it. If a cycle is already running it may have drained the
    /// outbox before the caller's write was queued, so queue a follow-up and wait for
    /// *that* cycle too — a post-mutation save is never left unuploaded.
    public func syncNow() async {
        let client = supabaseClient
        guard let running = syncTask else {
            startSync()
            await syncTask?.value
            return
        }
        requestSync()
        await running.value
        guard client === supabaseClient else { return }
        if syncTask == nil, resyncRequested {
            // The follow-up was held (backgrounded); an explicit request runs it anyway.
            let force = resyncForceReconcile
            resyncRequested = false
            resyncForceReconcile = false
            startSync(forceReconcile: force)
        }
        guard client === supabaseClient else { return }
        await syncTask?.value
    }

    func syncOnForeground() {
        if let lastSyncStartedAt, lastSyncStartedAt.duration(to: .now) < .seconds(60) { return }
        startSync()
    }

    /// Start a sync now, or — if one is already running — queue exactly one follow-up
    /// so a change signalled mid-cycle (realtime, reachability, poll) is never dropped.
    private func requestSync(forceReconcile: Bool = false) {
        guard syncEngine != nil, session?.accessToken.isEmpty == false else { return }
        if syncTask != nil {
            resyncRequested = true
            resyncForceReconcile = resyncForceReconcile || forceReconcile
            return
        }
        startSync(forceReconcile: forceReconcile)
    }

    private func startSync(forceReconcile: Bool = false) {
        guard syncTask == nil, let syncEngine, canSync else { return }
        isSyncing = true
        lastSyncError = nil
        lastSyncStartedAt = .now
        let client = supabaseClient
        let diagnosticsGeneration = AppDiagnostics.shared.sessionGeneration
        AppDiagnostics.shared.logSync(.info, "cycle start", data: forceReconcile ? ["forceReconcile": "true"] : [:])
        syncTask = Task { [weak self] in
            defer {
                if let self, client === self.supabaseClient {
                    self.syncTask = nil
                    self.isSyncing = false
                    self.lastSyncFinishedAt = Date()
                    self.refreshOutboxCount()
                    // Backgrounded: keep the request (and its reconcile flag) for
                    // `appDidBecomeActive()` rather than starting a cycle in the background.
                    if self.resyncRequested, self.isForeground {
                        let force = self.resyncForceReconcile
                        self.resyncRequested = false
                        self.resyncForceReconcile = false
                        self.startSync(forceReconcile: force)
                    }
                }
            }
            do {
                let report = try await syncEngine.syncNow(forceReconcile: forceReconcile)
                guard let self, !Task.isCancelled, client === self.supabaseClient else { return }
                self.lastSyncReport = report
                AppDiagnostics.shared.logSyncCycle(report, generation: diagnosticsGeneration)
                if let pushError = report.pushError {
                    self.lastSyncError = "Some changes couldn't be uploaded yet: \(AppDiagnostics.sanitizeErrorMessage(pushError))"
                }
            } catch {
                guard let self, !Task.isCancelled, client === self.supabaseClient else { return }
                if error is CancellationError { return }
                // Sanitized: a raw `SupabaseError.httpError` carries the response body,
                // and `lastSyncError` flows into Sync Debug exports and Sentry context.
                let sanitized = AppDiagnostics.sanitizeError(error)
                self.lastSyncError = sanitized
                AppDiagnostics.shared.logSync(.error, "cycle failed", data: [
                    "error": sanitized,
                    "online": String(self.isOnline),
                ], generation: diagnosticsGeneration)
                AppDiagnostics.shared.track("sync.failed")
            }
        }
    }

    // MARK: - Live updates (realtime, reachability, household poll)

    /// Foreground: realtime channel + household poll. Called on session activation,
    /// on `scenePhase == .active`, and when the network comes back.
    private func startLiveUpdates() {
        guard isForeground, let session, !session.accessToken.isEmpty else { return }
        startRealtime()
        startHouseholdPoll()
    }

    private func stopLiveUpdates() {
        stopRealtime()
        householdPollTask?.cancel()
        householdPollTask = nil
    }

    func appDidBecomeActive() {
        isForeground = true
        AppDiagnostics.shared.track("app.active")
        if resyncRequested, syncTask == nil {
            // A follow-up held while backgrounded runs now, ahead of the 60s throttle.
            let force = resyncForceReconcile
            resyncRequested = false
            resyncForceReconcile = false
            startSync(forceReconcile: force)
        } else {
            syncOnForeground()
        }
        startLiveUpdates()
    }

    func appDidEnterBackground() {
        isForeground = false
        AppDiagnostics.shared.track("app.background")
        // Changes made while we're away never reach a stopped channel; the replacement
        // subscriber catches up on its first join (bypassing the foreground throttle).
        if realtime != nil { realtimeWasInterrupted = true }
        stopLiveUpdates()
    }

    /// Drop and re-open the realtime channel (Sync Debug "Reconnect").
    func restartRealtime() {
        stopRealtime()
        startLiveUpdates()
    }

    private func startRealtime() {
        guard let session, !session.accessToken.isEmpty else {
            stopRealtime()
            return
        }
        let key = "\(session.userId)|\(session.householdId ?? "")"
        if realtime != nil, realtimeKey == key { return }
        stopRealtime()
        let client = supabaseClient
        let generation = UUID()
        let subscriber = RealtimeSubscriber(
            config: client.config,
            ownerId: session.userId,
            householdId: session.householdId,
            tokenProvider: { try await client.validSession().accessToken },
            onStateChange: { [weak self] state in
                Task { @MainActor in self?.handleRealtimeState(state, generation: generation) }
            },
            onChanges: { [weak self] batch in
                await self?.handleRealtimeBatch(batch, generation: generation)
            }
        )
        realtime = subscriber
        realtimeKey = key
        realtimeGeneration = generation
        Task { await subscriber.start() }
    }

    private func stopRealtime() {
        if let realtime {
            Task { await realtime.stop() }
        }
        realtime = nil
        realtimeKey = nil
        realtimeGeneration = nil
        realtimeState = .idle
    }

    private func handleRealtimeState(_ state: RealtimeSubscriber.State, generation: UUID) {
        guard realtimeGeneration == generation else { return }
        realtimeState = state
        switch state {
        case .subscribed:
            AppDiagnostics.shared.logSync(.info, "realtime subscribed")
            if realtimeWasInterrupted {
                realtimeWasInterrupted = false
                AppDiagnostics.shared.logSync(.info, "realtime catch-up after interruption")
                requestSync(forceReconcile: true)
            }
        case .reconnecting(let attempt, let delay):
            AppDiagnostics.shared.logSync(.info, "realtime reconnecting", data: [
                "attempt": String(attempt), "delayS": String(format: "%.1f", delay),
            ])
        default:
            break
        }
    }

    private func handleRealtimeBatch(_ batch: RealtimeChangeBatch, generation: UUID) async {
        guard realtimeGeneration == generation, isForeground,
              let repo = repository, let ownerId = session?.userId else { return }
        let client = supabaseClient
        AppDiagnostics.shared.logSync(.info, "realtime changes", data: [
            "count": String(batch.changes.count),
            "tables": batch.tables.sorted().joined(separator: ","),
            "resubscribed": String(batch.resubscribed),
            "forceReconcile": String(batch.forceReconcile),
        ])
        // A recipe DELETE is unfiltered (PK-only payload); only act on rows we mirror.
        // Keyset pulls never see deletes, so force the reconcile pass for those — and
        // whenever the subscriber dropped events on overflow (the DELETE may be among them).
        let forceReconcile = batch.forceReconcile
            || batch.deletedRecipeIds.contains { (try? repo.containsRecipe(id: $0)) == true }
        let relevant = batch.resubscribed || forceReconcile || batch.householdMembershipChanged
            || batch.changes.contains { !($0.table == "recipes" && $0.type == "DELETE") }
        guard relevant else { return }
        if batch.householdMembershipChanged {
            // Membership / sharing changed: full household re-pull (a fresh share's
            // back-catalog has old updated_at) under a refreshed household claim.
            try? repo.resetHouseholdWatermarks(ownerId: ownerId)
            try? await refreshSession()
            // The suspension may have retired this subscriber (backgrounding, a new
            // session, a reconnect). If the refresh moved the household claim, the
            // replacement subscriber's first join runs the catch-up sync instead.
            guard client === supabaseClient, isForeground, realtimeGeneration == generation,
                  session?.userId == ownerId else { return }
        }
        requestSync(forceReconcile: forceReconcile)
    }

    private func startHouseholdPoll() {
        householdPollTask?.cancel()
        householdPollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: AppModel.householdPollInterval)
                guard !Task.isCancelled, let self else { return }
                guard self.isOnline, self.isForeground else { continue }
                // Co-members' content has no reliable per-row signal; and if realtime is
                // down, this poll is the only thing keeping the library fresh.
                if self.session?.householdId != nil || self.realtimeState != .subscribed {
                    self.requestSync()
                }
            }
        }
    }

    private func startMonitoringReachability() {
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = Self.makePathHandler { [weak self] online in
            Task { @MainActor in self?.handleReachability(online: online) }
        }
        monitor.start(queue: DispatchQueue(label: "app.cookyourbooks.reachability", qos: .utility))
        pathMonitor = monitor
    }

    /// Built outside the main actor so the handler NWPathMonitor calls on its own
    /// queue isn't inferred as main-actor-isolated.
    private nonisolated static func makePathHandler(
        _ sink: @escaping @Sendable (Bool) -> Void
    ) -> @Sendable (NWPath) -> Void {
        { path in sink(path.status == .satisfied) }
    }

    private func handleReachability(online: Bool) {
        reachability.set(online)
        guard online != isOnline else { return }
        isOnline = online
        AppDiagnostics.shared.logSync(online ? .info : .warn, online ? "network online" : "network offline")
        guard online else { return }
        if let queryEmbedder {
            Task { [weak self] in
                await queryEmbedder.resetCooldown()
                // Only after the reset, so the re-run search isn't failed fast again.
                guard let self, self.queryEmbedder === queryEmbedder else { return }
                self.searchRecoveryRevision += 1
            }
        }
        guard isForeground else { return }
        requestSync()
        // Skip the realtime backoff wait: reconnect right away.
        restartRealtime()
    }

    public func handleDeepLink(_ url: URL) {
        if PasswordRecovery.handles(url) {
            pendingPasswordRecoveryURL = url
            return
        }
        guard let parsed = DeepLinkRoute(url: url) else { return }
        switch parsed {
        case .householdInvite(let token):
            pendingHouseholdInviteToken = token
            pendingSharePayload = nil
            pendingSharedURL = nil
            pendingSharedRecipeId = nil
            routePendingDeepLink()

        case .sharedRecipe(let recipeId):
            // Works both signed-in and signed-out (RLS admits public collections).
            pendingSharedRecipeId = recipeId
            deferredSharedRecipeIdForSignIn = nil

        case .collection(let collectionId):
            pendingDeepLinkCollectionId = collectionId
            pendingDeepLinkRecipeId = nil
            routePendingDeepLink()

        case .recipe(let collectionId, let recipeId):
            pendingDeepLinkCollectionId = collectionId
            pendingDeepLinkRecipeId = recipeId
            routePendingDeepLink()

        case .share(let mimeType, let values):
            guard let primary = values.first, !primary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            let scheme = url.scheme?.lowercased()
            let payload: SharePayload
            if mimeType == "application/pdf" || mimeType.hasPrefix("image/") {
                guard scheme == DeepLinkRoute.appScheme else { return }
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
    }

    private func routePendingDeepLink() {
        guard let session else { return }
        // "Sign in to view" is for an authenticated account: an offline workspace keeps it pending.
        if !session.accessToken.isEmpty, let deferred = deferredSharedRecipeIdForSignIn {
            deferredSharedRecipeIdForSignIn = nil
            pendingSharedRecipeId = deferred
        }
        if pendingHouseholdInviteToken != nil {
            selectedSidebarItem = .household
            selectedIOSTab = .settings
        } else if pendingSharePayload != nil || pendingSharedURL != nil {
            selectedSidebarItem = .importHub
            selectedIOSTab = .importHub
        } else if let collectionId = pendingDeepLinkCollectionId {
            selectedSidebarItem = .collection(collectionId)
            selectedIOSTab = .library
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

// MARK: - Reachability-gated embedder

/// Lock-protected online flag readable from any isolation domain.
final class ReachabilityFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var online = true
    var isOnline: Bool { lock.withLock { online } }
    func set(_ value: Bool) { lock.withLock { online = value } }
}

/// Fails fast while the device is offline, so a search typed on a plane goes straight
/// to the literal FTS5 fallback instead of waiting out the embedder's timeout.
private struct ReachabilityGatedEmbedder: QueryEmbedder {
    let inner: SupabaseQueryEmbedder
    let reachability: ReachabilityFlag

    func embed(_ text: String) async throws -> [Float] {
        guard reachability.isOnline else { throw QueryEmbedderError.unavailable("offline") }
        return try await inner.embed(text)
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
