#if CYB_SCREENSHOT_MODE
import CookYourBooksData
import CookYourBooksDomain
import CookYourBooksSync
import Foundation
import Observation
import SwiftUI

/// Automated App Store screenshot driver for `scripts/ios-screenshots/capture.mjs`.
///
/// Compiled **only** when `CYB_SCREENSHOT_MODE` is passed to `xcodebuild` — normal
/// Debug, TestFlight, and App Store builds compile none of this code.
///
/// Protocol with the host control server (`CYB_SCREENSHOT_CONTROL_URL`):
///   - `GET  /script`         → `{ email, password, steps }`
///   - `POST /log`            → `{ msg }`
///   - `POST /shot`           → `{ name }` (host runs `xcrun simctl io screenshot`)
///   - `POST /done`           → `{ ok, error? }`
///   - `GET  /corpus/<book>`  → corpus book metadata + recipe page paths
///   - `GET  /asset/<path>`   → raw JPEG bytes for a corpus page
@Observable
@MainActor
final class ScreenshotDriver {
    enum Screen: Equatable {
        case loading
        case allRecipes
        case library
        case recipe(String)
        /// Recipe detail for the AI-cover flow; `generate` starts the real
        /// "Generate AI Cover" action as the view appears.
        case coverRecipe(id: String, generate: Bool)
        case cookMode(Recipe)
        case search(String)
        case shopping
        case scanPages(pages: [ImportPreparedPage], name: String, collectionId: String?)
        case importBatch(batchId: String, batch: ImportBatch?, revision: Int)
        case importReview(item: ImportItem, batch: ImportBatch?, attempts: [ImportItemAttempt])
    }

    var screen: Screen = .loading
    var selectedTab: AppModel.IOSTab = .library
    private(set) var isActive: Bool

    private let controlURL: URL?
    private var started = false
    private var importState = ImportState()
    private var coverState = CoverState()

    private struct CoverState {
        var recipeId: String?
        var heroId: String?
    }

    private struct ImportState {
        var collectionId: String?
        var bookTitle: String?
        var preparedPages: [ImportPreparedPage] = []
        var batchId: String?
        var batch: ImportBatch?
    }

    init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        if let raw = environment["CYB_SCREENSHOT_CONTROL_URL"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty,
           let url = URL(string: raw) {
            self.controlURL = url
            self.isActive = true
        } else {
            self.controlURL = nil
            self.isActive = false
        }
    }

    func startIfNeeded(model: AppModel) {
        guard isActive, !started, let controlURL else { return }
        started = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.run(model: model, baseURL: controlURL)
        }
    }

    // MARK: - Main loop

    private func run(model: AppModel, baseURL: URL) async {
        let client = HostClient(baseURL: baseURL)
        do {
            model.appearanceMode = .light
            let script = try await client.fetchScript()
            await client.log("native driver connected (\(script.steps.count) steps)")

            // Sign in as the demo account, clearing any stale simulator session first.
            if model.session?.email?.lowercased() != script.email.lowercased() {
                if model.session != nil {
                    await model.signOut()
                }
                await client.log("signing in as \(script.email)")
                var lastSignInError: Error?
                for attempt in 1...3 {
                    do {
                        try await model.signIn(email: script.email, password: script.password)
                        lastSignInError = nil
                        break
                    } catch {
                        lastSignInError = error
                        await client.log("sign-in attempt \(attempt) failed: \(error.localizedDescription)")
                        if attempt < 3 {
                            try await Task.sleep(for: .seconds(attempt * 3))
                        }
                    }
                }
                if let lastSignInError { throw lastSignInError }
            }

            // Wait for the first sync cycle to hydrate local SQLite.
            await waitForInitialSync(model: model, client: client)

            var chosenRecipeId: String?

            for step in script.steps {
                coverState.heroId = chosenRecipeId
                if let action = step.doAction {
                    let ok = try await runImportAction(action, step: step, model: model, client: client)
                    if !ok {
                        await client.log("skipping \(step.shot ?? action)")
                        continue
                    }
                } else if let path = step.path {
                    let ok = try await navigate(
                        path: path,
                        chosenRecipeId: &chosenRecipeId,
                        model: model,
                        client: client
                    )
                    if !ok {
                        await client.log("skipping \(step.shot ?? path)")
                        continue
                    }
                }

                if let shot = step.shot, !shot.isEmpty {
                    let settleMs = step.settleMs ?? 4000
                    try await Task.sleep(for: .milliseconds(settleMs))
                    try await client.shot(name: shot)
                }
            }

            await client.done(ok: true, error: nil)
        } catch {
            await client.log("driver error: \(error.localizedDescription)")
            await client.done(ok: false, error: error.localizedDescription)
        }
    }

    private func waitForInitialSync(model: AppModel, client: HostClient) async {
        // Wait for session setup to create repository + start initial sync.
        for _ in 0..<60 {
            if model.repository != nil { break }
            try? await Task.sleep(for: .milliseconds(250))
        }
        try? await model.waitForCurrentSync()
        if model.collectionSummaries.isEmpty && model.canSync {
            await model.syncNow()
        }
        try? await Task.sleep(for: .milliseconds(800))
        let count = (try? model.repository?.listAllRecipeCards(ownerId: model.currentOwnerId, hasContentOnly: true, limit: 500).count) ?? 0
        await client.log("library hydrated: \(model.collectionSummaries.count) collections, \(count) recipes")
    }

    // MARK: - Route navigation

    private func navigate(
        path: String,
        chosenRecipeId: inout String?,
        model: AppModel,
        client: HostClient
    ) async throws -> Bool {
        if path == "/" || path == "/recipes" {
            selectedTab = .library
            screen = .allRecipes
            return true
        }
        if path == "/library" {
            selectedTab = .library
            screen = .library
            return true
        }
        if path.hasPrefix("/search") {
            let q = extractQueryParam(from: path, name: "q") ?? "chicken"
            selectedTab = .search
            screen = .search(q)
            return true
        }
        if path == "/shopping" {
            seedShoppingRecipesIfEmpty(model: model)
            selectedTab = .cook
            screen = .shopping
            return true
        }
        if path == "{recipe}" {
            guard let id = pickDemoRecipeId(existing: chosenRecipeId, model: model) else {
                await client.log("no demo recipe available for {recipe}")
                return false
            }
            chosenRecipeId = id
            selectedTab = .library
            screen = .recipe(id)
            return true
        }
        if path == "{recipe}/cook" {
            guard let id = pickDemoRecipeId(existing: chosenRecipeId, model: model),
                  let loaded = try model.repository?.fetchRecipe(id: id) else {
                await client.log("no recipe body available for {recipe}/cook")
                return false
            }
            chosenRecipeId = id
            screen = .cookMode(loaded.recipe)
            return true
        }
        await client.log("unhandled route \(path)")
        return false
    }

    private func pickDemoRecipeId(existing: String?, model: AppModel) -> String? {
        if let existing, (try? model.repository?.fetchRecipe(id: existing)) != nil {
            return existing
        }
        guard let repo = model.repository,
              let cards = try? repo.listAllRecipeCards(
                  ownerId: model.currentOwnerId,
                  hasContentOnly: true,
                  limit: 200
              ) else {
            return nil
        }
        // Prefer a recipe with a cover image and full body (ingredients + instructions).
        let ranked = cards.sorted { a, b in
            let aCover = (a.coverImagePath?.isEmpty == false)
            let bCover = (b.coverImagePath?.isEmpty == false)
            if aCover != bCover { return aCover }
            if a.starred != b.starred { return a.starred }
            return a.title.localizedCaseInsensitiveCompare(b.title) == .orderedAscending
        }
        for card in ranked {
            if let loaded = try? repo.fetchRecipe(id: card.id),
               !loaded.recipe.ingredients.isEmpty,
               !loaded.recipe.instructions.isEmpty {
                return card.id
            }
        }
        return ranked.first?.id
    }

    private func seedShoppingRecipesIfEmpty(model: AppModel) {
        guard model.selectedShoppingRecipeIds.isEmpty,
              let repo = model.repository,
              let cards = try? repo.listAllRecipeCards(
                  ownerId: model.currentOwnerId,
                  hasContentOnly: true,
                  limit: 20
              ) else {
            return
        }
        let ids = cards.prefix(3).map(\.id)
        if !ids.isEmpty {
            model.selectedShoppingRecipeIds = Set(ids)
        }
    }

    private func extractQueryParam(from path: String, name: String) -> String? {
        guard let comps = URLComponents(string: "https://cookyourbooks.app\(path)") else { return nil }
        return comps.queryItems?.first(where: { $0.name == name })?.value
    }

    // MARK: - Import flow

    private func runImportAction(
        _ action: String,
        step: ScreenshotStep,
        model: AppModel,
        client: HostClient
    ) async throws -> Bool {
        switch action {
        case "import-select":
            return try await importSelect(step: step, model: model, client: client)
        case "import-start":
            return try await importStart(model: model, client: client)
        case "import-wait":
            return try await importWait(model: model, client: client)
        case "import-item":
            return try await importItem(model: model, client: client)
        case "import-recipe":
            return try await importRecipe(model: model, client: client)
        case "cover-generate":
            return try await coverGenerate(step: step, model: model, client: client)
        case "cover-wait":
            return try await coverWait(model: model, client: client)
        default:
            await client.log("unknown import action \(action)")
            return false
        }
    }

    private func importSelect(step: ScreenshotStep, model: AppModel, client: HostClient) async throws -> Bool {
        guard let bookId = step.book else { return false }
        let book: CorpusBook
        do {
            book = try await client.fetchCorpusBook(id: bookId)
        } catch {
            await client.log("no demo corpus for \(bookId) (\(error.localizedDescription))")
            return false
        }

        let recipes: [CorpusRecipe]
        if let filter = step.recipes, !filter.isEmpty {
            let wanted = Set(filter)
            recipes = book.recipes.filter { wanted.contains($0.slug) }
        } else {
            recipes = book.recipes
        }
        guard !recipes.isEmpty else { return false }

        let collectionId = try ensureCollection(book: book, model: model)
        var prepared: [ImportPreparedPage] = []
        for recipe in recipes {
            for (idx, assetPath) in recipe.pages.enumerated() {
                let jpegData = try await client.fetchAsset(path: assetPath)
                if var page = ImportImageProcessor.prepare(imageData: jpegData) {
                    page.joinsPrevious = idx > 0
                    prepared.append(page)
                }
            }
        }
        guard !prepared.isEmpty else { return false }

        importState = ImportState(
            collectionId: collectionId,
            bookTitle: book.title,
            preparedPages: prepared,
            batchId: nil,
            batch: nil
        )
        await client.log("import-select: \(prepared.count) page(s) from \(book.id)")
        selectedTab = .importHub
        screen = .scanPages(pages: prepared, name: book.title, collectionId: collectionId)
        return true
    }

    private func importStart(model: AppModel, client: HostClient) async throws -> Bool {
        guard !importState.preparedPages.isEmpty else { return false }
        guard let config = try await model.supabaseClient.effectiveOcrConfigWithDeviceFallback(),
              config.isConfigured else {
            await client.log("import-start: demo account has no OCR key configured")
            return false
        }

        let input = ImportBatchUploadInput(
            ownerId: model.currentOwnerId,
            name: importState.bookTitle ?? "Demo Import",
            targetCollectionId: importState.collectionId,
            config: config,
            sourceKind: .images,
            pages: importState.preparedPages.map(\.upload),
            kick: true,
            awaitGrouping: false
        )
        let uploaded = try await model.supabaseClient.uploadImportBatch(input)
        let batch = try? await model.supabaseClient.fetchImportBatch(id: uploaded.batchId)
        importState.batchId = uploaded.batchId
        importState.batch = batch
        await client.log("import-start: batch \(uploaded.batchId) (\(uploaded.itemIds.count) items)")

        selectedTab = .importHub
        screen = .importBatch(batchId: uploaded.batchId, batch: batch, revision: 0)
        // Allow thumbnails to render while OCR is still processing.
        try await Task.sleep(for: .milliseconds(2000))
        return true
    }

    private func importWait(model: AppModel, client: HostClient) async throws -> Bool {
        guard let batchId = importState.batchId else { return false }
        let deadline = Date().addingTimeInterval(15 * 60)
        var latestItems: [ImportItem] = []

        while Date() < deadline {
            latestItems = try await model.supabaseClient.listImportItems(batchId: batchId)
            if !latestItems.isEmpty && latestItems.allSatisfy({ !$0.status.isInFlight }) {
                break
            }
            try await Task.sleep(for: .seconds(3))
        }

        let batch = try? await model.supabaseClient.fetchImportBatch(id: batchId)
        importState.batch = batch
        await client.log("import-wait: \(latestItems.count) item(s) finished OCR")

        selectedTab = .importHub
        screen = .importBatch(batchId: batchId, batch: batch, revision: 1)
        try await Task.sleep(for: .milliseconds(1500))
        return true
    }

    private func importItem(model: AppModel, client: HostClient) async throws -> Bool {
        guard let batchId = importState.batchId else { return false }
        let items = try await model.supabaseClient.listImportItems(batchId: batchId)
        guard let target = items.first(where: { !$0.recipeDrafts.isEmpty }) ?? items.first else {
            return false
        }
        let attempts = (try? await model.supabaseClient.listImportItemAttempts(itemIds: [target.id])) ?? []
        selectedTab = .importHub
        screen = .importReview(item: target, batch: importState.batch, attempts: attempts)
        return true
    }

    private func importRecipe(model: AppModel, client: HostClient) async throws -> Bool {
        guard let batchId = importState.batchId else { return false }
        let items = try await model.supabaseClient.listImportItems(batchId: batchId)
        if let existingId = items.flatMap(\.createdRecipeIds).first {
            await model.syncNow()
            selectedTab = .library
            screen = .recipe(existingId)
            return true
        }
        // Promote the first available draft so the screenshot shows a real imported recipe.
        if let item = items.first(where: { !$0.recipeDrafts.isEmpty }),
           let collectionId = importState.collectionId {
            let recipeId = try ImportSaver.promote(item, index: 0, model: model, collectionId: collectionId)
            selectedTab = .library
            screen = .recipe(recipeId)
            return true
        }
        return false
    }

    // MARK: - AI cover flow

    /// Open a recipe (from the step's book, never the hero recipe) and start
    /// "Generate AI Cover" on it. `cyb demo covers` gives every demo recipe a
    /// cover, so the chosen recipe's cover is cleared first to show the flow
    /// from a cover-less recipe; the worker then paints a fresh one.
    private func coverGenerate(step: ScreenshotStep, model: AppModel, client: HostClient) async throws -> Bool {
        guard let repo = model.repository,
              let cards = try? repo.listAllRecipeCards(
                  ownerId: model.currentOwnerId,
                  hasContentOnly: true,
                  limit: 500
              ) else { return false }

        var pool = cards.filter { $0.id != coverState.heroId }
        if let bookId = step.book, let book = try? await client.fetchCorpusBook(id: bookId) {
            let inBook = pool.filter { $0.collectionTitle == book.title }
            if !inBook.isEmpty { pool = inBook }
        }
        let ranked = pool.sorted { a, b in
            let aBare = (a.coverImagePath ?? "").isEmpty
            let bBare = (b.coverImagePath ?? "").isEmpty
            if aBare != bBare { return aBare }
            return a.title.localizedCaseInsensitiveCompare(b.title) == .orderedAscending
        }
        guard let card = ranked.first(where: { card in
            guard let detail = try? repo.fetchRecipeDetail(id: card.id) else { return false }
            return detail.isBodyLoaded && !detail.isHouseholdShared
                && !detail.recipe.ingredients.isEmpty && !detail.recipe.instructions.isEmpty
        }), let detail = try repo.fetchRecipeDetail(id: card.id) else {
            await client.log("cover-generate: no editable recipe")
            return false
        }

        if let path = detail.recipe.coverImagePath, !path.isEmpty {
            var fields = RecipeFields(detail.recipe)
            fields.coverImagePath = nil
            try repo.saveRecipe(fields.recipe, collectionId: detail.collectionId)
            model.refreshOutboxCount()
            // Push the cleared cover before the job is queued, so the worker's
            // stamp is the last write.
            await model.syncNow()
        }

        coverState.recipeId = card.id
        await client.log("cover-generate: \(card.title)")
        selectedTab = .library
        screen = .coverRecipe(id: card.id, generate: true)
        return true
    }

    /// Wait for the worker to stamp the new cover, then show the recipe with it.
    private func coverWait(model: AppModel, client: HostClient) async throws -> Bool {
        guard let id = coverState.recipeId, let repo = model.repository else { return false }
        let deadline = Date().addingTimeInterval(6 * 60)
        var cover: String?
        while Date() < deadline {
            try await Task.sleep(for: .seconds(10))
            await model.syncNow()
            cover = try repo.fetchRecipeDetail(id: id)?.recipe.coverImagePath
            if let cover, !cover.isEmpty { break }
        }
        guard let cover, !cover.isEmpty else {
            await client.log("cover-wait: no cover after 6 minutes")
            return false
        }
        await client.log("cover-wait: cover ready")
        screen = .coverRecipe(id: id, generate: false)
        return true
    }

    private func ensureCollection(book: CorpusBook, model: AppModel) throws -> String {
        if let existing = model.collectionSummaries.first(where: {
            $0.ownerId == model.currentOwnerId && $0.title == book.title
        }) {
            return existing.id
        }
        guard let repo = model.repository else {
            throw NSError(domain: "ScreenshotDriver", code: 1, userInfo: [NSLocalizedDescriptionKey: "Library repository not ready"])
        }
        let sourceType: SourceType = book.collection == "personal" ? .personal : .publishedBook
        let collection = RecipeCollection(
            ownerId: model.currentOwnerId,
            title: book.title,
            sourceType: sourceType,
            author: book.author,
            publicationYear: book.year
        )
        try repo.saveCollection(collection, ownerId: model.currentOwnerId)
        model.refreshOutboxCount()
        return collection.id
    }
}

// MARK: - Wire models & HTTP control client

private struct ScreenshotScript: Decodable, Sendable {
    let email: String
    let password: String
    let steps: [ScreenshotStep]
}

private struct ScreenshotStep: Decodable, Sendable {
    let shot: String?
    let path: String?
    let doAction: String?
    let book: String?
    let recipes: [String]?
    let settleMs: Int?

    enum CodingKeys: String, CodingKey {
        case shot, path, book, recipes, settleMs
        case doAction = "do"
    }
}

private struct CorpusBook: Decodable, Sendable {
    let id: String
    let title: String
    let author: String?
    let year: Int?
    let collection: String
    let recipes: [CorpusRecipe]
}

private struct CorpusRecipe: Decodable, Sendable {
    let slug: String
    let pages: [String]
}

private struct HostClient: Sendable {
    let baseURL: URL

    func fetchScript() async throws -> ScreenshotScript {
        let data = try await get(path: "/script")
        return try JSONDecoder().decode(ScreenshotScript.self, from: data)
    }

    func fetchCorpusBook(id: String) async throws -> CorpusBook {
        let encoded = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        let data = try await get(path: "/corpus/\(encoded)")
        return try JSONDecoder().decode(CorpusBook.self, from: data)
    }

    func fetchAsset(path: String) async throws -> Data {
        let encoded = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
        return try await get(path: "/asset/\(encoded)")
    }

    func log(_ msg: String) async {
        _ = try? await post(path: "/log", body: ["msg": msg])
    }

    func shot(name: String) async throws {
        _ = try await post(path: "/shot", body: ["name": name])
    }

    func done(ok: Bool, error: String?) async {
        var payload: [String: Any] = ["ok": ok]
        if let error { payload["error"] = error }
        _ = try? await postAny(path: "/done", body: payload)
    }

    private func get(path: String) async throws -> Data {
        let url = URL(string: path, relativeTo: baseURL)!
        let (data, response) = try await URLSession.shared.data(from: url)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw NSError(domain: "ScreenshotHost", code: status, userInfo: [NSLocalizedDescriptionKey: "GET \(path) → HTTP \(status)"])
        }
        return data
    }

    private func post(path: String, body: [String: String]) async throws -> Data {
        try await postAny(path: path, body: body)
    }

    private func postAny(path: String, body: [String: Any]) async throws -> Data {
        let url = URL(string: path, relativeTo: baseURL)!
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: req)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw NSError(domain: "ScreenshotHost", code: status, userInfo: [NSLocalizedDescriptionKey: "POST \(path) → HTTP \(status)"])
        }
        return data
    }
}

// MARK: - Stage view (renders real native views inside the real iOS TabView chrome)

struct ScreenshotStageView: View {
    @Environment(AppModel.self) private var model
    @Bindable var driver: ScreenshotDriver

    var body: some View {
        Group {
            if case .cookMode(let recipe) = driver.screen {
                // CookModeView owns its own NavigationStack and presents full-screen in the app.
                CookModeView(recipe: recipe)
                    .id("cook-\(recipe.id)")
            } else {
                #if os(iOS)
                TabView(selection: $driver.selectedTab) {
                    NavigationStack { activeContent(for: .library) }
                        .tabItem { Label("Library", systemImage: "books.vertical") }
                        .tag(AppModel.IOSTab.library)

                    NavigationStack { activeContent(for: .search) }
                        .tabItem { Label("Search", systemImage: "magnifyingglass") }
                        .tag(AppModel.IOSTab.search)

                    NavigationStack { activeContent(for: .importHub) }
                        .tabItem { Label("Import", systemImage: "camera.viewfinder") }
                        .tag(AppModel.IOSTab.importHub)

                    NavigationStack { activeContent(for: .cook) }
                        .tabItem { Label("Cook", systemImage: "flame") }
                        .tag(AppModel.IOSTab.cook)

                    NavigationStack { SettingsView() }
                        .tabItem { Label("Settings", systemImage: "gearshape") }
                        .tag(AppModel.IOSTab.settings)
                }
                #else
                NavigationStack { stageContent }
                #endif
            }
        }
        .preferredColorScheme(.light)
        .onAppear { driver.startIfNeeded(model: model) }
    }

    @ViewBuilder
    private func activeContent(for tab: AppModel.IOSTab) -> some View {
        if driver.selectedTab == tab {
            stageContent
        } else {
            switch tab {
            case .library: LibraryView()
            case .search: SearchView()
            case .importHub: ImportHubView()
            case .cook: CookingTrackerView()
            case .settings: SettingsView()
            }
        }
    }

    @ViewBuilder
    private var stageContent: some View {
        switch driver.screen {
        case .loading:
            ProgressView("Preparing screenshots…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .allRecipes:
            AllRecipesView(starredOnly: false)
                .id("all-recipes")
        case .library:
            LibraryView()
                .id("library")
        case .recipe(let id):
            RecipeDetailView(recipeId: id)
                .id("recipe-\(id)")
        case .coverRecipe(let id, let generate):
            RecipeDetailView(recipeId: id, autoGenerateCover: generate)
                .id("cover-\(id)-\(generate)")
        case .cookMode(let recipe):
            CookModeView(recipe: recipe)
                .id("cook-\(recipe.id)")
        case .search(let query):
            SearchView(initialQuery: query)
                .id("search-\(query)")
        case .shopping:
            ShoppingListView()
                .id("shopping")
        case .scanPages(let pages, let name, let collectionId):
            ScanPagesView(
                initialPages: pages,
                sourceKind: .images,
                suggestedName: name,
                initialCollectionId: collectionId
            )
            .id("scan-\(name)-\(pages.count)")
        case .importBatch(let batchId, let batch, let revision):
            ImportBatchDetailView(batchId: batchId, initialBatch: batch)
                .id("batch-\(batchId)-\(revision)")
        case .importReview(let item, let batch, let attempts):
            ImportItemReviewView(
                item: item,
                batch: batch,
                savedModels: [],
                attempts: attempts,
                onChange: {}
            )
            .id("review-\(item.id)")
        }
    }
}
#endif
