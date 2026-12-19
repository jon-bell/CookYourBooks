import CookYourBooksData
import CookYourBooksDomain
import SwiftUI

struct RootView: View {
    @Environment(AppModel.self) private var model
    #if CYB_SCREENSHOT_MODE
    @State private var screenshotDriver = ScreenshotDriver()
    #endif

    var body: some View {
        Group {
            #if CYB_SCREENSHOT_MODE
            if screenshotDriver.isActive {
                ScreenshotStageView(driver: screenshotDriver)
            } else {
                standardContent
            }
            #else
            standardContent
            #endif
        }
        .preferredColorScheme(preferredColorScheme)
        .sheet(
            isPresented: Binding(
                get: { model.pendingSharedRecipeId != nil },
                set: { if !$0 { model.pendingSharedRecipeId = nil } }
            )
        ) {
            if let recipeId = model.pendingSharedRecipeId {
                NavigationStack {
                    SharedRecipeView(recipeId: recipeId) {
                        model.deferSharedRecipeForSignIn(recipeId)
                    }
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Close") { model.pendingSharedRecipeId = nil }
                        }
                    }
                }
            }
        }
        .sheet(
            isPresented: Binding(
                get: { model.session != nil && (model.pendingDeepLinkRecipeId != nil || model.pendingDeepLinkCollectionId != nil) },
                set: {
                    if !$0 {
                        model.pendingDeepLinkRecipeId = nil
                        model.pendingDeepLinkCollectionId = nil
                    }
                }
            )
        ) {
            NavigationStack {
                Group {
                    if let recipeId = model.pendingDeepLinkRecipeId {
                        RecipeDetailView(recipeId: recipeId)
                    } else if let collectionId = model.pendingDeepLinkCollectionId {
                        CollectionDetailView(collectionId: collectionId)
                    }
                }
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close") {
                            model.pendingDeepLinkRecipeId = nil
                            model.pendingDeepLinkCollectionId = nil
                        }
                    }
                }
            }
        }
    }

    private var preferredColorScheme: ColorScheme? {
        switch model.appearanceMode {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }

    @ViewBuilder
    private var standardContent: some View {
        if model.isRestoringSession && model.session == nil {
            ProgressView("Opening library…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let session = model.session {
            Group {
                #if os(macOS)
                MacSplitShell()
                #else
                IOSShell()
                #endif
            }
            .id(session.userId)
        } else {
            AuthView()
                .safeAreaInset(edge: .bottom) {
                    if let error = model.sessionSetupError {
                        Text(error).foregroundStyle(.red).padding()
                    }
                }
        }
    }
}

#if os(macOS)
private struct MacSplitShell: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var bindable = model
        NavigationSplitView {
            List(selection: $bindable.selectedSidebarItem) {
                Section("Browse") {
                    Label("Library", systemImage: "books.vertical")
                        .tag(AppModel.SidebarItem.library)
                    Label("All Recipes", systemImage: "fork.knife")
                        .tag(AppModel.SidebarItem.allRecipes)
                    Label("Favorites", systemImage: "heart.fill")
                        .tag(AppModel.SidebarItem.starred)
                    Label("Recently Viewed", systemImage: "clock")
                        .tag(AppModel.SidebarItem.recentlyViewed)
                    Label("Tags", systemImage: "tag")
                        .tag(AppModel.SidebarItem.tags)
                    Label("Discover", systemImage: "safari")
                        .tag(AppModel.SidebarItem.discover)
                    Label("Search", systemImage: "magnifyingglass")
                        .tag(AppModel.SidebarItem.search)
                }

                Section("Cook") {
                    Label("Multicook", systemImage: "square.stack.3d.up")
                        .tag(AppModel.SidebarItem.multicook)
                    Label("Shopping List", systemImage: "cart")
                        .tag(AppModel.SidebarItem.shoppingList)
                    Label("Cooking Tracker", systemImage: "calendar")
                        .tag(AppModel.SidebarItem.cookingTracker)
                    Label("Import", systemImage: "camera.viewfinder")
                        .tag(AppModel.SidebarItem.importHub)
                    Label("Activity", systemImage: "waveform.path.ecg")
                        .tag(AppModel.SidebarItem.activity)
                }

                if !model.collectionSummaries.isEmpty {
                    Section("Collections") {
                        ForEach(model.collectionSummaries) { summary in
                            HStack {
                                Label(summary.title, systemImage: icon(for: summary.typedSourceType))
                                Spacer()
                                Text("\(summary.recipeCount)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .tag(AppModel.SidebarItem.collection(summary.id))
                        }
                    }
                }

                Section {
                    Label("Household", systemImage: "person.2")
                        .tag(AppModel.SidebarItem.household)
                    Label("Settings & Sync", systemImage: "gearshape")
                        .tag(AppModel.SidebarItem.settings)
                }
            }
            .listStyle(.sidebar)
            .navigationTitle("CookYourBooks")
            .toolbar {
                ToolbarItem(placement: .automatic) {
                    Button {
                        Task { await model.syncNow() }
                    } label: {
                        if model.isSyncing {
                            ProgressView().controlSize(.small)
                        } else {
                            Label("Sync", systemImage: "arrow.triangle.2.circlepath")
                        }
                    }
                    .disabled(!model.canSync)
                    .help("Sync with Supabase")
                }
            }
        } detail: {
            let destination = model.selectedSidebarItem ?? .library
            NavigationStack {
                detailDestination(for: destination)
            }
            .id(destination)
            .id(destination == .importHub ? model.importNavigationID : nil)
        }
    }

    @ViewBuilder
    private func detailDestination(for item: AppModel.SidebarItem) -> some View {
        switch item {
        case .library: LibraryView()
        case .allRecipes: AllRecipesView(starredOnly: false)
        case .starred: AllRecipesView(starredOnly: true)
        case .recentlyViewed: RecentlyViewedView()
        case .tags: TagBrowseView()
        case .discover: DiscoverView()
        case .search: SearchView()
        case .shoppingList: ShoppingListView()
        case .multicook: MulticookHubView()
        case .cookingTracker: CookingTrackerView()
        case .importHub: ImportHubView()
        case .activity: ActivityView()
        case .household: HouseholdView()
        case .settings: SettingsView()
        case .collection(let id): CollectionDetailView(collectionId: id)
        }
    }

    private func icon(for type: CookYourBooksDomain.SourceType) -> String {
        switch type {
        case .publishedBook: "book.closed"
        case .personal: "folder"
        case .website: "globe"
        }
    }
}
#else
private struct IOSShell: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var bindable = model
        TabView(selection: $bindable.selectedIOSTab) {
            NavigationStack {
                LibraryView()
            }
            .tabItem { Label("Library", systemImage: "books.vertical") }
            .tag(AppModel.IOSTab.library)

            NavigationStack {
                SearchView()
            }
            .tabItem { Label("Search", systemImage: "magnifyingglass") }
            .tag(AppModel.IOSTab.search)

            NavigationStack {
                ImportHubView()
            }
            .id(model.importNavigationID)
            .tabItem { Label("Import", systemImage: "camera.viewfinder") }
            .tag(AppModel.IOSTab.importHub)

            NavigationStack {
                CookingTrackerView()
            }
            .tabItem { Label("Cook", systemImage: "flame") }
            .tag(AppModel.IOSTab.cook)

            NavigationStack {
                SettingsView()
            }
            .tabItem { Label("Settings", systemImage: "gearshape") }
            .tag(AppModel.IOSTab.settings)
        }
    }
}
#endif
