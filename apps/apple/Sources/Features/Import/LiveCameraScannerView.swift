import CookYourBooksSync
import SwiftUI
#if os(iOS)
import AVFoundation
import MediaPlayer
import UIKit

/// Full-screen live-viewfinder camera for rapid "speed scanning" of cookbook
/// pages — native SwiftUI + AVFoundation parity with web `CameraScanner.tsx`
/// and Capacitor `CybVolumeButtonPlugin.swift`.
///
/// Key workflows:
/// - **Volume DOWN** (or main shutter): capture a new recipe page.
/// - **Volume UP** (or **Join** shutter): capture and link to the previous page
///   (multi-page recipe).
/// - **Contents** / **Notes** shutters: capture and tag as Table of Contents or
///   Notes directly.
/// - **Recent-pages thumbnail strip**: overlaid along the bottom of the
///   viewfinder; tap any thumbnail to enlarge it, pinch-to-zoom, toggle whether
///   it continues the previous page, change Recipe / Contents / Notes, rotate,
///   or delete it.
struct LiveCameraScannerView: View {
    let maxShots: Int
    /// Remaining prepared-JPEG byte budget of the destination batch; captures
    /// that would exceed it are refused here, while the pages still exist
    /// only in scanner memory, instead of being dropped after dismissal.
    let maxBytes: Int
    let onDone: @MainActor ([ImportPreparedPage]) -> Void
    let onCancel: @MainActor () -> Void
    let onFallbackToDocumentScanner: (@MainActor () -> Void)?

    @State private var camera = LiveCameraController()
    @State private var volumeMonitor = VolumeButtonShutterMonitor()
    @State private var shots: [ImportPreparedPage] = []
    @State private var flashOpacity: Double = 0
    @State private var toastText: String?
    @State private var toastTask: Task<Void, Never>?
    @State private var showHelp = !ScannerTutorialStore.hasSeen
    @State private var previewIndex: Int?
    @State private var confirmingDiscard = false
    @State private var isCapturing = false
    @State private var lastShutterAt: Date = .distantPast
    @State private var focusPoint: CGPoint?
    @State private var focusFadeTask: Task<Void, Never>?
    @State private var errorMessage: String?

    private static let shutterDebounceSeconds: TimeInterval = 0.35

    init(
        maxShots: Int = 120,
        maxBytes: Int = .max,
        onDone: @escaping @MainActor ([ImportPreparedPage]) -> Void,
        onCancel: @escaping @MainActor () -> Void,
        onFallbackToDocumentScanner: (@MainActor () -> Void)? = nil
    ) {
        self.maxShots = maxShots
        self.maxBytes = maxBytes
        self.onDone = onDone
        self.onCancel = onCancel
        self.onFallbackToDocumentScanner = onFallbackToDocumentScanner
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VStack(spacing: 0) {
                topBar
                viewfinderArea
                shutterBar
            }
        }
        .preferredColorScheme(.dark)
        .statusBarHidden(false)
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            camera.start()
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            volumeMonitor.stop()
            camera.stop()
            toastTask?.cancel()
            focusFadeTask?.cancel()
        }
        .onChange(of: camera.status) { _, status in
            if status == .live {
                volumeMonitor.start { direction in
                    let joins = direction.joinsPrevious(existingPageCount: shots.count)
                    triggerCapture(joinsPrevious: joins, kind: .recipe, viaVolume: direction)
                }
            } else {
                volumeMonitor.stop()
            }
        }
        .onChange(of: previewIndex) { _, idx in
            // Pause volume shutter while inspecting an enlarged thumbnail so
            // volume buttons don't unexpectedly fire the camera behind the sheet.
            if idx != nil {
                volumeMonitor.pause()
            } else if camera.status == .live {
                volumeMonitor.resumeIfStarted()
            }
        }
        .sheet(isPresented: $showHelp, onDismiss: {
            ScannerTutorialStore.markSeen()
        }) {
            ScannerHelpSheet {
                ScannerTutorialStore.markSeen()
                showHelp = false
            }
            .presentationDetents([.medium, .large])
        }
        .fullScreenCover(
            isPresented: Binding(
                get: { previewIndex != nil },
                set: { if !$0 { previewIndex = nil } }
            )
        ) {
            if let idx = previewIndex, shots.indices.contains(idx) {
                LocalPagePreviewOverlay(
                    pages: $shots,
                    currentIndex: Binding(
                        get: { min(previewIndex ?? 0, max(shots.count - 1, 0)) },
                        set: { previewIndex = $0 }
                    ),
                    onClose: { previewIndex = nil }
                )
            }
        }
        .confirmationDialog(
            "Discard \(shots.count) scanned page\(shots.count == 1 ? "" : "s")?",
            isPresented: $confirmingDiscard,
            titleVisibility: .visible
        ) {
            Button("Discard Pages", role: .destructive) {
                guard !isCapturing else { return }
                onCancel()
            }
            .disabled(isCapturing)
            Button("Keep Scanning", role: .cancel) {}
        }
    }

    private var usedBytes: Int {
        shots.reduce(0) { $0 + $1.fullJpeg.count + $1.thumbJpeg.count }
    }

    /// Hand the shots back — never while a capture is still being processed,
    /// or that last photo would be dropped.
    private func finish() {
        guard !isCapturing else { return }
        if shots.isEmpty {
            onCancel()
        } else {
            onDone(shots)
        }
    }

    // MARK: - Top Bar

    private var topBar: some View {
        HStack(spacing: 12) {
            Button {
                guard !isCapturing else { return }
                if shots.isEmpty {
                    onCancel()
                } else {
                    confirmingDiscard = true
                }
            } label: {
                Image(systemName: "xmark")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(width: 40, height: 40)
                    .background(.white.opacity(0.14), in: Circle())
            }
            .disabled(isCapturing)
            .accessibilityLabel("Close scanner")

            Spacer()

            VStack(spacing: 1) {
                Text("\(shots.count) / \(maxShots)")
                    .font(.subheadline.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.white)
                if !shots.isEmpty {
                    let groupCount = ImportPagePlanner.plan(shots.map(\.upload)).count
                    Text("\(groupCount) \(groupCount == 1 ? "item" : "items")")
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.7))
                }
            }

            Spacer()

            HStack(spacing: 8) {
                if camera.isTorchAvailable {
                    Button {
                        camera.toggleTorch()
                    } label: {
                        Image(systemName: camera.isTorchOn ? "flashlight.on.fill" : "flashlight.off.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(camera.isTorchOn ? Color.black : Color.white)
                            .frame(width: 36, height: 36)
                            .background(camera.isTorchOn ? Color.yellow : Color.white.opacity(0.14), in: Circle())
                    }
                    .accessibilityLabel("Toggle flashlight")
                }

                Button {
                    showHelp = true
                } label: {
                    Image(systemName: "questionmark")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 36, height: 36)
                        .background(.white.opacity(0.14), in: Circle())
                }
                .accessibilityLabel("Scanner help")

                Button(action: finish) {
                    Text("Done")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(shots.isEmpty || isCapturing ? Color.orange.opacity(0.35) : Color.orange, in: Capsule())
                }
                .disabled(shots.isEmpty || isCapturing)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color.black)
    }

    // MARK: - Viewfinder & Overlaid Recent Strip

    private var viewfinderArea: some View {
        GeometryReader { geo in
            ZStack {
                CameraPreviewRepresentable(
                    session: camera.session,
                    volumeViewHost: { host in volumeMonitor.attachVolumeView(to: host) },
                    onTapToFocus: { devicePoint, viewPoint in
                        camera.focus(at: devicePoint)
                        showFocusIndicator(at: viewPoint)
                    }
                )
                .opacity(camera.status == .live ? 1 : 0)

                if camera.status != .live {
                    cameraStatusPlaceholder
                }

                if let pt = focusPoint {
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(Color.yellow, lineWidth: 2)
                        .frame(width: 68, height: 68)
                        .position(pt)
                        .allowsHitTesting(false)
                }

                // Shutter flash overlay
                Color.white
                    .opacity(flashOpacity)
                    .allowsHitTesting(false)

                // Top-center capture feedback / error toast
                VStack {
                    if let errorMessage {
                        Text(errorMessage)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(.red.opacity(0.85), in: Capsule())
                            .padding(.top, 10)
                    } else if let toastText {
                        Text(toastText)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(.black.opacity(0.75), in: Capsule())
                            .overlay(Capsule().stroke(.white.opacity(0.25), lineWidth: 1))
                            .padding(.top, 10)
                            .transition(.opacity)
                    } else if shots.isEmpty && camera.status == .live {
                        Text("Vol ↓ New recipe · Vol ↑ Continue last recipe")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.white.opacity(0.85))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(.black.opacity(0.55), in: Capsule())
                            .padding(.top, 10)
                    }
                    Spacer()
                }
                .animation(.easeInOut(duration: 0.2), value: toastText)

                // Bottom-overlaid recent-pages thumbnail strip
                if !shots.isEmpty {
                    VStack {
                        Spacer()
                        recentPagesStrip
                    }
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .clipped()
        }
    }

    private var cameraStatusPlaceholder: some View {
        VStack(spacing: 14) {
            switch camera.status {
            case .starting:
                ProgressView().tint(.white)
                Text("Starting camera…").foregroundStyle(.white.opacity(0.8))
            case .denied:
                Image(systemName: "camera.fill")
                    .font(.largeTitle)
                    .foregroundStyle(.secondary)
                Text("Camera access is blocked. Enable it in Settings to scan cookbook pages.")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.85))
                    .multilineTextAlignment(.center)
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
                .buttonStyle(.borderedProminent)
            case .unavailable:
                Image(systemName: "camera.metering.none")
                    .font(.largeTitle)
                    .foregroundStyle(.secondary)
                Text("No rear camera was found on this device.")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.85))
                    .multilineTextAlignment(.center)
            case .interrupted(let msg):
                Image(systemName: "pause.circle")
                    .font(.largeTitle)
                    .foregroundStyle(.secondary)
                Text(msg + " Scanning resumes automatically.")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.85))
                    .multilineTextAlignment(.center)
            case .failed(let msg):
                Image(systemName: "exclamationmark.triangle")
                    .font(.largeTitle)
                    .foregroundStyle(.orange)
                Text(msg)
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.85))
                    .multilineTextAlignment(.center)
            case .live:
                EmptyView()
            }
            if let onFallbackToDocumentScanner {
                Button("Use System Document Scanner") {
                    onFallbackToDocumentScanner()
                }
                .buttonStyle(.bordered)
                .tint(.white)
            }
        }
        .padding(24)
    }

    private var recentPagesStrip: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Tap any page to enlarge or change link / type")
                .font(.caption2)
                .foregroundStyle(.white.opacity(0.75))
                .padding(.horizontal, 12)

            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 10) {
                        ForEach(Array(shots.enumerated()), id: \.element.id) { index, page in
                            recentPageThumbnail(index: index, page: page)
                                .id(page.id)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 4)
                }
                .onChange(of: shots.count) { _, _ in
                    if let last = shots.last {
                        withAnimation(.easeOut(duration: 0.2)) {
                            proxy.scrollTo(last.id, anchor: .trailing)
                        }
                    }
                }
            }
        }
        .padding(.top, 16)
        .padding(.bottom, 8)
        .background(
            LinearGradient(
                colors: [.clear, .black.opacity(0.82)],
                startPoint: .top,
                endPoint: .bottom
            )
        )
    }

    private func recentPageThumbnail(index: Int, page: ImportPreparedPage) -> some View {
        let isContinuation = page.joinsPrevious && index > 0
        let ringColor: Color = switch page.kind {
        case .toc: .orange
        case .notes: .purple
        case .recipe: isContinuation ? Color.cyan : Color.white.opacity(0.55)
        }

        return ZStack(alignment: .topTrailing) {
            Button {
                previewIndex = index
            } label: {
                ZStack(alignment: .bottom) {
                    ImportJPEGThumbnail(data: page.thumbJpeg)
                        .frame(width: 56, height: 74)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .stroke(ringColor, lineWidth: isContinuation || page.kind != .recipe ? 2.5 : 1.5)
                        )

                    // Top-left marker badge
                    VStack {
                        HStack {
                            if isContinuation {
                                Image(systemName: "link")
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundStyle(.white)
                                    .padding(3)
                                    .background(Color.cyan.opacity(0.92), in: RoundedRectangle(cornerRadius: 4))
                            } else if page.kind == .toc {
                                Image(systemName: "list.bullet.rectangle")
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundStyle(.black)
                                    .padding(3)
                                    .background(Color.orange.opacity(0.95), in: RoundedRectangle(cornerRadius: 4))
                            } else if page.kind == .notes {
                                Image(systemName: "note.text")
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundStyle(.white)
                                    .padding(3)
                                    .background(Color.purple.opacity(0.92), in: RoundedRectangle(cornerRadius: 4))
                            }
                            Spacer()
                        }
                        Spacer()
                    }
                    .padding(3)

                    // Bottom page number pill
                    Text("\(index + 1)")
                        .font(.caption2.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 2)
                        .background(.black.opacity(0.68))
                        .clipShape(UnevenRoundedRectangle(bottomLeadingRadius: 6, bottomTrailingRadius: 6))
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(accessibilityLabel(for: page, index: index))

            Button {
                removeShot(id: page.id)
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 18))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, .black.opacity(0.85))
            }
            .offset(x: 6, y: -6)
            .accessibilityLabel("Remove page \(index + 1)")
        }
        .padding(.top, 6)
        .padding(.trailing, 4)
    }

    // MARK: - Bottom Shutter Bar

    private var shutterBar: some View {
        let isLive = camera.status == .live
        return HStack(alignment: .center, spacing: 0) {
            // Left: Join (continue previous recipe)
            VStack(spacing: 4) {
                Button {
                    triggerCapture(joinsPrevious: true, kind: .recipe)
                } label: {
                    Image(systemName: "link")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 50, height: 50)
                        .background(.white.opacity(0.12), in: Circle())
                        .overlay(Circle().stroke(Color.cyan.opacity(0.85), lineWidth: 2))
                }
                .disabled(!isLive || isCapturing || shots.isEmpty)
                .opacity((!isLive || shots.isEmpty) ? 0.35 : 1)
                .accessibilityLabel("Capture and continue previous recipe")

                Text("Join")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.white.opacity(0.8))
            }
            .frame(maxWidth: .infinity)

            // Center: Main shutter (new recipe)
            VStack(spacing: 4) {
                Button {
                    triggerCapture(joinsPrevious: false, kind: .recipe)
                } label: {
                    ZStack {
                        Circle()
                            .stroke(.white, lineWidth: 4)
                            .frame(width: 74, height: 74)
                        Circle()
                            .fill(.white.opacity(isCapturing ? 0.65 : 0.95))
                            .frame(width: 62, height: 62)
                            .scaleEffect(flashOpacity > 0 ? 0.9 : 1)
                    }
                }
                .disabled(!isLive || isCapturing)
                .opacity(isLive ? 1 : 0.4)
                .accessibilityLabel("Capture new recipe page")

                Text("New")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.white.opacity(0.8))
            }
            .frame(maxWidth: .infinity)

            // Right: Contents & Notes shutters
            HStack(spacing: 12) {
                VStack(spacing: 4) {
                    Button {
                        triggerCapture(joinsPrevious: false, kind: .toc)
                    } label: {
                        Image(systemName: "list.bullet.rectangle")
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(width: 44, height: 44)
                            .background(.white.opacity(0.12), in: Circle())
                            .overlay(Circle().stroke(Color.orange.opacity(0.85), lineWidth: 2))
                    }
                    .disabled(!isLive || isCapturing)
                    .opacity(isLive ? 1 : 0.35)
                    .accessibilityLabel("Capture as table of contents page")

                    Text("Contents")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.white.opacity(0.8))
                }

                VStack(spacing: 4) {
                    Button {
                        triggerCapture(joinsPrevious: false, kind: .notes)
                    } label: {
                        Image(systemName: "note.text")
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(width: 44, height: 44)
                            .background(.white.opacity(0.12), in: Circle())
                            .overlay(Circle().stroke(Color.purple.opacity(0.85), lineWidth: 2))
                    }
                    .disabled(!isLive || isCapturing)
                    .opacity(isLive ? 1 : 0.35)
                    .accessibilityLabel("Capture as notes page")

                    Text("Notes")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.white.opacity(0.8))
                }
            }
            .frame(maxWidth: .infinity)
        }
        .padding(.horizontal, 12)
        .padding(.top, 12)
        .padding(.bottom, 14)
        .background(Color.black)
    }

    // MARK: - Capture Actions

    private func triggerCapture(
        joinsPrevious: Bool,
        kind: ImportPageKind,
        viaVolume: VolumeShutterDirection? = nil
    ) {
        guard camera.status == .live, !isCapturing else { return }
        let now = Date()
        guard now.timeIntervalSince(lastShutterAt) >= Self.shutterDebounceSeconds else { return }
        if shots.count >= maxShots {
            errorMessage = maxShots == 0 ? "This batch is full." : "Maximum \(maxShots) pages reached."
            return
        }
        if usedBytes >= maxBytes {
            errorMessage = "Scan size limit reached. Tap Done to upload these pages."
            return
        }
        lastShutterAt = now
        isCapturing = true
        errorMessage = nil
        let effectiveJoins = joinsPrevious && !shots.isEmpty
        let effectiveKind = kind

        // Tactile + visual shutter confirmation immediately on press.
        let haptic = UIImpactFeedbackGenerator(style: .medium)
        haptic.prepare()
        haptic.impactOccurred()
        flashOpacity = 0.65
        withAnimation(.easeOut(duration: 0.16)) { flashOpacity = 0 }

        camera.capturePhoto { result in
            Task {
                defer { isCapturing = false }
                switch result {
                case .success(let jpegData):
                    let prepared = await Task.detached(priority: .userInitiated) {
                        autoreleasepool { ImportImageProcessor.prepare(imageData: jpegData) }
                    }.value
                    guard var page = prepared else {
                        errorMessage = "Couldn't process captured photo."
                        return
                    }
                    // Enforce both limits before accepting the shot.
                    guard shots.count < maxShots,
                          usedBytes + page.fullJpeg.count + page.thumbJpeg.count <= maxBytes else {
                        errorMessage = "Scan size limit reached — that photo wasn't kept. Tap Done to upload these pages."
                        return
                    }
                    page.joinsPrevious = effectiveJoins
                    page.kind = effectiveKind
                    shots.append(page)
                    let pageNumber = shots.count
                    let prefix = viaVolume.map { $0 == .up ? "Vol ↑ · " : "Vol ↓ · " } ?? ""
                    let label: String = if effectiveJoins {
                        "\(prefix)Page \(pageNumber) · Linked to previous"
                    } else {
                        switch effectiveKind {
                        case .recipe: "\(prefix)Page \(pageNumber) · New recipe"
                        case .toc: "\(prefix)Page \(pageNumber) · Contents"
                        case .notes: "\(prefix)Page \(pageNumber) · Notes"
                        }
                    }
                    showToast(label)
                case .failure(let err):
                    errorMessage = err.localizedDescription
                }
            }
        }
    }

    private func removeShot(id: UUID) {
        guard let idx = shots.firstIndex(where: { $0.id == id }) else { return }
        shots.removePage(at: idx)
    }

    private func showToast(_ text: String) {
        toastTask?.cancel()
        toastText = text
        toastTask = Task {
            try? await Task.sleep(for: .seconds(1.8))
            if !Task.isCancelled { toastText = nil }
        }
    }

    private func showFocusIndicator(at point: CGPoint) {
        focusFadeTask?.cancel()
        focusPoint = point
        focusFadeTask = Task {
            try? await Task.sleep(for: .seconds(0.9))
            if !Task.isCancelled { focusPoint = nil }
        }
    }

    private func accessibilityLabel(for page: ImportPreparedPage, index: Int) -> String {
        var parts = ["Page \(index + 1)"]
        if page.kind == .toc { parts.append("table of contents") }
        else if page.kind == .notes { parts.append("notes") }
        if page.joinsPrevious && index > 0 { parts.append("linked to previous page") }
        return parts.joined(separator: ", ") + ". Tap to inspect."
    }
}

// MARK: - First-Launch / "?" Scanner Help

private enum ScannerTutorialStore {
    private static let key = "cookyourbooks.scan.tutorial.v1"
    static var hasSeen: Bool { UserDefaults.standard.bool(forKey: key) }
    static func markSeen() { UserDefaults.standard.set(true, forKey: key) }
}

private struct ScannerHelpSheet: View {
    let onDismiss: () -> Void

    var body: some View {
        NavigationStack {
            List {
                Section {
                    helpRow(
                        icon: "speaker.wave.2.fill",
                        tint: .cyan,
                        title: "Volume buttons (hands-free)",
                        detail: "Press Volume DOWN to snap a new recipe page. Press Volume UP to snap a page and link it to the previous recipe (multi-page). Works without touching the screen."
                    )
                    helpRow(
                        icon: "circle.inset.filled",
                        tint: .primary,
                        title: "New recipe shutter",
                        detail: "Snap one page per tap without stopping between shots. Each page starts its own recipe by default."
                    )
                    helpRow(
                        icon: "link",
                        tint: .cyan,
                        title: "Join shutter",
                        detail: "Continuing a recipe onto the next page? Tap Join to link the new shot onto the previous page so they OCR together."
                    )
                    helpRow(
                        icon: "list.bullet.rectangle",
                        tint: .orange,
                        title: "Contents & Notes shutters",
                        detail: "Tag a table-of-contents page or a prose/intro notes page directly as you shoot."
                    )
                    helpRow(
                        icon: "photo.stack",
                        tint: .purple,
                        title: "Tap recent thumbnails",
                        detail: "Tap any thumbnail along the bottom strip to zoom in, toggle whether it's linked to the last page, switch between Recipe / Contents / Notes, rotate, or delete."
                    )
                } footer: {
                    Text("You can also resize thumbnails, merge/split groups, and rotate pages on the organizer screen before uploading.")
                }
            }
            .navigationTitle("Scanning Pages")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Got It", action: onDismiss)
                }
            }
        }
    }

    private func helpRow(icon: String, tint: Color, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .font(.title3)
                .foregroundStyle(tint)
                .frame(width: 28)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.subheadline.weight(.semibold))
                Text(detail).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}

// MARK: - Volume Button Shutter Monitor

/// Native Swift 6 port of `apps/mobile/ios/App/App/CybVolumeButtonPlugin.swift`.
/// Observes hardware volume presses via `AVAudioSession.outputVolume` KVO using
/// `.ambient` + `.mixWithOthers` (so music keeps playing), snaps volume back to
/// baseline through a hidden `MPVolumeView` slider so presses at 0% / 100% still
/// register, and survives screen lock / audio interruptions.
@MainActor
@Observable
final class VolumeButtonShutterMonitor {
    private var handler: (@MainActor (VolumeShutterDirection) -> Void)?
    private var isStarted = false
    private var isPaused = false
    private var baseline: Float = 0.5
    private var ignoreNextChange = false
    private var notificationTokens: [NSObjectProtocol] = []
    private var observerProxy: VolumeKVOProxy?
    private weak var volumeView: MPVolumeView?

    func attachVolumeView(to container: UIView) {
        if let existing = volumeView, existing.superview === container { return }
        volumeView?.removeFromSuperview()
        let view = MPVolumeView(frame: CGRect(x: -4000, y: -4000, width: 1, height: 1))
        view.alpha = 0.01
        view.isUserInteractionEnabled = false
        container.addSubview(view)
        volumeView = view
        if isStarted && !isPaused {
            rebaseline()
        }
    }

    func start(onPress: @escaping @MainActor @Sendable (VolumeShutterDirection) -> Void) {
        handler = onPress
        guard !isStarted else { return }
        isStarted = true
        isPaused = false
        activateSession()
        rebaseline()

        let proxy = VolumeKVOProxy { [weak self] newValue in
            Task { @MainActor [weak self] in
                self?.handleOutputVolumeChange(newValue)
            }
        }
        proxy.attach(to: AVAudioSession.sharedInstance())
        observerProxy = proxy

        let center = NotificationCenter.default
        notificationTokens.append(center.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.resumeSession()
            }
        })
        notificationTokens.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let isEnded = raw.flatMap(AVAudioSession.InterruptionType.init(rawValue:)) == .ended
            guard isEnded else { return }
            Task { @MainActor [weak self] in
                self?.resumeSession()
            }
        })
    }

    func pause() {
        isPaused = true
    }

    func resumeIfStarted() {
        guard isStarted else { return }
        isPaused = false
        resumeSession()
    }

    func stop() {
        guard isStarted else { return }
        isStarted = false
        isPaused = false
        handler = nil
        observerProxy?.detach()
        observerProxy = nil
        for token in notificationTokens {
            NotificationCenter.default.removeObserver(token)
        }
        notificationTokens = []
        volumeView?.removeFromSuperview()
        volumeView = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
    }

    private func activateSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.ambient, options: [.mixWithOthers])
            try session.setActive(true)
        } catch {
            // Best-effort: observation can still succeed if a session is active.
        }
    }

    private func rebaseline() {
        baseline = AVAudioSession.sharedInstance().outputVolume
        if baseline <= 0.05 || baseline >= 0.95 {
            baseline = 0.5
            ignoreNextChange = true
            setSystemVolume(baseline)
        }
    }

    private func resumeSession() {
        guard isStarted, !isPaused else { return }
        activateSession()
        rebaseline()
    }

    private func handleOutputVolumeChange(_ newValue: Float) {
        guard isStarted else { return }
        if ignoreNextChange {
            ignoreNextChange = false
            if abs(newValue - baseline) < 0.001 { return }
        }
        guard !isPaused else {
            baseline = newValue
            return
        }
        let direction: VolumeShutterDirection = newValue > baseline ? .up : .down
        handler?(direction)
        // Snap back to baseline so the next press always produces a delta.
        ignoreNextChange = true
        setSystemVolume(baseline)
    }

    private func setSystemVolume(_ value: Float) {
        DispatchQueue.main.async { [weak self] in
            guard let slider = self?.volumeView?.subviews
                .compactMap({ $0 as? UISlider }).first else { return }
            slider.value = value
        }
    }
}

/// Non-actor KVO proxy so `observeValue` and `deinit` are 100% Swift 6 concurrency-safe.
private final class VolumeKVOProxy: NSObject, @unchecked Sendable {
    private let lock = NSLock()
    private weak var session: AVAudioSession?
    private var attached = false
    private let onValue: @Sendable (Float) -> Void

    init(onValue: @escaping @Sendable (Float) -> Void) {
        self.onValue = onValue
    }

    func attach(to session: AVAudioSession) {
        lock.withLock {
            guard !attached else { return }
            self.session = session
            session.addObserver(self, forKeyPath: "outputVolume", options: [.new], context: nil)
            attached = true
        }
    }

    func detach() {
        lock.withLock {
            guard attached, let session else { return }
            session.removeObserver(self, forKeyPath: "outputVolume")
            self.session = nil
            attached = false
        }
    }

    override func observeValue(
        forKeyPath keyPath: String?,
        of object: Any?,
        change: [NSKeyValueChangeKey: Any]?,
        context: UnsafeMutableRawPointer?
    ) {
        guard keyPath == "outputVolume" else { return }
        let value = (change?[.newKey] as? NSNumber)?.floatValue ?? AVAudioSession.sharedInstance().outputVolume
        onValue(value)
    }

    deinit {
        detach()
    }
}

// MARK: - AVFoundation Live Camera Controller

@MainActor
@Observable
final class LiveCameraController {
    enum Status: Equatable {
        case starting
        case live
        case denied
        case unavailable
        /// The system paused the session (another app took the camera,
        /// Split View, a phone call…). Resumes on `interruptionEnded`.
        case interrupted(String)
        case failed(String)
    }

    private(set) var status: Status = .starting
    private(set) var isTorchAvailable = false
    private(set) var isTorchOn = false

    let session = AVCaptureSession()
    private let bridge: CameraSessionBridge

    /// Whether the scanner is presented and wants the camera running. Every
    /// asynchronous completion (permission prompt, bridge start, session
    /// notifications) re-checks this plus `generation`, so dismissing the
    /// scanner before permission resolves can never restart a dismissed camera.
    private var wantsRunning = false
    /// Bumped on every `start()` / `stop()`; stale completions compare against it.
    private var generation = 0
    private var authorizationTask: Task<Void, Never>?
    private var sessionObservers: [NSObjectProtocol] = []
    /// One automatic restart per runtime error burst, so a persistently
    /// failing device doesn't spin.
    private var recoveryAttempted = false

    init() {
        self.bridge = CameraSessionBridge(session: session)
    }

    func start() {
        wantsRunning = true
        generation += 1
        recoveryAttempted = false
        let gen = generation
        observeSession()
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            configureAndRun(generation: gen)
        case .notDetermined:
            authorizationTask?.cancel()
            authorizationTask = Task { [weak self] in
                let granted = await AVCaptureDevice.requestAccess(for: .video)
                guard let self, !Task.isCancelled, self.isCurrent(gen) else { return }
                self.authorizationTask = nil
                if granted {
                    self.configureAndRun(generation: gen)
                } else {
                    self.status = .denied
                }
            }
        case .denied, .restricted:
            status = .denied
        @unknown default:
            status = .denied
        }
    }

    func stop() {
        wantsRunning = false
        generation += 1
        authorizationTask?.cancel()
        authorizationTask = nil
        for token in sessionObservers { NotificationCenter.default.removeObserver(token) }
        sessionObservers = []
        bridge.stop()
        isTorchOn = false
    }

    private func isCurrent(_ gen: Int) -> Bool { wantsRunning && generation == gen }

    /// Runtime errors and interruptions for *this* session.
    private func observeSession() {
        guard sessionObservers.isEmpty else { return }
        let center = NotificationCenter.default
        sessionObservers.append(center.addObserver(
            forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: .main
        ) { [weak self] note in
            let error = note.userInfo?[AVCaptureSessionErrorKey] as? AVError
            let message = error?.localizedDescription ?? "The camera stopped unexpectedly."
            let resettable = error?.code == .mediaServicesWereReset
            Task { @MainActor [weak self] in self?.handleRuntimeError(message: message, resettable: resettable) }
        })
        sessionObservers.append(center.addObserver(
            forName: AVCaptureSession.wasInterruptedNotification, object: session, queue: .main
        ) { [weak self] note in
            let raw = (note.userInfo?[AVCaptureSessionInterruptionReasonKey] as? NSNumber)?.intValue
            let reason = raw.flatMap(AVCaptureSession.InterruptionReason.init(rawValue:))
            Task { @MainActor [weak self] in self?.handleInterruption(reason) }
        })
        sessionObservers.append(center.addObserver(
            forName: AVCaptureSession.interruptionEndedNotification, object: session, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.handleInterruptionEnded() }
        })
    }

    private func handleRuntimeError(message: String, resettable: Bool) {
        guard wantsRunning else { return }
        isTorchOn = false
        if resettable || !recoveryAttempted {
            // Restart through the bridge's serial queue; a second failure
            // without a media-services reset is surfaced instead of retried.
            recoveryAttempted = true
            configureAndRun(generation: generation, failureMessage: message)
        } else {
            status = .failed(message)
        }
    }

    private func handleInterruption(_ reason: AVCaptureSession.InterruptionReason?) {
        guard wantsRunning else { return }
        isTorchOn = false
        let text: String = switch reason {
        case .videoDeviceInUseByAnotherClient: "Another app is using the camera."
        case .videoDeviceNotAvailableWithMultipleForegroundApps: "The camera isn't available in Split View or Slide Over."
        case .videoDeviceNotAvailableDueToSystemPressure: "The camera paused because the device is too warm."
        default: "The camera was paused by the system."
        }
        status = .interrupted(text)
    }

    private func handleInterruptionEnded() {
        guard wantsRunning else { return }
        configureAndRun(generation: generation)
    }

    func toggleTorch() {
        let next = !isTorchOn
        bridge.setTorch(next) { [weak self] actual in
            Task { @MainActor [weak self] in
                self?.isTorchOn = actual
            }
        }
    }

    func focus(at devicePoint: CGPoint) {
        bridge.focus(at: devicePoint)
    }

    func capturePhoto(completion: @escaping @MainActor @Sendable (Result<Data, Error>) -> Void) {
        let angle = currentRotationAngle()
        bridge.capturePhoto(rotationAngle: angle) { result in
            Task { @MainActor in completion(result) }
        }
    }

    private func configureAndRun(generation gen: Int, failureMessage: String? = nil) {
        guard isCurrent(gen) else { return }
        status = .starting
        bridge.configureAndStart { [weak self] outcome in
            Task { @MainActor [weak self] in
                // Reject completions from a dismissed / restarted scanner.
                guard let self, self.isCurrent(gen) else { return }
                switch outcome {
                case .live(let hasTorch):
                    self.isTorchAvailable = hasTorch
                    self.status = .live
                case .unavailable:
                    self.status = .unavailable
                case .failed(let message):
                    self.status = .failed(failureMessage ?? message)
                }
            }
        }
    }

    private func currentRotationAngle() -> CGFloat {
        switch UIDevice.current.orientation {
        case .landscapeLeft: 0
        case .landscapeRight: 180
        case .portraitUpsideDown: 270
        default: 90
        }
    }
}

/// Serial-queue bridge owning all `AVCaptureSession` / `AVCapturePhotoOutput`
/// calls so the main actor never blocks and Swift 6 concurrency stays clean.
private final class CameraSessionBridge: NSObject, AVCapturePhotoCaptureDelegate, @unchecked Sendable {
    enum StartOutcome: Sendable {
        case live(hasTorch: Bool)
        case unavailable
        case failed(String)
    }

    private let queue = DispatchQueue(label: "app.cookyourbooks.live-camera")
    private let session: AVCaptureSession
    private let photoOutput = AVCapturePhotoOutput()
    private var videoDevice: AVCaptureDevice?
    private var isConfigured = false
    private var pendingCaptures: [Int64: @Sendable (Result<Data, Error>) -> Void] = [:]

    init(session: AVCaptureSession) {
        self.session = session
    }

    func configureAndStart(completion: @escaping @Sendable (StartOutcome) -> Void) {
        queue.async { [self] in
            if !isConfigured {
                guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
                    ?? AVCaptureDevice.default(for: .video) else {
                    completion(.unavailable)
                    return
                }
                do {
                    session.beginConfiguration()
                    session.sessionPreset = .photo
                    let input = try AVCaptureDeviceInput(device: device)
                    guard session.canAddInput(input), session.canAddOutput(photoOutput) else {
                        session.commitConfiguration()
                        completion(.failed("Camera input/output could not be configured."))
                        return
                    }
                    session.addInput(input)
                    session.addOutput(photoOutput)
                    photoOutput.maxPhotoQualityPrioritization = .balanced
                    session.commitConfiguration()
                    videoDevice = device
                    isConfigured = true
                } catch {
                    session.commitConfiguration()
                    completion(.failed(error.localizedDescription))
                    return
                }
            }
            if !session.isRunning {
                session.startRunning()
            }
            // `startRunning()` can fail (reported via runtimeErrorNotification);
            // never report a black preview as live.
            guard session.isRunning else {
                completion(.failed("The camera couldn't start. Close the scanner and try again."))
                return
            }
            let hasTorch = videoDevice?.hasTorch ?? false
            completion(.live(hasTorch: hasTorch))
        }
    }

    func stop() {
        queue.async { [self] in
            // Torch failure must not block session shutdown.
            if let device = videoDevice, device.hasTorch, device.torchMode != .off, device.isTorchModeSupported(.off) {
                do {
                    try device.lockForConfiguration()
                    defer { device.unlockForConfiguration() }
                    device.torchMode = .off
                } catch {
                    // Couldn't lock the device; the torch turns off with the session.
                }
            }
            if session.isRunning {
                session.stopRunning()
            }
        }
    }

    func setTorch(_ on: Bool, completion: @escaping @Sendable (Bool) -> Void) {
        queue.async { [self] in
            let mode: AVCaptureDevice.TorchMode = on ? .on : .off
            guard let device = videoDevice, device.hasTorch, device.isTorchModeSupported(mode) else {
                completion(false)
                return
            }
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }
                device.torchMode = mode
            } catch {
                // Lock failed: leave the torch as it is.
            }
            completion(device.torchMode == .on)
        }
    }

    func focus(at devicePoint: CGPoint) {
        queue.async { [self] in
            guard let device = videoDevice else { return }
            do {
                try device.lockForConfiguration()
                if device.isFocusPointOfInterestSupported {
                    device.focusPointOfInterest = devicePoint
                    device.focusMode = .continuousAutoFocus
                }
                if device.isExposurePointOfInterestSupported {
                    device.exposurePointOfInterest = devicePoint
                    device.exposureMode = .continuousAutoExposure
                }
                device.unlockForConfiguration()
            } catch {
                // Best-effort tap-to-focus.
            }
        }
    }

    func capturePhoto(rotationAngle: CGFloat, completion: @escaping @Sendable (Result<Data, Error>) -> Void) {
        queue.async { [self] in
            guard session.isRunning else {
                completion(.failure(NSError(domain: "CookYourBooksCamera", code: 1, userInfo: [NSLocalizedDescriptionKey: "Camera is not running."])))
                return
            }
            if let connection = photoOutput.connection(with: .video),
               connection.isVideoRotationAngleSupported(rotationAngle) {
                connection.videoRotationAngle = rotationAngle
            }
            let settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.jpeg])
            settings.photoQualityPrioritization = .balanced
            pendingCaptures[settings.uniqueID] = completion
            photoOutput.capturePhoto(with: settings, delegate: self)
        }
    }

    nonisolated func photoOutput(
        _ output: AVCapturePhotoOutput,
        didFinishProcessingPhoto photo: AVCapturePhoto,
        error: Error?
    ) {
        let id = photo.resolvedSettings.uniqueID
        let data = photo.fileDataRepresentation()
        queue.async { [self] in
            guard let callback = pendingCaptures.removeValue(forKey: id) else { return }
            if let error {
                callback(.failure(error))
            } else if let data {
                callback(.success(data))
            } else {
                callback(.failure(NSError(domain: "CookYourBooksCamera", code: 2, userInfo: [NSLocalizedDescriptionKey: "Captured photo contained no image data."])))
            }
        }
    }
}

// MARK: - Camera Preview UIViewRepresentable

private struct CameraPreviewRepresentable: UIViewRepresentable {
    let session: AVCaptureSession
    let volumeViewHost: @MainActor (UIView) -> Void
    let onTapToFocus: @MainActor (CGPoint, CGPoint) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onTapToFocus: onTapToFocus)
    }

    func makeUIView(context: Context) -> PreviewUIView {
        let view = PreviewUIView()
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspectFill
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        view.addGestureRecognizer(tap)
        context.coordinator.previewView = view
        volumeViewHost(view)
        return view
    }

    func updateUIView(_ uiView: PreviewUIView, context: Context) {
        if uiView.previewLayer.session !== session {
            uiView.previewLayer.session = session
        }
        volumeViewHost(uiView)
    }

    final class PreviewUIView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer {
            // Safe: layerClass is AVCaptureVideoPreviewLayer.
            layer as! AVCaptureVideoPreviewLayer
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard let connection = previewLayer.connection else { return }
            let angle: CGFloat = switch window?.windowScene?.interfaceOrientation {
            case .landscapeLeft: 180
            case .landscapeRight: 0
            case .portraitUpsideDown: 270
            default: 90
            }
            if connection.isVideoRotationAngleSupported(angle) {
                connection.videoRotationAngle = angle
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject {
        weak var previewView: PreviewUIView?
        let onTapToFocus: @MainActor (CGPoint, CGPoint) -> Void

        init(onTapToFocus: @escaping @MainActor (CGPoint, CGPoint) -> Void) {
            self.onTapToFocus = onTapToFocus
        }

        @objc func handleTap(_ recognizer: UITapGestureRecognizer) {
            guard let view = previewView else { return }
            let viewPoint = recognizer.location(in: view)
            let devicePoint = view.previewLayer.captureDevicePointConverted(fromLayerPoint: viewPoint)
            onTapToFocus(devicePoint, viewPoint)
        }
    }
}
#endif
