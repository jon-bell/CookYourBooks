import CookYourBooksData
import CookYourBooksDomain
import SwiftUI

struct RootView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Group {
            if model.session == nil {
                AuthView()
            } else {
                #if os(macOS)
                MacSplitShell()
                #else
                IOSShell()
                #endif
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
                    Label("Search", systemImage: "magnifyingglass")
                        .tag(AppModel.SidebarItem.search)
                }

                Section("Cook") {
                    Label("Shopping List", systemImage: "cart")
                        .tag(AppModel.SidebarItem.shoppingList)
                    Label("Cooking Tracker", systemImage: "calendar")
                        .tag(AppModel.SidebarItem.cookingTracker)
                    Label("Import", systemImage: "camera.viewfinder")
                        .tag(AppModel.SidebarItem.importHub)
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
                    .help("Sync with Supabase")
                }
            }
        } detail: {
            NavigationStack {
                detailDestination(for: model.selectedSidebarItem ?? .library)
            }
        }
    }

    @ViewBuilder
    private func detailDestination(for item: AppModel.SidebarItem) -> some View {
        switch item {
        case .library: LibraryView()
        case .allRecipes: AllRecipesView(starredOnly: false)
        case .starred: AllRecipesView(starredOnly: true)
        case .recentlyViewed: RecentlyViewedView()
        case .search: SearchView()
        case .shoppingList: ShoppingListView()
        case .cookingTracker: CookingTrackerView()
        case .importHub: ImportHubView()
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
        TabView {
            NavigationStack {
                LibraryView()
            }
            .tabItem { Label("Library", systemImage: "books.vertical") }

            NavigationStack {
                SearchView()
            }
            .tabItem { Label("Search", systemImage: "magnifyingglass") }

            NavigationStack {
                ImportHubView()
            }
            .tabItem { Label("Import", systemImage: "camera.viewfinder") }

            NavigationStack {
                CookingTrackerView()
            }
            .tabItem { Label("Cook", systemImage: "flame") }

            NavigationStack {
                SettingsView()
            }
            .tabItem { Label("Settings", systemImage: "gearshape") }
        }
    }
}
#endif
