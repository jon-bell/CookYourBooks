import SwiftUI

@main
struct CookYourBooksApp: App {
    @State private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .onOpenURL { url in
                    model.handleDeepLink(url)
                }
        }
        #if os(macOS)
        .defaultSize(width: 1180, height: 780)
        .commands {
            CommandGroup(after: .newItem) {
                Button("Sync Library Now") {
                    Task { await model.syncNow() }
                }
                .keyboardShortcut("r", modifiers: .command)
            }
            CommandMenu("Navigate") {
                Button("Library") { model.selectedSidebarItem = .library }
                    .keyboardShortcut("1", modifiers: .command)
                Button("All Recipes") { model.selectedSidebarItem = .allRecipes }
                    .keyboardShortcut("2", modifiers: .command)
                Button("Search") { model.selectedSidebarItem = .search }
                    .keyboardShortcut("k", modifiers: .command)
                Button("Shopping List") { model.selectedSidebarItem = .shoppingList }
                    .keyboardShortcut("3", modifiers: .command)
                Button("Cooking Tracker") { model.selectedSidebarItem = .cookingTracker }
                    .keyboardShortcut("4", modifiers: .command)
                Button("Import") { model.selectedSidebarItem = .importHub }
                    .keyboardShortcut("i", modifiers: [.command, .shift])
            }
        }
        #endif
    }
}
