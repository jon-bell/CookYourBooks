import CookYourBooksSync
import SwiftUI

/// The import queue: every OCR batch with status counts. Polls while any
/// item is still queued / processing (parity with web `ImportListPage`).
struct ImportBatchesView: View {
    @Environment(AppModel.self) private var model

    @State private var batches: [ImportBatch] = []
    @State private var countsByBatch: [String: ImportBatchCounts] = [:]
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var showArchived = false
    @State private var pendingDelete: ImportBatch?
    @State private var limit = 100
    @State private var hasMore = false

    var body: some View {
        List {
            if !model.canUseCloudImport {
                Text(ImportSaveError.notSignedIn.localizedDescription).foregroundStyle(.secondary)
            }
            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
            }
            if !active.isEmpty {
                Section("Active") { ForEach(active) { row($0) } }
            }
            if !recent.isEmpty {
                Section("Completed") { ForEach(recent) { row($0) } }
            }
            if showArchived, !archived.isEmpty {
                Section("Archived") { ForEach(archived) { row($0) } }
            }
            if hasMore {
                Button("Show Older Batches") {
                    limit += 100
                    Task { await load() }
                }
                .disabled(isLoading)
            }
            if batches.isEmpty, !isLoading, model.canUseCloudImport {
                ContentUnavailableView(
                    "No Import Batches",
                    systemImage: "tray",
                    description: Text("Scan cookbook pages to start a batch.")
                )
            }
        }
        .navigationTitle("Import Queue")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Toggle("Show Archived", isOn: $showArchived)
                    Button { Task { await load() } } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                } label: {
                    if isLoading { ProgressView().controlSize(.small) } else { Image(systemName: "line.3.horizontal.decrease.circle") }
                }
            }
        }
        .refreshable { await load() }
        .task {
            // Poll every 5s while any batch has in-flight items; otherwise every 30s.
            while !Task.isCancelled {
                await load()
                let busy = countsByBatch.values.contains { $0.inFlight > 0 }
                try? await Task.sleep(for: .seconds(busy ? 5 : 30))
            }
        }
        .confirmationDialog(
            "Delete this batch?",
            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
            presenting: pendingDelete
        ) { batch in
            Button("Delete Batch & Page Images", role: .destructive) { delete(batch) }
        } message: { _ in
            Text("Recipes you've already accepted stay in your library.")
        }
    }

    private var visible: [ImportBatch] { batches.filter { !$0.isArchived } }
    private var active: [ImportBatch] { visible.filter { (countsByBatch[$0.id]?.needsAttention ?? true) } }
    private var recent: [ImportBatch] { visible.filter { !(countsByBatch[$0.id]?.needsAttention ?? true) } }
    private var archived: [ImportBatch] { batches.filter(\.isArchived) }

    private func row(_ batch: ImportBatch) -> some View {
        NavigationLink {
            ImportBatchDetailView(batchId: batch.id, initialBatch: batch)
        } label: {
            ImportBatchRow(batch: batch, counts: countsByBatch[batch.id])
        }
        .contextMenu {
            Button {
                archive(batch, !batch.isArchived)
            } label: {
                Label(batch.isArchived ? "Unarchive" : "Archive", systemImage: "archivebox")
            }
            Button(role: .destructive) { pendingDelete = batch } label: { Label("Delete…", systemImage: "trash") }
        }
        .swipeActions {
            Button(role: .destructive) { pendingDelete = batch } label: { Label("Delete", systemImage: "trash") }
            Button { archive(batch, !batch.isArchived) } label: { Label("Archive", systemImage: "archivebox") }
                .tint(.gray)
        }
    }

    private func load() async {
        guard model.canUseCloudImport, !isLoading, !Task.isCancelled else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            let requested = limit
            let fetched = try await model.supabaseClient.listImportBatches(limit: requested + 1)
            let list = Array(fetched.prefix(requested))
            let items = try await model.supabaseClient.listImportItems(batchIds: list.map(\.id))
            try Task.checkCancellation()
            batches = list
            hasMore = fetched.count > requested
            countsByBatch = Dictionary(grouping: items, by: \.batchId).mapValues(ImportBatchCounts.init(items:))
            errorMessage = nil
        } catch {
            if !Task.isCancelled { errorMessage = importErrorMessage(error) }
        }
    }

    private func archive(_ batch: ImportBatch, _ archived: Bool) {
        Task {
            do {
                try await model.supabaseClient.setImportBatchArchived(batchId: batch.id, archived: archived)
                await load()
            } catch {
                errorMessage = importErrorMessage(error)
            }
        }
    }

    private func delete(_ batch: ImportBatch) {
        Task {
            do {
                try await model.supabaseClient.deleteImportBatch(batchId: batch.id)
                batches.removeAll { $0.id == batch.id }
            } catch {
                errorMessage = importErrorMessage(error)
            }
        }
    }
}

/// Per-batch status tallies.
struct ImportBatchCounts: Hashable {
    var total = 0
    var inFlight = 0
    var ready = 0
    var failed = 0
    var recitation = 0
    var done = 0

    init(items: [ImportItem]) {
        for item in items {
            total += 1
            switch item.status {
            case .pending, .claimed, .bakeoffPending: inFlight += 1
            case .ocrDone, .bakeoffReady, .awaitingGrouping: ready += 1
            case .ocrFailed, .needsFallback:
                failed += 1
                if item.isRecitationRefusal { recitation += 1 }
            case .reviewed, .discarded: done += 1
            }
        }
    }

    var needsAttention: Bool { inFlight + ready + failed > 0 }
}

struct ImportBatchRow: View {
    let batch: ImportBatch
    let counts: ImportBatchCounts?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(batch.name.isEmpty ? "Untitled batch" : batch.name).font(.headline)
                Spacer()
                if let created = batch.createdAt.flatMap(ImportDates.parse) {
                    Text(created, format: .relative(presentation: .named)).font(.caption).foregroundStyle(.secondary)
                }
            }
            HStack(spacing: 6) {
                if let c = counts {
                    if c.inFlight > 0 { ImportStatusBadge(text: "\(c.inFlight) processing", color: .blue, spinning: true) }
                    if c.ready > 0 { ImportStatusBadge(text: "\(c.ready) ready", color: .green) }
                    if c.recitation > 0 { ImportStatusBadge(text: "\(c.recitation) refused", color: .orange) }
                    if c.failed - c.recitation > 0 { ImportStatusBadge(text: "\(c.failed - c.recitation) failed", color: .red) }
                    if c.done > 0 { ImportStatusBadge(text: "\(c.done)/\(c.total) done", color: .gray) }
                } else {
                    ImportStatusBadge(text: "\(batch.totalItems) pages", color: .gray)
                }
            }
        }
        .padding(.vertical, 2)
    }
}

struct ImportStatusBadge: View {
    let text: String
    let color: Color
    var spinning = false

    var body: some View {
        HStack(spacing: 4) {
            if spinning { ProgressView().controlSize(.mini) }
            Text(text)
        }
        .font(.caption2.weight(.semibold))
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(color.opacity(0.15), in: Capsule())
        .foregroundStyle(color)
    }
}

enum ImportDates {
    static func parse(_ raw: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: raw) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: raw)
    }
}
