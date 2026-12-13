import Foundation
import SwiftUI

@main
struct CookYourBooksApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .onOpenURL { url in
                    model.handleDeepLink(url)
                }
                .onContinueUserActivity(NSUserActivityTypeBrowsingWeb) { activity in
                    if let url = activity.webpageURL { model.handleDeepLink(url) }
                }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { model.syncOnForeground() }
        }
        #if os(macOS)
        .defaultSize(width: 1180, height: 780)
        .commands {
            CommandGroup(after: .newItem) {
                Button("Sync Library Now") {
                    Task { await model.syncNow() }
                }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(!model.canSync)
            }
            CommandMenu("Navigate") {
                Group {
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
                .disabled(model.session == nil)
            }
        }
        #endif
    }
}
