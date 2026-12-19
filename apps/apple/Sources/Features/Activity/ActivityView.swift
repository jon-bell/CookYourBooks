import CookYourBooksData
import CookYourBooksDomain
import CookYourBooksSync
import SwiftUI

/// Activity — a live view of the user's (and, when library sharing is on,
/// their household co-members') background jobs across the worker queues:
/// OCR import, bake-off, rewrite, remix, cover generation and search indexing
/// (`ActivityPage.tsx` parity). Reads the server-side `batch_jobs_report` view
/// online (RLS scopes the rows), exactly like the LLM Cost Center; it is not
/// part of the local-first cache. Owners can cancel queued work and retry
/// failures inline. Polls every 5s while anything is in flight, 30s when idle.
struct ActivityView: View {
    @Environment(AppModel.self) private var model

    @State private var rows: [BatchJobRow] = []
    @State private var filter: JobsFeedFilter = .all
    @State private var hasLoaded = false
    @State private var loadError: String?
    @State private var actionError: String?
    @State private var busyJobIds: Set<String> = []
    /// userId → display name (household members + any other attributed user).
    @State private var memberNames: [String: String] = [:]
    @State private var recipeTargets: [String: RecipeTargetInfo] = [:]
    @State private var openRecipeId: String?
    @State private var openBatchId: String?
    @State private var pollGeneration = 0

    private struct RecipeTargetInfo: Hashable {
        let title: String
        let collectionTitle: String?
    }

    private var userId: String { model.currentOwnerId }

    private var filteredRows: [BatchJobRow] { rows.filter(filter.matches) }

    var body: some View {
        Group {
            if !model.isOnlineAccount {
                ContentUnavailableView(
                    "Sign in to view background jobs",
                    systemImage: "clock.arrow.circlepath",
                    description: Text("Activity reads your OCR imports, remixes, rewrites and cover jobs from the server.")
                )
            } else {
                feed
            }
        }
        .navigationTitle("Activity")
        .navigationDestination(item: $openRecipeId) { id in
            RecipeDetailView(recipeId: id)
        }
        .navigationDestination(item: $openBatchId) { id in
            ImportBatchDetailView(batchId: id)
        }
        .task(id: "\(userId)#\(model.isOnlineAccount)#\(pollGeneration)") {
            await pollLoop()
        }
        .alert("Couldn't update the job", isPresented: Binding(
            get: { actionError != nil },
            set: { if !$0 { actionError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(actionError ?? "")
        }
    }

    // MARK: Feed

    private var feed: some View {
        List {
            Section {
                Text("Background jobs — OCR imports, model bake-offs, step rewrites, recipe remixes, cover generation, and search indexing — with live status. When household members share their library, their jobs show here too.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                filterChips
                if let loadError {
                    Label(loadError, systemImage: "exclamationmark.triangle")
                        .font(.callout)
                        .foregroundStyle(.red)
                }
            }

            if !hasLoaded {
                Section {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("Fetching background jobs…").foregroundStyle(.secondary)
                    }
                }
            } else if rows.isEmpty {
                Section {
                    Text("No background jobs yet. Run an import, remix, or rewrite and it'll show up here.")
                        .foregroundStyle(.secondary)
                }
            } else if filteredRows.isEmpty {
                Section {
                    Text("No \(filter.label.lowercased()) jobs.").foregroundStyle(.secondary)
                }
            } else if filter == .all {
                let inFlight = filteredRows.filter { $0.status.isInFlight }
                let recent = filteredRows.filter { !$0.status.isInFlight }
                if !inFlight.isEmpty {
                    Section("In Progress (\(inFlight.count))") {
                        ForEach(inFlight) { row in jobRow(row) }
                    }
                }
                if !recent.isEmpty {
                    Section("Recent (\(recent.count))") {
                        ForEach(recent) { row in jobRow(row) }
                    }
                }
            } else {
                Section("\(filter.label) (\(filteredRows.count))") {
                    ForEach(filteredRows) { row in jobRow(row) }
                }
            }
        }
        .refreshable { await refresh() }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    pollGeneration += 1
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
            }
        }
    }

    private var filterChips: some View {
        let counts = JobsFormat.counts(rows)
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(JobsFeedFilter.allCases) { f in
                    Button {
                        filter = f
                    } label: {
                        HStack(spacing: 4) {
                            Text(f.label)
                            Text("\(counts[f] ?? 0)")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(filter == f ? Color.white.opacity(0.85) : Color.secondary)
                        }
                        .font(.subheadline.weight(.medium))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .foregroundStyle(filter == f ? Color.white : Color.primary)
                        .background(filter == f ? Color.orange : Color.secondary.opacity(0.12), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(filter == f ? .isSelected : [])
                }
            }
        }
    }

    // MARK: Row

    private func jobRow(_ row: BatchJobRow) -> some View {
        let busy = busyJobIds.contains(row.id)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                ActivityKindBadge(kind: row.kind)
                ActivityStatusPill(status: row.status, cancelled: row.isCancelled)
                Spacer(minLength: 0)
                Text(JobsFormat.timeAgo(row.updatedAt))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            targetLink(row)

            if let summary = row.ocrSummary {
                Text(summary).font(.caption).foregroundStyle(.secondary)
            }
            if let error = row.displayError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(3)
                    .textSelection(.enabled)
            }

            metrics(row)

            HStack(spacing: 8) {
                Label(attribution(for: row.attributedUserId), systemImage: row.isMine(userId) ? "person" : "person.2")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
                if busy {
                    ProgressView().controlSize(.small)
                }
                if row.showsCancel(for: userId) {
                    Button("Cancel", role: .destructive) { perform(row, cancel: true) }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(busy)
                }
                if row.showsRetry(for: userId) {
                    Button("Retry") { perform(row, cancel: false) }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(busy)
                }
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func targetLink(_ row: BatchJobRow) -> some View {
        if let batchId = row.batchTargetId {
            Button {
                openBatchId = batchId
            } label: {
                Label("Open batch", systemImage: "square.stack.3d.up")
                    .font(.subheadline)
            }
            .buttonStyle(.borderless)
        } else if let recipeId = row.recipeTargetId {
            if let info = recipeTargets[recipeId] {
                Button {
                    openRecipeId = recipeId
                } label: {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(info.title).font(.subheadline.weight(.medium)).lineLimit(1)
                        if let collection = info.collectionTitle {
                            Text(collection).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                }
                .buttonStyle(.borderless)
            } else {
                Text("Recipe not on this device").font(.caption).foregroundStyle(.tertiary)
            }
        }
    }

    @ViewBuilder
    private func metrics(_ row: BatchJobRow) -> some View {
        let parts = metricParts(row)
        if !parts.isEmpty {
            Text(parts.joined(separator: " · "))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
    }

    private func metricParts(_ row: BatchJobRow) -> [String] {
        var parts: [String] = []
        if let usage = row.usage {
            if let model = usage.model, !model.isEmpty { parts.append(model) }
            if usage.totalTokens > 0 { parts.append(JobsFormat.tokens(usage.totalTokens)) }
            parts.append(JobsFormat.cost(micros: usage.costUsdMicros))
            if usage.latencyMs > 0 { parts.append("LLM \(JobsFormat.duration(Double(usage.latencyMs) / 1000))") }
        }
        if let seconds = row.durationSeconds, seconds >= 1 {
            parts.append(row.status.isInFlight
                ? "waiting \(JobsFormat.duration(seconds))"
                : "took \(JobsFormat.duration(seconds))")
        }
        if let attempts = row.attempts, attempts > 1 {
            parts.append("\(attempts) attempts")
        }
        return parts
    }

    private func attribution(for id: String) -> String {
        if id == userId { return "You" }
        return memberNames[id] ?? "(member)"
    }

    // MARK: Data

    private func pollLoop() async {
        guard model.isOnlineAccount else {
            rows = []
            hasLoaded = false
            return
        }
        memberNames = await model.loadHouseholdMemberNames()
        while !Task.isCancelled {
            await refresh()
            let interval = JobsFormat.pollInterval(for: rows)
            try? await Task.sleep(for: .seconds(interval))
        }
    }

    private func refresh() async {
        guard model.isOnlineAccount else { return }
        let client = model.supabaseClient
        do {
            let fetched = try await client.listBatchJobs()
            guard !Task.isCancelled else { return }
            rows = JobsFormat.sortForFeed(fetched)
            loadError = nil
        } catch {
            if !Task.isCancelled { loadError = error.localizedDescription }
        }
        hasLoaded = true
        resolveRecipeTargets()
        await resolveUnknownNames()
    }

    /// Titles for recipe-bound rows from the local cache (web `useRecipeSummaries`).
    private func resolveRecipeTargets() {
        guard let repo = model.repository else { return }
        var next: [String: RecipeTargetInfo] = [:]
        for id in Set(rows.compactMap(\.recipeTargetId)) {
            if let info = recipeTargets[id] {
                next[id] = info
                continue
            }
            guard let record = try? repo.fetchRecipeRecord(id: id), !record.deleted else { continue }
            let collectionTitle = (try? repo.fetchCollectionRecord(id: record.collectionId))?.title
            next[id] = RecipeTargetInfo(title: record.title, collectionTitle: collectionTitle)
        }
        recipeTargets = next
    }

    /// Profile names for any attributed user not already known (web `useDisplayNames`).
    private func resolveUnknownNames() async {
        let unknown = Set(rows.map(\.attributedUserId)).subtracting(memberNames.keys).subtracting([userId])
        guard !unknown.isEmpty,
              let fetched = try? await model.supabaseClient.fetchDisplayNames(userIds: Array(unknown)) else { return }
        for (id, name) in fetched {
            if let name = name?.trimmedNonEmpty { memberNames[id] = name }
        }
    }

    private func perform(_ row: BatchJobRow, cancel: Bool) {
        guard !busyJobIds.contains(row.id) else { return }
        busyJobIds.insert(row.id)
        let client = model.supabaseClient
        Task {
            defer { busyJobIds.remove(row.id) }
            do {
                if cancel {
                    try await client.cancelJob(kind: row.kind, id: row.jobId)
                } else {
                    try await client.retryJob(kind: row.kind, id: row.jobId)
                }
                await refresh()
                // Restart the poll so an in-flight retry is watched at the fast cadence.
                pollGeneration += 1
            } catch {
                actionError = error.localizedDescription
            }
        }
    }
}

// MARK: - Badges

private struct ActivityKindBadge: View {
    let kind: BatchJobKind

    private var symbol: String {
        switch kind {
        case .ocr: "doc.text.viewfinder"
        case .bakeoff: "flag.checkered"
        case .rewrite: "text.badge.checkmark"
        case .remix: "wand.and.stars"
        case .embedding: "magnifyingglass"
        case .cover: "photo"
        }
    }

    private var tint: Color {
        switch kind {
        case .ocr: Color.indigo
        case .bakeoff: Color.teal
        case .rewrite: Color.purple
        case .remix: Color.pink
        case .embedding: Color.gray
        case .cover: Color.orange
        }
    }

    var body: some View {
        Label(kind.label, systemImage: symbol)
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .foregroundStyle(tint)
            .background(tint.opacity(0.14), in: Capsule())
    }
}

private struct ActivityStatusPill: View {
    let status: BatchJobStatus
    let cancelled: Bool

    private var tint: Color {
        switch status {
        case .done: Color.green
        case .failed: cancelled ? Color.gray : Color.red
        case .running: Color.blue
        case .pending: Color.yellow
        }
    }

    var body: some View {
        HStack(spacing: 4) {
            if status == .running {
                ProgressView().controlSize(.mini)
            }
            Text(cancelled ? "Cancelled" : status.label)
        }
        .font(.caption2.weight(.semibold))
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .foregroundStyle(tint)
        .background(tint.opacity(0.16), in: Capsule())
    }
}
