import Foundation

/// Debounced background push after a local library mutation (create / edit /
/// star / reorder / move / delete). Web parity: every `useSaveCollection` /
/// `useToggleRecipeFavorite` / reorder mutation enqueues into the outbox and
/// the SyncProvider drains it right away instead of waiting for the next
/// foreground or manual sync. Bursts (drag-reordering, starring several
/// recipes) collapse into one cycle; a mutation made while a sync is already
/// running is pushed by a follow-up cycle once that sync finishes.
@MainActor
enum LibraryAutoPush {
    static let debounce: Duration = .milliseconds(1200)
    private static var pending: Task<Void, Never>?

    static func schedule(_ model: AppModel) {
        model.refreshOutboxCount()
        pending?.cancel()
        pending = Task { @MainActor [weak model] in
            try? await Task.sleep(for: debounce)
            guard !Task.isCancelled, let model else { return }
            if model.isSyncing { try? await model.waitForCurrentSync() }
            guard !Task.isCancelled else { return }
            model.refreshOutboxCount()
            guard model.pendingOutboxCount > 0, model.canSync else { return }
            await model.syncNow()
        }
    }
}

extension AppModel {
    /// Refreshes the outbox badge and schedules a debounced background push.
    func scheduleLibraryPush() {
        LibraryAutoPush.schedule(self)
    }
}
