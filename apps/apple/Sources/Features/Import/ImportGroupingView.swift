import CookYourBooksSync
import SwiftUI

// MARK: - Local Page Organizer (used in ScanPagesView)

/// Card-based page group organizer for locally captured/picked pages before upload:
/// - Adjustable S / M / L thumbnails (persisted in UserDefaults)
/// - Tap any thumbnail for full-screen pinch-to-zoom preview with thumbnail reel
/// - Toggle Recipe / Contents / Notes per group
/// - Merge adjacent groups or split linked pages with ✂
/// - Rotate individual pages or rotate all pages (-90° / 180° / +90°)
struct LocalPageOrganizerSection: View {
    @Binding var pages: [ImportPreparedPage]
    let disabled: Bool

    @State private var thumbSize: ImportThumbSize = .load()
    @State private var previewIndex: Int?
    @State private var rotatingPageId: UUID?
    @State private var rotatingAll = false
    @State private var rotateProgress: (done: Int, total: Int)?
    @State private var rotateError: String?

    private var removedSplits: Set<Int> {
        ImportGroupingModel.initialRemovedSplits(joinsPrevious: pages.map(\.joinsPrevious))
    }

    private var groups: [[Int]] {
        ImportGroupingModel.deriveGroups(Array(pages.indices), removedSplits: removedSplits)
    }

    private var multiPageCount: Int {
        groups.filter { $0.count > 1 }.count
    }

    var body: some View {
        Section {
            controlsBar
            if let rotateError {
                Label(rotateError, systemImage: "exclamationmark.triangle")
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
            VStack(spacing: 10) {
                ForEach(Array(groups.enumerated()), id: \.offset) { groupIdx, memberIndices in
                    if let leaderIdx = memberIndices.first {
                        localGroupCard(groupNumber: groupIdx + 1, leaderIndex: leaderIdx, indices: memberIndices)
                        if groupIdx < groups.count - 1, let lastIdx = memberIndices.last {
                            mergeDividerButton {
                                toggleJoin(at: lastIdx + 1)
                            }
                        }
                    }
                }
            }
            .padding(.vertical, 4)
        } header: {
            HStack {
                Text("\(groups.count) group\(groups.count == 1 ? "" : "s") from \(pages.count) page\(pages.count == 1 ? "" : "s")\(multiPageCount > 0 ? " · \(multiPageCount) multi-page" : "")")
                Spacer()
                Button("Clear", role: .destructive) { pages.removeAll() }
                    .font(.caption)
                    .disabled(disabled || rotatingAll)
            }
        } footer: {
            Text("Tap any page thumbnail to zoom in, toggle whether it continues the previous recipe, or tag it as Recipe / Contents / Notes.")
        }
        #if os(iOS)
        .fullScreenCover(
            isPresented: Binding(
                get: { previewIndex != nil },
                set: { if !$0 { previewIndex = nil } }
            )
        ) {
            previewSheetContent
        }
        #else
        .sheet(
            isPresented: Binding(
                get: { previewIndex != nil },
                set: { if !$0 { previewIndex = nil } }
            )
        ) {
            previewSheetContent
                .frame(minWidth: 720, minHeight: 560)
        }
        #endif
    }

    @ViewBuilder
    private var previewSheetContent: some View {
        if let idx = previewIndex, pages.indices.contains(idx) {
            LocalPagePreviewOverlay(
                pages: $pages,
                currentIndex: Binding(
                    get: { min(previewIndex ?? 0, max(pages.count - 1, 0)) },
                    set: { previewIndex = $0 }
                ),
                onClose: { previewIndex = nil }
            )
        }
    }

    private var controlsBar: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Text("Size")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Picker("Thumbnail Size", selection: Binding(
                    get: { thumbSize },
                    set: { next in
                        thumbSize = next
                        next.save()
                    }
                )) {
                    ForEach(ImportThumbSize.allCases) { size in
                        Text(size.label).tag(size)
                    }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 150)

                Spacer()

                Button("One per page") {
                    for i in pages.indices { pages[i].joinsPrevious = false }
                }
                .font(.caption)
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(disabled || pages.count <= 1)

                Button("One group") {
                    for i in pages.indices { pages[i].joinsPrevious = i > 0 }
                }
                .font(.caption)
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(disabled || pages.count <= 1)
            }

            HStack(spacing: 8) {
                Text("Rotate all")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button { rotateAll(quarterTurns: -1) } label: {
                    Image(systemName: "rotate.left")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(disabled || rotatingAll || rotatingPageId != nil)
                .accessibilityLabel("Rotate all pages left 90 degrees")

                Button { rotateAll(quarterTurns: 2) } label: {
                    Text("180°").font(.caption.weight(.medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(disabled || rotatingAll || rotatingPageId != nil)
                .accessibilityLabel("Rotate all pages 180 degrees")

                Button { rotateAll(quarterTurns: 1) } label: {
                    Image(systemName: "rotate.right")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(disabled || rotatingAll || rotatingPageId != nil)
                .accessibilityLabel("Rotate all pages right 90 degrees")

                if rotatingAll, let p = rotateProgress {
                    ProgressView().controlSize(.small)
                    Text("\(p.done)/\(p.total)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
        }
        .padding(.vertical, 2)
    }

    private func localGroupCard(groupNumber: Int, leaderIndex: Int, indices: [Int]) -> some View {
        let kind = pages[leaderIndex].kind
        let borderColor: Color = switch kind {
        case .toc: .orange
        case .notes: .purple
        case .recipe: .secondary.opacity(0.35)
        }
        let headerTitle: String = switch kind {
        case .toc: "Contents"
        case .notes: "Notes"
        case .recipe: "Recipe \(groupNumber)"
        }

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                HStack(spacing: 4) {
                    Text(headerTitle).font(.subheadline.weight(.semibold))
                    if indices.count > 1 {
                        Text("· \(indices.count) pages")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                PageKindSegmentedControl(
                    selection: Binding(
                        get: { pages.indices.contains(leaderIndex) ? pages[leaderIndex].kind : .recipe },
                        set: { newKind in
                            if pages.indices.contains(leaderIndex) {
                                pages[leaderIndex].kind = newKind
                            }
                        }
                    )
                )
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 6) {
                    ForEach(Array(indices.enumerated()), id: \.element) { posInGroup, pageIdx in
                        let page = pages[pageIdx]
                        localPageThumbCard(
                            page: page,
                            pageIdx: pageIdx,
                            posInGroup: posInGroup + 1,
                            groupSize: indices.count
                        )
                        if posInGroup < indices.count - 1 {
                            splitControlButton {
                                toggleJoin(at: indices[posInGroup + 1])
                            }
                        }
                    }
                }
                .padding(.vertical, 2)
            }
        }
        .padding(10)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(borderColor, lineWidth: kind == .recipe ? 1 : 2)
        )
    }

    private func localPageThumbCard(
        page: ImportPreparedPage,
        pageIdx: Int,
        posInGroup: Int,
        groupSize: Int
    ) -> some View {
        let busy = rotatingAll || rotatingPageId == page.id
        return VStack(spacing: 6) {
            ZStack(alignment: .topTrailing) {
                Button {
                    previewIndex = pageIdx
                } label: {
                    ImportJPEGThumbnail(data: page.thumbJpeg)
                        .frame(width: thumbSize.width, height: thumbSize.height)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .stroke(.secondary.opacity(0.35), lineWidth: 1)
                        )
                        .overlay {
                            if busy {
                                RoundedRectangle(cornerRadius: 6)
                                    .fill(.black.opacity(0.45))
                                    .overlay(ProgressView().tint(.white))
                            }
                        }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Inspect page \(pageIdx + 1) fullscreen")

                Button {
                    removePage(at: pageIdx)
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 18))
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, .black.opacity(0.75))
                }
                .buttonStyle(.plain)
                .offset(x: 4, y: -4)
                .disabled(disabled || busy)
                .accessibilityLabel("Remove page \(pageIdx + 1)")
            }

            HStack(spacing: 4) {
                Button { rotatePage(id: page.id, quarterTurns: -1) } label: {
                    Image(systemName: "rotate.left").font(.caption2)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .disabled(disabled || busy)

                Text("P\(pageIdx + 1)\(groupSize > 1 ? " (\(posInGroup)/\(groupSize))" : "")")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                Button { rotatePage(id: page.id, quarterTurns: 1) } label: {
                    Image(systemName: "rotate.right").font(.caption2)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .disabled(disabled || busy)
            }
        }
        .frame(width: thumbSize.width + 8)
    }

    private func toggleJoin(at pageIndex: Int) {
        guard pageIndex > 0, pages.indices.contains(pageIndex) else { return }
        withAnimation(.easeInOut(duration: 0.18)) {
            pages[pageIndex].joinsPrevious.toggle()
        }
    }

    private func removePage(at index: Int) {
        guard pages.indices.contains(index) else { return }
        withAnimation(.easeInOut(duration: 0.18)) {
            pages.remove(at: index)
            if !pages.isEmpty { pages[0].joinsPrevious = false }
        }
    }

    private func rotatePage(id: UUID, quarterTurns: Int) {
        guard rotatingPageId == nil, !rotatingAll,
              let idx = pages.firstIndex(where: { $0.id == id }) else { return }
        let snapshot = pages[idx]
        rotatingPageId = id
        rotateError = nil
        Task {
            defer { rotatingPageId = nil }
            let rotated = await Task.detached(priority: .userInitiated) {
                autoreleasepool { snapshot.rotated(by: quarterTurns) }
            }.value
            guard let rotated else {
                rotateError = "Couldn't rotate that page."
                return
            }
            if let currentIdx = pages.firstIndex(where: { $0.id == id }) {
                var updated = rotated
                updated.joinsPrevious = pages[currentIdx].joinsPrevious
                updated.kind = pages[currentIdx].kind
                pages[currentIdx] = updated
            }
        }
    }

    private func rotateAll(quarterTurns: Int) {
        guard !rotatingAll, rotatingPageId == nil, !pages.isEmpty else { return }
        let snapshots = pages
        rotatingAll = true
        rotateError = nil
        rotateProgress = (0, snapshots.count)
        Task {
            defer {
                rotatingAll = false
                rotateProgress = nil
            }
            var failed = 0
            for (i, snap) in snapshots.enumerated() {
                let rotated = await Task.detached(priority: .userInitiated) {
                    autoreleasepool { snap.rotated(by: quarterTurns) }
                }.value
                if let rotated, let currentIdx = pages.firstIndex(where: { $0.id == snap.id }) {
                    var updated = rotated
                    updated.joinsPrevious = pages[currentIdx].joinsPrevious
                    updated.kind = pages[currentIdx].kind
                    pages[currentIdx] = updated
                } else {
                    failed += 1
                }
                rotateProgress = (i + 1, snapshots.count)
            }
            if failed > 0 {
                rotateError = "Couldn't rotate \(failed) of \(snapshots.count) page\(snapshots.count == 1 ? "" : "s")."
            }
        }
    }
}

// MARK: - Full-Screen Zoomable Local Page Preview (shared by Camera + Organizer)

/// Full-screen page inspector for locally captured pages. Lets the user:
/// - Pinch-to-zoom / pan / double-tap to inspect text clearly
/// - Flip across recent pages using the bottom thumbnail reel or ← / → buttons
/// - Toggle whether the page is linked to the previous page or starts a new recipe
/// - Switch page type between Recipe / Contents / Notes
/// - Rotate the page left/right (actually rotating the JPEG bytes)
/// - Delete the page
struct LocalPagePreviewOverlay: View {
    @Binding var pages: [ImportPreparedPage]
    @Binding var currentIndex: Int
    let onClose: () -> Void

    @State private var isRotating = false

    private var safeIndex: Int {
        min(max(currentIndex, 0), max(pages.count - 1, 0))
    }

    private var removedSplits: Set<Int> {
        ImportGroupingModel.initialRemovedSplits(joinsPrevious: pages.map(\.joinsPrevious))
    }

    private var groups: [[Int]] {
        ImportGroupingModel.deriveGroups(Array(pages.indices), removedSplits: removedSplits)
    }

    private func groupMembership(for index: Int) -> (groupNumber: Int, totalGroups: Int, posInGroup: Int, groupSize: Int, leaderIndex: Int)? {
        for (gi, grp) in groups.enumerated() {
            if let pos = grp.firstIndex(of: index), let leader = grp.first {
                return (gi + 1, groups.count, pos + 1, grp.count, leader)
            }
        }
        return nil
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if pages.indices.contains(safeIndex) {
                let page = pages[safeIndex]
                let membership = groupMembership(for: safeIndex)
                let leaderIndex = membership?.leaderIndex ?? safeIndex

                VStack(spacing: 0) {
                    // Zoomable full-resolution image
                    ImportZoomableContainer(resetID: "\(page.id)-\(page.fullJpeg.count)-\(safeIndex)") {
                        ImportJPEGThumbnail(data: page.fullJpeg, fits: true)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .overlay {
                        if isRotating {
                            ProgressView()
                                .padding(14)
                                .background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 10))
                                .tint(.white)
                        }
                    }

                    // Bottom thumbnail reel
                    thumbnailReel

                    // Action bar (Recipe/Contents/Notes, Rotate, Link/Split prev & next, Delete)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 10) {
                            PageKindSegmentedControl(
                                selection: Binding(
                                    get: { pages.indices.contains(leaderIndex) ? pages[leaderIndex].kind : .recipe },
                                    set: { newKind in
                                        if pages.indices.contains(leaderIndex) {
                                            pages[leaderIndex].kind = newKind
                                        }
                                    }
                                ),
                                darkStyle: true
                            )

                            Divider().frame(height: 24).overlay(.white.opacity(0.25))

                            Button { rotateCurrent(-1) } label: {
                                Image(systemName: "rotate.left")
                                    .font(.callout)
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 7)
                                    .background(.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
                            }
                            .disabled(isRotating)
                            .accessibilityLabel("Rotate left")

                            Button { rotateCurrent(1) } label: {
                                Image(systemName: "rotate.right")
                                    .font(.callout)
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 7)
                                    .background(.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
                            }
                            .disabled(isRotating)
                            .accessibilityLabel("Rotate right")

                            if safeIndex > 0 {
                                let linkedPrev = pages[safeIndex].joinsPrevious
                                Button {
                                    pages[safeIndex].joinsPrevious.toggle()
                                } label: {
                                    Label(
                                        linkedPrev ? "Split ◀ prev" : "Link ◀ prev",
                                        systemImage: linkedPrev ? "scissors" : "link"
                                    )
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(linkedPrev ? Color.black : Color.white)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 7)
                                    .background(linkedPrev ? Color.cyan : Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
                                }
                            }

                            if safeIndex < pages.count - 1 {
                                let linkedNext = pages[safeIndex + 1].joinsPrevious
                                Button {
                                    pages[safeIndex + 1].joinsPrevious.toggle()
                                } label: {
                                    Label(
                                        linkedNext ? "Split ▶ next" : "Link ▶ next",
                                        systemImage: linkedNext ? "scissors" : "link"
                                    )
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(linkedNext ? Color.black : Color.white)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 7)
                                    .background(linkedNext ? Color.cyan : Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
                                }
                            }

                            Button(role: .destructive) {
                                deleteCurrent()
                            } label: {
                                Image(systemName: "trash")
                                    .font(.callout)
                                    .foregroundStyle(.red)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 7)
                                    .background(.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
                            }
                            .accessibilityLabel("Delete page")
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                    }
                    .overlay(alignment: .top) { Divider().overlay(.white.opacity(0.15)) }

                    // Footer navigation bar
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Page \(safeIndex + 1) of \(pages.count)")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white)
                            if let m = membership {
                                let kindText = pages[leaderIndex].kind.label
                                Text("\(kindText) \(m.groupNumber)/\(m.totalGroups)\(m.groupSize > 1 ? " (pg \(m.posInGroup)/\(m.groupSize))" : "")")
                                    .font(.caption2)
                                    .foregroundStyle(.white.opacity(0.7))
                            }
                        }
                        Spacer()
                        Button {
                            if safeIndex > 0 { currentIndex = safeIndex - 1 }
                        } label: {
                            Image(systemName: "chevron.left")
                                .font(.callout.weight(.semibold))
                                .foregroundStyle(.white)
                                .frame(width: 38, height: 34)
                                .background(.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
                        }
                        .disabled(safeIndex == 0)
                        .opacity(safeIndex == 0 ? 0.35 : 1)
                        .keyboardShortcut(.leftArrow, modifiers: [])

                        Button {
                            if safeIndex < pages.count - 1 { currentIndex = safeIndex + 1 }
                        } label: {
                            Image(systemName: "chevron.right")
                                .font(.callout.weight(.semibold))
                                .foregroundStyle(.white)
                                .frame(width: 38, height: 34)
                                .background(.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
                        }
                        .disabled(safeIndex >= pages.count - 1)
                        .opacity(safeIndex >= pages.count - 1 ? 0.35 : 1)
                        .keyboardShortcut(.rightArrow, modifiers: [])

                        Button("Done", action: onClose)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(.white, in: RoundedRectangle(cornerRadius: 8))
                            .keyboardShortcut(.escape, modifiers: [])
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 4)
                    .padding(.bottom, 10)
                }
            }
        }
        .preferredColorScheme(.dark)
        .onChange(of: pages.count) { _, count in
            if count == 0 {
                onClose()
            } else if currentIndex >= count {
                currentIndex = count - 1
            }
        }
    }

    private var thumbnailReel: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 6) {
                    ForEach(Array(pages.enumerated()), id: \.element.id) { idx, p in
                        let isActive = idx == safeIndex
                        let isLinked = p.joinsPrevious && idx > 0
                        Button {
                            currentIndex = idx
                        } label: {
                            ZStack(alignment: .bottom) {
                                ImportJPEGThumbnail(data: p.thumbJpeg)
                                    .frame(width: 48, height: 64)
                                    .clipShape(RoundedRectangle(cornerRadius: 5))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 5)
                                            .stroke(
                                                isActive ? Color.white : (isLinked ? Color.cyan.opacity(0.75) : Color.white.opacity(0.3)),
                                                lineWidth: isActive ? 2.5 : 1.5
                                            )
                                    )
                                Text("\(idx + 1)")
                                    .font(.system(size: 10, weight: .semibold).monospacedDigit())
                                    .foregroundStyle(.white)
                                    .frame(maxWidth: .infinity)
                                    .background(.black.opacity(0.65))
                                    .clipShape(UnevenRoundedRectangle(bottomLeadingRadius: 5, bottomTrailingRadius: 5))
                            }
                            .overlay(alignment: .topLeading) {
                                if isLinked {
                                    Image(systemName: "link")
                                        .font(.system(size: 8, weight: .bold))
                                        .foregroundStyle(.white)
                                        .padding(2)
                                        .background(Color.cyan, in: RoundedRectangle(cornerRadius: 3))
                                        .padding(2)
                                } else if p.kind != .recipe {
                                    Image(systemName: p.kind == .toc ? "list.bullet.rectangle" : "note.text")
                                        .font(.system(size: 8, weight: .bold))
                                        .foregroundStyle(p.kind == .toc ? Color.black : Color.white)
                                        .padding(2)
                                        .background(p.kind == .toc ? Color.orange : Color.purple, in: RoundedRectangle(cornerRadius: 3))
                                        .padding(2)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                        .id(p.id)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
            .onChange(of: safeIndex) { _, idx in
                if pages.indices.contains(idx) {
                    withAnimation(.easeOut(duration: 0.2)) {
                        proxy.scrollTo(pages[idx].id, anchor: .center)
                    }
                }
            }
        }
        .overlay(alignment: .top) { Divider().overlay(.white.opacity(0.15)) }
    }

    private func rotateCurrent(_ quarterTurns: Int) {
        guard !isRotating, pages.indices.contains(safeIndex) else { return }
        let targetId = pages[safeIndex].id
        let snapshot = pages[safeIndex]
        isRotating = true
        Task {
            defer { isRotating = false }
            let rotated = await Task.detached(priority: .userInitiated) {
                autoreleasepool { snapshot.rotated(by: quarterTurns) }
            }.value
            if let rotated, let idx = pages.firstIndex(where: { $0.id == targetId }) {
                var updated = rotated
                updated.joinsPrevious = pages[idx].joinsPrevious
                updated.kind = pages[idx].kind
                pages[idx] = updated
            }
        }
    }

    private func deleteCurrent() {
        guard pages.indices.contains(safeIndex) else { return }
        pages.remove(at: safeIndex)
        if !pages.isEmpty { pages[0].joinsPrevious = false }
        if pages.isEmpty {
            onClose()
        } else if safeIndex >= pages.count {
            currentIndex = pages.count - 1
        }
    }
}

// MARK: - Server-Backed Batch Organizer (parity with web ImportGroupingPage)

/// Organize an uploaded batch in two modes (matching `ImportGroupingPage.tsx`):
/// - **Pre-OCR** (`AWAITING_GROUPING` items): set page types, adjust merge/split
///   boundaries, rotate pages, then confirm (`import_finalize_grouping` + `ocr_kick`).
/// - **Reorganize** (already-OCR'd batch): re-merge, Ungroup (`import_split_item`),
///   re-tag (`import_set_item_kind`), or rotate pages — only changed pages are re-OCR'd.
struct ImportGroupingView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    let batchId: String
    let batchName: String
    let initialMerges: Set<Int>
    let onComplete: @MainActor () -> Void

    @State private var items: [ImportItem] = []
    @State private var removedSplits: Set<Int>
    @State private var modeOverrides: [String: ImportPageKind] = [:]
    @State private var thumbSize: ImportThumbSize = .load()
    @State private var previewIndex: Int?
    @State private var rotationVersion: [String: Int] = [:]
    @State private var rotatingId: String?
    @State private var rotatingAll = false
    @State private var rotateAllProgress: (done: Int, total: Int)?
    @State private var splittingId: String?
    @State private var isLoading = false
    @State private var isConfirming = false
    @State private var showReorgConfirm = false
    @State private var errorMessage: String?

    init(
        batchId: String,
        batchName: String = "Organize Pages",
        initialMerges: Set<Int> = [],
        onComplete: @escaping @MainActor () -> Void = {}
    ) {
        self.batchId = batchId
        self.batchName = batchName
        self.initialMerges = initialMerges
        self.onComplete = onComplete
        _removedSplits = State(initialValue: initialMerges)
    }

    private var hasAwaiting: Bool {
        items.contains { $0.status == .awaitingGrouping }
    }

    private var groupable: [ImportItem] {
        let kept = hasAwaiting
            ? items.filter { $0.status == .awaitingGrouping }
            : items.filter { $0.status != .discarded }
        return kept.sorted { $0.pageIndex < $1.pageIndex }
    }

    private var groups: [[ImportItem]] {
        ImportGroupingModel.deriveGroups(groupable, removedSplits: removedSplits)
    }

    private func effectiveKind(for leader: ImportItem) -> ImportPageKind {
        modeOverrides[leader.id] ?? ImportPageKind(wire: leader.kind)
    }

    private var reorgChangeCount: Int {
        let multiItemPages = groups.reduce(0) { $0 + ($1.count > 1 ? $1.count : 0) }
        let rotatedSingletons = groups.filter { $0.count == 1 && (rotationVersion[$0[0].id] ?? 0) > 0 }.count
        let kindChanged = groups.filter { effectiveKind(for: $0[0]) != ImportPageKind(wire: $0[0].kind) }.count
        return multiItemPages + rotatedSingletons + kindChanged
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                summaryHeader

                if isLoading && items.isEmpty {
                    HStack { Spacer(); ProgressView("Loading pages…"); Spacer() }
                        .padding(.vertical, 40)
                } else if groupable.isEmpty {
                    ContentUnavailableView(
                        "Nothing to Organize",
                        systemImage: "doc.text.image",
                        description: Text("All pages in this batch have been discarded or none were uploaded yet.")
                    )
                } else {
                    Text(
                        hasAwaiting
                            ? "Each page is its own group by default. Tap any page to view it fullscreen, merge adjacent groups, split with ✂, rotate, or set Recipe / Contents / Notes."
                            : "This batch has already been OCR'd. Re-merge, ungroup, rotate, or re-tag pages — only the pages you change will be re-OCR'd."
                    )
                    .font(.footnote)
                    .foregroundStyle(.secondary)

                    let indexById = Dictionary(uniqueKeysWithValues: groupable.enumerated().map { ($0.element.id, $0.offset) })
                    VStack(spacing: 10) {
                        ForEach(Array(groups.enumerated()), id: \.offset) { gi, group in
                            remoteGroupCard(groupNumber: gi + 1, group: group, indexById: indexById)
                            if gi < groups.count - 1, let last = group.last, let lastIdx = indexById[last.id] {
                                mergeDividerButton {
                                    withAnimation(.easeInOut(duration: 0.18)) {
                                        removedSplits = ImportGroupingModel.toggleSplit(removedSplits, at: lastIdx)
                                    }
                                }
                            }
                        }
                    }
                }

                if let errorMessage {
                    Label(errorMessage, systemImage: "exclamationmark.triangle")
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
            }
            .padding()
        }
        .safeAreaInset(edge: .bottom) {
            confirmFooter
        }
        .navigationTitle("Organize Pages")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task { await loadItems() }
        .confirmationDialog(
            "Apply Changes & Re-OCR?",
            isPresented: $showReorgConfirm,
            titleVisibility: .visible
        ) {
            Button("Apply & Re-OCR \(reorgChangeCount) Page\(reorgChangeCount == 1 ? "" : "s")") {
                Task { await confirmReorganize() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Only the modified pages will be re-OCR'd using your current OCR settings.")
        }
        #if os(iOS)
        .fullScreenCover(
            isPresented: Binding(
                get: { previewIndex != nil },
                set: { if !$0 { previewIndex = nil } }
            )
        ) {
            remotePreviewSheet
        }
        #else
        .sheet(
            isPresented: Binding(
                get: { previewIndex != nil },
                set: { if !$0 { previewIndex = nil } }
            )
        ) {
            remotePreviewSheet
                .frame(minWidth: 720, minHeight: 560)
        }
        #endif
    }

    @ViewBuilder
    private var remotePreviewSheet: some View {
        if let idx = previewIndex, groupable.indices.contains(idx) {
            RemotePagePreviewOverlay(
                orderedItems: groupable,
                groups: groups,
                removedSplits: removedSplits,
                currentIndex: Binding(
                    get: { min(previewIndex ?? 0, max(groupable.count - 1, 0)) },
                    set: { previewIndex = $0 }
                ),
                effectiveKind: effectiveKind(for:),
                rotationVersion: rotationVersion,
                isRotating: rotatingAll || rotatingId != nil,
                onSetKind: { leaderId, kind in modeOverrides[leaderId] = kind },
                onToggleSplit: { splitIdx in
                    removedSplits = ImportGroupingModel.toggleSplit(removedSplits, at: splitIdx)
                },
                onRotate: { item, turns in Task { await rotateRemote(item: item, quarterTurns: turns) } },
                onClose: { previewIndex = nil }
            )
        }
    }

    private var summaryHeader: some View {
        let multiCount = groups.filter { $0.count > 1 }.count
        return VStack(alignment: .leading, spacing: 10) {
            Text(batchName)
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack {
                Text("\(groups.count) group\(groups.count == 1 ? "" : "s") from \(groupable.count) page\(groupable.count == 1 ? "" : "s")\(multiCount > 0 ? " · \(multiCount) multi-page" : "")")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Button("One per page") { removedSplits = [] }
                    .font(.caption)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(groupable.count <= 1)
                Button("One group") { removedSplits = ImportGroupingModel.mergeAllSplits(pageCount: groupable.count) }
                    .font(.caption)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(groupable.count <= 1)
            }

            HStack(spacing: 10) {
                Text("Size").font(.caption).foregroundStyle(.secondary)
                Picker("Thumbnail Size", selection: Binding(
                    get: { thumbSize },
                    set: { next in
                        thumbSize = next
                        next.save()
                    }
                )) {
                    ForEach(ImportThumbSize.allCases) { size in
                        Text(size.label).tag(size)
                    }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 140)

                Spacer()

                Text("Rotate all").font(.caption).foregroundStyle(.secondary)
                Button { Task { await rotateAllRemote(quarterTurns: -1) } } label: { Image(systemName: "rotate.left") }
                    .buttonStyle(.bordered).controlSize(.small)
                    .disabled(rotatingAll || rotatingId != nil || groupable.isEmpty)
                Button { Task { await rotateAllRemote(quarterTurns: 2) } } label: { Text("180°").font(.caption) }
                    .buttonStyle(.bordered).controlSize(.small)
                    .disabled(rotatingAll || rotatingId != nil || groupable.isEmpty)
                Button { Task { await rotateAllRemote(quarterTurns: 1) } } label: { Image(systemName: "rotate.right") }
                    .buttonStyle(.bordered).controlSize(.small)
                    .disabled(rotatingAll || rotatingId != nil || groupable.isEmpty)
            }

            if rotatingAll, let p = rotateAllProgress {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Rotating \(p.done)/\(p.total)…").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .padding(12)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
    }

    private func remoteGroupCard(
        groupNumber: Int,
        group: [ImportItem],
        indexById: [String: Int]
    ) -> some View {
        let leader = group[0]
        let kind = effectiveKind(for: leader)
        let borderColor: Color = switch kind {
        case .toc: .orange
        case .notes: .purple
        case .recipe: .secondary.opacity(0.35)
        }
        let label: String = switch kind {
        case .toc: "Contents"
        case .notes: "Notes"
        case .recipe: "Recipe \(groupNumber)"
        }
        let showUngroup = !hasAwaiting && !leader.extraStoragePaths.isEmpty

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text(label).font(.subheadline.weight(.semibold))
                        if group.count > 1 {
                            Text("· \(group.count) pages").font(.caption).foregroundStyle(.secondary)
                        } else if showUngroup {
                            Text("· spans \(leader.pageCount) pages").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    if showUngroup {
                        Button {
                            Task { await ungroup(leader) }
                        } label: {
                            Text(splittingId == leader.id ? "Ungrouping…" : "Ungroup (\(leader.pageCount) pages)")
                                .font(.caption)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .disabled(splittingId != nil)
                    }
                }
                Spacer()
                PageKindSegmentedControl(
                    selection: Binding(
                        get: { effectiveKind(for: leader) },
                        set: { modeOverrides[leader.id] = $0 }
                    )
                )
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 6) {
                    ForEach(Array(group.enumerated()), id: \.element.id) { posInGroup, item in
                        let idxInBatch = indexById[item.id] ?? 0
                        let busy = rotatingAll || rotatingId == item.id
                        VStack(spacing: 6) {
                            Button {
                                previewIndex = idxInBatch
                            } label: {
                                ImportStorageThumbnail(
                                    path: item.thumbPath ?? item.storagePath,
                                    reloadToken: rotationVersion[item.id] ?? 0
                                )
                                .frame(width: thumbSize.width, height: thumbSize.height)
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6)
                                        .stroke(.secondary.opacity(0.35), lineWidth: 1)
                                )
                                .overlay {
                                    if busy {
                                        RoundedRectangle(cornerRadius: 6)
                                            .fill(.black.opacity(0.45))
                                            .overlay(ProgressView().tint(.white))
                                    }
                                }
                            }
                            .buttonStyle(.plain)

                            HStack(spacing: 4) {
                                Button { Task { await rotateRemote(item: item, quarterTurns: -1) } } label: {
                                    Image(systemName: "rotate.left").font(.caption2)
                                }
                                .buttonStyle(.bordered).controlSize(.mini)
                                .disabled(busy)

                                Text("P\(item.pageIndex + 1)\(group.count > 1 ? " (\(posInGroup + 1)/\(group.count))" : "")")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)

                                Button { Task { await rotateRemote(item: item, quarterTurns: 1) } } label: {
                                    Image(systemName: "rotate.right").font(.caption2)
                                }
                                .buttonStyle(.bordered).controlSize(.mini)
                                .disabled(busy)
                            }
                        }
                        .frame(width: thumbSize.width + 8)

                        if posInGroup < group.count - 1 {
                            splitControlButton {
                                withAnimation(.easeInOut(duration: 0.18)) {
                                    removedSplits = ImportGroupingModel.toggleSplit(removedSplits, at: idxInBatch)
                                }
                            }
                        }
                    }
                }
                .padding(.vertical, 2)
            }
        }
        .padding(10)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(borderColor, lineWidth: kind == .recipe ? 1 : 2)
        )
    }

    private var confirmFooter: some View {
        let title: String = if hasAwaiting {
            isConfirming ? "Starting OCR…" : "Start OCR on \(groups.count) Page Group\(groups.count == 1 ? "" : "s")"
        } else if isConfirming {
            "Applying…"
        } else if reorgChangeCount == 0 {
            "Done"
        } else {
            "Apply & Re-OCR \(reorgChangeCount) Page\(reorgChangeCount == 1 ? "" : "s")"
        }

        return HStack(spacing: 12) {
            Button {
                if hasAwaiting {
                    Task { await confirmPreOcr() }
                } else if reorgChangeCount == 0 {
                    dismiss()
                } else {
                    showReorgConfirm = true
                }
            } label: {
                HStack {
                    if isConfirming { ProgressView().controlSize(.small) }
                    Text(title).font(.subheadline.weight(.semibold))
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(isConfirming || groupable.isEmpty || rotatingAll || rotatingId != nil)
        }
        .padding(.horizontal)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial)
    }

    // MARK: - Actions

    private func loadItems() async {
        guard model.canUseCloudImport else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            items = try await model.supabaseClient.listImportItems(batchId: batchId)
            errorMessage = nil
        } catch {
            errorMessage = importErrorMessage(error)
        }
    }

    private func rotateRemote(item: ImportItem, quarterTurns: Int) async {
        guard rotatingId == nil, !rotatingAll else { return }
        rotatingId = item.id
        errorMessage = nil
        defer { rotatingId = nil }
        do {
            try await rotateRemoteItemBytes(item: item, quarterTurns: quarterTurns)
            rotationVersion[item.id, default: 0] += 1
        } catch {
            errorMessage = "Couldn't rotate page \(item.pageIndex + 1): \(importErrorMessage(error))"
        }
    }

    private func rotateAllRemote(quarterTurns: Int) async {
        guard !rotatingAll, rotatingId == nil, !groupable.isEmpty else { return }
        let targets = groupable
        rotatingAll = true
        errorMessage = nil
        rotateAllProgress = (0, targets.count)
        defer {
            rotatingAll = false
            rotateAllProgress = nil
        }
        var failures = 0
        for (i, item) in targets.enumerated() {
            do {
                try await rotateRemoteItemBytes(item: item, quarterTurns: quarterTurns)
                rotationVersion[item.id, default: 0] += 1
            } catch {
                failures += 1
            }
            rotateAllProgress = (i + 1, targets.count)
        }
        if failures > 0 {
            errorMessage = "Couldn't rotate \(failures) of \(targets.count) pages."
        }
    }

    private func rotateRemoteItemBytes(item: ImportItem, quarterTurns: Int) async throws {
        let raw = try await model.supabaseClient.downloadImportImage(path: item.storagePath)
        let rotated = await Task.detached(priority: .userInitiated) {
            autoreleasepool { ImportImageProcessor.rotate(jpegData: raw, quarterTurns: quarterTurns) }
        }.value
        guard let rotated else {
            throw ImportFunctionError(code: "ROTATE_FAILED", message: "Image could not be decoded for rotation.")
        }
        try await model.supabaseClient.replaceImportItemImage(
            storagePath: item.storagePath,
            thumbPath: item.thumbPath,
            fullJpeg: rotated.fullJpeg,
            thumbJpeg: rotated.thumbJpeg
        )
    }

    private func ungroup(_ leader: ImportItem) async {
        guard splittingId == nil else { return }
        splittingId = leader.id
        errorMessage = nil
        defer { splittingId = nil }
        do {
            try await model.supabaseClient.splitImportItem(primaryId: leader.id)
            try? await model.supabaseClient.kickOcr(batchId: batchId)
            await loadItems()
            onComplete()
        } catch {
            errorMessage = "Couldn't ungroup this recipe: \(importErrorMessage(error))"
        }
    }

    private func confirmPreOcr() async {
        guard !groupable.isEmpty else { return }
        isConfirming = true
        errorMessage = nil
        defer { isConfirming = false }
        do {
            let client = model.supabaseClient
            for g in groups {
                let leader = g[0]
                let desired = effectiveKind(for: leader)
                if desired != ImportPageKind(wire: leader.kind) {
                    try await client.updateImportItemKindPreOcr(itemId: leader.id, kind: desired)
                }
            }
            try await client.finalizeImportGrouping(
                batchId: batchId,
                groups: ImportGroupingModel.buildFinalizePayload(groups)
            )
            try? await client.kickOcr(batchId: batchId)
            onComplete()
            dismiss()
        } catch {
            errorMessage = importErrorMessage(error)
        }
    }

    private func confirmReorganize() async {
        isConfirming = true
        errorMessage = nil
        defer { isConfirming = false }
        do {
            let client = model.supabaseClient
            let cfg = try? await client.getEffectiveOcrConfig(fallback: FallbackModelPrefs.load().resolved)
            var rearmed: Set<String> = []
            for g in groups {
                let leader = g[0]
                let desired = effectiveKind(for: leader)
                if desired != ImportPageKind(wire: leader.kind) {
                    try await client.setImportItemKind(itemId: leader.id, kind: desired)
                    rearmed.insert(leader.id)
                }
            }
            for g in groups where g.count > 1 {
                try await client.mergeImportItems(primaryId: g[0].id, absorbIds: g.dropFirst().map(\.id))
            }
            for g in groups where g.count == 1 {
                let item = g[0]
                if (rotationVersion[item.id] ?? 0) > 0 && !rearmed.contains(item.id) {
                    try await client.resetImportItem(itemId: item.id, config: cfg)
                }
            }
            try? await client.kickOcr(batchId: batchId)
            onComplete()
            dismiss()
        } catch {
            errorMessage = importErrorMessage(error)
        }
    }
}

// MARK: - Full-Screen Remote Page Preview Overlay

private struct RemotePagePreviewOverlay: View {
    let orderedItems: [ImportItem]
    let groups: [[ImportItem]]
    let removedSplits: Set<Int>
    @Binding var currentIndex: Int
    let effectiveKind: (ImportItem) -> ImportPageKind
    let rotationVersion: [String: Int]
    let isRotating: Bool
    let onSetKind: (String, ImportPageKind) -> Void
    let onToggleSplit: (Int) -> Void
    let onRotate: (ImportItem, Int) -> Void
    let onClose: () -> Void

    private var safeIndex: Int {
        min(max(currentIndex, 0), max(orderedItems.count - 1, 0))
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if orderedItems.indices.contains(safeIndex) {
                let item = orderedItems[safeIndex]
                let groupPos = groups.enumerated().first { $0.element.contains(where: { $0.id == item.id }) }
                let leader = groupPos?.element.first ?? item
                let pageInGroup = (groupPos?.element.firstIndex(where: { $0.id == item.id }) ?? 0) + 1
                let groupSize = groupPos?.element.count ?? 1

                VStack(spacing: 0) {
                    ImportZoomableContainer(resetID: "\(item.id)-\(rotationVersion[item.id] ?? 0)-\(safeIndex)") {
                        ImportStorageThumbnail(
                            path: item.storagePath,
                            fits: true,
                            reloadToken: rotationVersion[item.id] ?? 0
                        )
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .overlay {
                        if isRotating {
                            ProgressView()
                                .padding(14)
                                .background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 10))
                                .tint(.white)
                        }
                    }

                    // Bottom thumbnail reel
                    ScrollViewReader { proxy in
                        ScrollView(.horizontal, showsIndicators: false) {
                            LazyHStack(spacing: 6) {
                                ForEach(Array(orderedItems.enumerated()), id: \.element.id) { idx, it in
                                    let active = idx == safeIndex
                                    Button {
                                        currentIndex = idx
                                    } label: {
                                        ImportStorageThumbnail(
                                            path: it.thumbPath ?? it.storagePath,
                                            reloadToken: rotationVersion[it.id] ?? 0
                                        )
                                        .frame(width: 48, height: 64)
                                        .clipShape(RoundedRectangle(cornerRadius: 5))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 5)
                                                .stroke(active ? Color.white : Color.white.opacity(0.3), lineWidth: active ? 2.5 : 1)
                                        )
                                    }
                                    .buttonStyle(.plain)
                                    .id(it.id)
                                }
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                        }
                        .onChange(of: safeIndex) { _, idx in
                            if orderedItems.indices.contains(idx) {
                                withAnimation(.easeOut(duration: 0.2)) {
                                    proxy.scrollTo(orderedItems[idx].id, anchor: .center)
                                }
                            }
                        }
                    }
                    .overlay(alignment: .top) { Divider().overlay(.white.opacity(0.15)) }

                    // Action row
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 10) {
                            PageKindSegmentedControl(
                                selection: Binding(
                                    get: { effectiveKind(leader) },
                                    set: { onSetKind(leader.id, $0) }
                                ),
                                darkStyle: true
                            )
                            Divider().frame(height: 24).overlay(.white.opacity(0.25))
                            Button { onRotate(item, -1) } label: {
                                Image(systemName: "rotate.left")
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 10).padding(.vertical, 7)
                                    .background(.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
                            }
                            .disabled(isRotating)
                            Button { onRotate(item, 1) } label: {
                                Image(systemName: "rotate.right")
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 10).padding(.vertical, 7)
                                    .background(.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
                            }
                            .disabled(isRotating)

                            if safeIndex > 0 {
                                let mergedPrev = removedSplits.contains(safeIndex - 1)
                                Button {
                                    onToggleSplit(safeIndex - 1)
                                } label: {
                                    Label(mergedPrev ? "Split ◀ prev" : "Merge ◀ prev", systemImage: mergedPrev ? "scissors" : "link")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(mergedPrev ? Color.black : Color.white)
                                        .padding(.horizontal, 10).padding(.vertical, 7)
                                        .background(mergedPrev ? Color.cyan : Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
                                }
                            }
                            if safeIndex < orderedItems.count - 1 {
                                let mergedNext = removedSplits.contains(safeIndex)
                                Button {
                                    onToggleSplit(safeIndex)
                                } label: {
                                    Label(mergedNext ? "Split ▶ next" : "Merge ▶ next", systemImage: mergedNext ? "scissors" : "link")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(mergedNext ? Color.black : Color.white)
                                        .padding(.horizontal, 10).padding(.vertical, 7)
                                        .background(mergedNext ? Color.cyan : Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
                                }
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                    }
                    .overlay(alignment: .top) { Divider().overlay(.white.opacity(0.15)) }

                    // Footer bar
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Page \(item.pageIndex + 1) · \(safeIndex + 1)/\(orderedItems.count)")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white)
                            if let gi = groupPos?.offset {
                                Text("\(effectiveKind(leader).label) \(gi + 1)/\(groups.count)\(groupSize > 1 ? " (pg \(pageInGroup)/\(groupSize))" : "")")
                                    .font(.caption2)
                                    .foregroundStyle(.white.opacity(0.7))
                            }
                        }
                        Spacer()
                        Button {
                            if safeIndex > 0 { currentIndex = safeIndex - 1 }
                        } label: {
                            Image(systemName: "chevron.left")
                                .foregroundStyle(.white)
                                .frame(width: 38, height: 34)
                                .background(.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
                        }
                        .disabled(safeIndex == 0)
                        .opacity(safeIndex == 0 ? 0.35 : 1)
                        .keyboardShortcut(.leftArrow, modifiers: [])

                        Button {
                            if safeIndex < orderedItems.count - 1 { currentIndex = safeIndex + 1 }
                        } label: {
                            Image(systemName: "chevron.right")
                                .foregroundStyle(.white)
                                .frame(width: 38, height: 34)
                                .background(.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
                        }
                        .disabled(safeIndex >= orderedItems.count - 1)
                        .opacity(safeIndex >= orderedItems.count - 1 ? 0.35 : 1)
                        .keyboardShortcut(.rightArrow, modifiers: [])

                        Button("Close", action: onClose)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 14).padding(.vertical, 7)
                            .background(.white, in: RoundedRectangle(cornerRadius: 8))
                            .keyboardShortcut(.escape, modifiers: [])
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 4)
                    .padding(.bottom, 10)
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}

// MARK: - Shared UI Controls

struct PageKindSegmentedControl: View {
    @Binding var selection: ImportPageKind
    var darkStyle = false

    var body: some View {
        HStack(spacing: 0) {
            ForEach(ImportPageKind.allCases, id: \.self) { kind in
                let active = selection == kind
                Button {
                    selection = kind
                } label: {
                    Text(kind.label)
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 6)
                        .foregroundStyle(foreground(active: active))
                        .background(background(active: active))
                }
                .buttonStyle(.plain)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 7))
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .stroke(darkStyle ? Color.white.opacity(0.25) : Color.secondary.opacity(0.35), lineWidth: 1)
        )
    }

    private func foreground(active: Bool) -> Color {
        if darkStyle {
            return active ? .black : .white.opacity(0.85)
        }
        return active ? .white : .primary
    }

    private func background(active: Bool) -> Color {
        if darkStyle {
            return active ? .white : .clear
        }
        return active ? .accentColor : .clear
    }
}

private func splitControlButton(action: @escaping () -> Void) -> some View {
    Button(action: action) {
        Image(systemName: "scissors")
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(width: 28)
            .frame(minHeight: 84)
            .background(.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
    }
    .buttonStyle(.plain)
    .accessibilityLabel("Split into a new recipe here")
}

private func mergeDividerButton(action: @escaping () -> Void) -> some View {
    Button(action: action) {
        Label("Merge with next group", systemImage: "link")
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
                    .foregroundStyle(.secondary.opacity(0.45))
            )
    }
    .buttonStyle(.plain)
}
