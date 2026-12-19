import CookYourBooksData
import CookYourBooksDomain
import CookYourBooksSync
import SwiftUI

/// `/r/:recipeId` — native port of `SharedRecipePage.tsx`.
///
/// Anyone can open it; RLS decides what they see (owner, household
/// co-member, or anyone when the collection is public). When the recipe is
/// already in the local library (own or household-shared) this renders the
/// full `RecipeDetailView`; otherwise it fetches the recipe from Supabase,
/// shows it read-only, and offers **Save to Library** (a client-side fork
/// into "Saved recipes" or a collection the user picks).
///
/// Present inside a `NavigationStack` (it pushes the saved fork).
struct SharedRecipeView: View {
    @Environment(AppModel.self) private var model
    let recipeId: String
    /// Called when a signed-out visitor taps "Sign in to save". The shell
    /// should keep this route pending and reopen it after sign-in.
    var onRequestSignIn: (() -> Void)?

    private enum Phase: Equatable {
        case loading
        case local
        case remote(SharedRecipeResult)
        case unavailable
        case failed(String)
    }

    @State private var phase: Phase = .loading
    @State private var reload = 0
    @State private var isSaving = false
    @State private var saveError: String?
    @State private var savedRecipeId: String?
    @State private var showingCollectionPicker = false

    private var normalizedId: String { recipeId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
    private var isSignedIn: Bool { model.session?.accessToken.isEmpty == false }
    private var isOfflineWorkspace: Bool { model.session != nil && !isSignedIn }
    private var canSave: Bool { model.repository != nil && model.session != nil }

    private struct LoadKey: Hashable {
        let id: String
        let owner: String
        let hasRepository: Bool
        let reload: Int
    }

    var body: some View {
        content
            .task(id: LoadKey(id: normalizedId, owner: model.currentOwnerId, hasRepository: model.repository != nil, reload: reload)) {
                await load()
            }
    }

    @ViewBuilder
    private var content: some View {
        switch phase {
        case .loading:
            ProgressView("Fetching the shared recipe…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .local:
            RecipeDetailView(recipeId: normalizedId)
        case .remote(let shared):
            remoteView(shared)
        case .unavailable:
            unavailableView
        case .failed(let message):
            ContentUnavailableView {
                Label("Couldn't Load Recipe", systemImage: "wifi.exclamationmark")
            } description: {
                Text(message)
            } actions: {
                Button("Try Again") { reload += 1 }
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)
            }
        }
    }

    // MARK: - Loading

    private func load() async {
        guard DeepLinkRoute.isUUID(normalizedId) else {
            phase = .unavailable
            return
        }
        // Canonical "redirect": own + household-shared recipes live locally.
        if let repo = model.repository, (try? repo.fetchRecipe(id: normalizedId)) != nil {
            phase = .local
            return
        }
        if case .remote(let current) = phase, current.recipe.id == normalizedId {
            // Keep showing the fetched copy while re-validating.
        } else {
            phase = .loading
        }
        do {
            let result = try await model.supabaseClient.fetchSharedRecipe(id: normalizedId)
            guard !Task.isCancelled else { return }
            phase = result.map(Phase.remote) ?? .unavailable
        } catch is CancellationError {
            return
        } catch {
            if !Task.isCancelled { phase = .failed(supabaseUserMessage(error)) }
        }
    }

    // MARK: - Remote read-only view

    private func remoteView(_ shared: SharedRecipeResult) -> some View {
        let recipe = shared.recipe
        return List {
            Section {
                saveBanner(shared)
            }

            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Text(recipe.title)
                        .font(.title2.bold())
                    if let attribution = Self.attribution(shared) {
                        Text(attribution)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    HStack(spacing: 12) {
                        if let servings = recipe.servings {
                            Label(servings.formatted, systemImage: "person.2")
                        }
                        if let time = recipe.timeEstimate, !time.isEmpty {
                            Label(time, systemImage: "clock")
                        }
                        if let pages = recipe.pageNumbers, !pages.isEmpty {
                            Label("p. \(pages.map(String.init).joined(separator: ", "))", systemImage: "book")
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    if let description = recipe.description, !description.isEmpty {
                        Text(description).font(.callout)
                    }
                    if let source = recipe.sourceUrl, let url = URL(string: source),
                       let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme) {
                        Link(destination: url) {
                            Label(url.host ?? source, systemImage: "link")
                        }
                        .font(.caption)
                    }
                }
                .padding(.vertical, 4)
            }

            if !recipe.hasContent {
                Section {
                    Text("This recipe hasn't been scanned in yet.")
                        .foregroundStyle(.secondary)
                }
            } else {
                if !recipe.ingredients.isEmpty {
                    Section("Ingredients") {
                        ForEach(recipe.ingredients) { ingredient in
                            Self.ingredientRow(ingredient)
                        }
                    }
                }
                if !recipe.instructions.isEmpty {
                    Section("Instructions") {
                        ForEach(recipe.instructions) { step in
                            HStack(alignment: .firstTextBaseline, spacing: 10) {
                                Text("\(step.stepNumber).")
                                    .font(.headline.monospacedDigit())
                                    .foregroundStyle(.orange)
                                Text(step.text)
                                    .textSelection(.enabled)
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
            }

            if let notes = recipe.notes, !notes.isEmpty {
                Section("Notes") {
                    Text(notes).textSelection(.enabled)
                }
            }
        }
        .navigationTitle(recipe.title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .automatic) {
                ShareLink(item: DeepLinkRoute.sharedRecipeURL(recipeId: recipe.id)) {
                    Label("Share", systemImage: "square.and.arrow.up")
                }
            }
        }
        .refreshable { reload += 1 }
        .navigationDestination(item: $savedRecipeId) { id in
            RecipeDetailView(recipeId: id)
        }
        .sheet(isPresented: $showingCollectionPicker) {
            SaveSharedRecipeCollectionPicker(collections: ownedCollections) { targetId in
                save(shared, into: targetId)
            }
        }
    }

    @ViewBuilder
    private func saveBanner(_ shared: SharedRecipeResult) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "link")
                Text(shared.collection.map { "Shared recipe · from \($0.title)" } ?? "Shared recipe")
            }
            .font(.footnote)
            .foregroundStyle(.secondary)

            if canSave {
                HStack(spacing: 10) {
                    Button {
                        save(shared, into: nil)
                    } label: {
                        Group {
                            if isSaving {
                                ProgressView()
                            } else {
                                Label("Save to Library", systemImage: "square.and.arrow.down")
                            }
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)
                    .disabled(isSaving)

                    Button {
                        showingCollectionPicker = true
                    } label: {
                        Label("Choose Collection…", systemImage: "folder")
                            .labelStyle(.iconOnly)
                    }
                    .buttonStyle(.bordered)
                    .disabled(isSaving || ownedCollections.isEmpty)
                    .accessibilityLabel("Save to a specific collection")
                }
                Text(isOfflineWorkspace
                     ? "Saves to \"\(SupabaseClient.savedRecipesCollectionTitle)\" on this device. Sign in to sync it everywhere."
                     : "Saves a private copy to \"\(SupabaseClient.savedRecipesCollectionTitle)\", or pick a collection.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Button {
                    onRequestSignIn?()
                } label: {
                    Label("Sign In to Save This Recipe", systemImage: "person.crop.circle.badge.plus")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
                .disabled(onRequestSignIn == nil)
                if onRequestSignIn == nil {
                    Text("Sign in to save this recipe to your library.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if let saveError {
                Text(saveError)
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
        }
        .padding(.vertical, 4)
    }

    private var unavailableView: some View {
        ContentUnavailableView {
            Label("This Recipe Isn't Available", systemImage: "lock")
        } description: {
            Text(isSignedIn
                 ? "It may have been deleted, or you don't have access to it."
                 : "It may be private, or you may need to sign in to view it.")
        } actions: {
            if !isSignedIn, let onRequestSignIn {
                Button("Sign In to View", action: onRequestSignIn)
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)
            }
        }
    }

    // MARK: - Saving

    /// Writable targets: the caller's own collections (co-members' are read-only).
    private var ownedCollections: [CollectionSummary] {
        let owner = model.currentOwnerId
        return model.collectionSummaries
            .filter { $0.ownerId == owner }
            .sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
    }

    private func save(_ shared: SharedRecipeResult, into targetCollectionId: String?) {
        guard !isSaving, let repo = model.repository, model.session != nil else { return }
        isSaving = true
        saveError = nil
        let owner = model.currentOwnerId
        do {
            let saved = try SupabaseClient.saveSharedRecipeToLibrary(
                shared, ownerId: owner, into: repo, targetCollectionId: targetCollectionId
            )
            model.refreshOutboxCount()
            isSaving = false
            savedRecipeId = saved.recipeId
            if isSignedIn {
                Task { await model.syncNow() }
            }
        } catch {
            isSaving = false
            saveError = "Couldn't save: \(supabaseUserMessage(error))"
        }
    }

    // MARK: - Formatting

    static func attribution(_ shared: SharedRecipeResult) -> String? {
        guard let collection = shared.collection else { return nil }
        var parts = ["From \(collection.title)"]
        if let author = collection.author, !author.isEmpty {
            parts.append("by \(author)")
        } else if let site = collection.siteName, !site.isEmpty {
            parts.append("via \(site)")
        }
        return parts.joined(separator: " ")
    }

    @ViewBuilder
    static func ingredientRow(_ ingredient: Ingredient) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("•").foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(ingredientLine(ingredient))
                    .textSelection(.enabled)
                if let notes = ingredient.notes, !notes.isEmpty {
                    Text(notes).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    static func ingredientLine(_ ingredient: Ingredient) -> String {
        var parts: [String] = []
        if ingredient.isMeasured, let quantity = ingredient.quantity {
            parts.append(quantity.formatted)
        }
        parts.append(ingredient.name)
        var line = parts.joined(separator: " ")
        if let prep = ingredient.preparation, !prep.isEmpty {
            line += ", \(prep)"
        }
        if !ingredient.isMeasured, let description = ingredient.description, !description.isEmpty {
            line += " (\(description))"
        }
        return line
    }
}

/// Lets the user pick which of their own collections receives the fork.
private struct SaveSharedRecipeCollectionPicker: View {
    @Environment(\.dismiss) private var dismiss
    let collections: [CollectionSummary]
    /// Receives the chosen collection id. Public destinations are only
    /// reported after the user explicitly confirms publishing the copy.
    let onPick: (String) -> Void
    /// A public collection awaiting confirmation — anyone can read recipes
    /// in a public collection, so saving there publishes the copy.
    @State private var pendingPublicTarget: CollectionSummary?

    var body: some View {
        NavigationStack {
            List(collections) { collection in
                Button {
                    if collection.isPublic {
                        pendingPublicTarget = collection
                    } else {
                        dismiss()
                        onPick(collection.id)
                    }
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(collection.title).foregroundStyle(Color.primary)
                                if collection.isPublic {
                                    Label("Public", systemImage: "globe")
                                        .font(.caption2.weight(.semibold))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.orange.opacity(0.15), in: Capsule())
                                        .foregroundStyle(.orange)
                                }
                            }
                            Text("\(collection.recipeCount) \(collection.recipeCount == 1 ? "recipe" : "recipes")")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "square.and.arrow.down").foregroundStyle(.orange)
                    }
                }
                .accessibilityLabel(collection.isPublic ? "\(collection.title), public collection" : collection.title)
            }
            .navigationTitle("Save to Collection")
            .confirmationDialog(
                "Save to a Public Collection?",
                isPresented: Binding(
                    get: { pendingPublicTarget != nil },
                    set: { if !$0 { pendingPublicTarget = nil } }
                ),
                titleVisibility: .visible,
                presenting: pendingPublicTarget
            ) { target in
                Button("Save and Publish") {
                    pendingPublicTarget = nil
                    dismiss()
                    onPick(target.id)
                }
                Button("Cancel", role: .cancel) { pendingPublicTarget = nil }
            } message: { target in
                Text("\"\(target.title)\" is public. Anyone will be able to see this recipe once it's saved there.")
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 360, minHeight: 360)
        #endif
    }
}
