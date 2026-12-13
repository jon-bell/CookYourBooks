import CookYourBooksDomain
import CookYourBooksSync
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif
#if canImport(AudioToolbox)
import AudioToolbox
#endif
#if os(macOS)
import AppKit
#endif

// MARK: - Timers

struct CookTimer: Identifiable, Hashable, Sendable {
    let id: UUID
    var label: String
    var totalSeconds: Int
    /// Set while running.
    var endDate: Date?
    /// Remaining seconds while paused.
    var pausedRemaining: Int
    var finished: Bool

    var isRunning: Bool { endDate != nil }

    func remaining(at now: Date) -> Int {
        if finished { return 0 }
        if let endDate {
            let seconds = endDate.timeIntervalSince(now).rounded(.up)
            return Int(max(0, min(seconds, Double(CookingDurationParser.maximumSeconds))))
        }
        return pausedRemaining
    }
}

/// Any number of concurrent kitchen timers. End-date based, so a backgrounded
/// app or a slow tick never drifts; a single ticker detects completions.
@Observable
@MainActor
final class CookTimerStore {
    private(set) var timers: [CookTimer] = []
    private var ticker: Task<Void, Never>?

    func add(label: String, seconds: Int, start: Bool = true) {
        guard (1...CookingDurationParser.maximumSeconds).contains(seconds) else { return }
        let t = CookTimer(
            id: UUID(),
            label: label,
            totalSeconds: seconds,
            endDate: start ? Date().addingTimeInterval(TimeInterval(seconds)) : nil,
            pausedRemaining: seconds,
            finished: false
        )
        timers.append(t)
        ensureTicker()
    }

    func toggle(_ id: UUID) {
        let now = Date()
        _ = tick(at: now)
        guard let i = timers.firstIndex(where: { $0.id == id }) else { return }
        var t = timers[i]
        if t.finished {
            t.finished = false
            t.pausedRemaining = t.totalSeconds
            t.endDate = Date().addingTimeInterval(TimeInterval(t.totalSeconds))
        } else if t.isRunning {
            t.pausedRemaining = t.remaining(at: now)
            t.endDate = nil
        } else {
            t.endDate = Date().addingTimeInterval(TimeInterval(t.pausedRemaining))
        }
        timers[i] = t
        ensureTicker()
    }

    func addMinute(_ id: UUID) {
        _ = tick()
        guard let i = timers.firstIndex(where: { $0.id == id }) else { return }
        var t = timers[i]
        let added = min(60, CookingDurationParser.maximumSeconds - t.totalSeconds)
        guard added > 0 else { return }
        if t.finished {
            t.finished = false
            t.endDate = Date().addingTimeInterval(TimeInterval(added))
        } else if let end = t.endDate {
            t.endDate = end.addingTimeInterval(TimeInterval(added))
        } else {
            t.pausedRemaining += added
        }
        t.totalSeconds += added
        timers[i] = t
        ensureTicker()
    }

    func reset(_ id: UUID) {
        guard let i = timers.firstIndex(where: { $0.id == id }) else { return }
        timers[i].finished = false
        timers[i].endDate = nil
        timers[i].pausedRemaining = timers[i].totalSeconds
    }

    func remove(_ id: UUID) {
        timers.removeAll { $0.id == id }
    }

    func removeFinished() {
        timers.removeAll(where: \.finished)
    }

    func stop() {
        ticker?.cancel()
        ticker = nil
        timers.removeAll()
    }

    private func ensureTicker() {
        guard ticker == nil, timers.contains(where: \.isRunning) else { return }
        ticker = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .milliseconds(250))
                } catch {
                    return
                }
                guard let self else { return }
                if !self.tick() {
                    self.ticker = nil
                    return
                }
            }
        }
    }

    /// Mark each expired timer once and sound one alert per tick.
    private func tick(at now: Date = .now) -> Bool {
        var fired = false
        for i in timers.indices {
            if let end = timers[i].endDate, end <= now {
                timers[i].endDate = nil
                timers[i].pausedRemaining = 0
                timers[i].finished = true
                fired = true
            }
        }
        if fired { CookTimerAlert.fire() }
        return timers.contains(where: \.isRunning)
    }
}

enum CookTimerAlert {
    @MainActor
    static func fire() {
        #if os(iOS)
        UINotificationFeedbackGenerator().notificationOccurred(.warning)
        #if canImport(AudioToolbox)
        AudioServicesPlaySystemSound(1005)
        #endif
        #elseif os(macOS)
        if let sound = NSSound(named: NSSound.Name("Glass")) {
            sound.play()
        } else {
            NSSound.beep()
        }
        #endif
    }

    @MainActor
    static func tick() {
        #if os(iOS)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        #endif
    }
}

/// Horizontal strip of running / paused / finished timers.
struct CookTimersBar: View {
    let store: CookTimerStore

    var body: some View {
        if !store.timers.isEmpty {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        ForEach(store.timers) { timer in
                            timerCard(timer, now: context.date)
                        }
                        if store.timers.contains(where: \.finished) {
                            Button("Clear done") { store.removeFinished() }
                                .buttonStyle(.borderless)
                                .font(.caption)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
        }
    }

    private func timerCard(_ timer: CookTimer, now: Date) -> some View {
        let remaining = timer.remaining(at: now)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: timer.finished ? "bell.fill" : "timer")
                    .foregroundStyle(timer.finished ? .red : .orange)
                Text(timer.label)
                    .font(.caption)
                    .lineLimit(1)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                Button {
                    store.remove(timer.id)
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Remove timer")
            }
            Text(timer.finished ? "Done!" : CookingDurationParser.formatClock(remaining))
                .font(.title3.monospacedDigit().bold())
                .foregroundStyle(timer.finished ? .red : .primary)
            HStack(spacing: 8) {
                Button(timer.finished ? "Restart" : (timer.isRunning ? "Pause" : "Start")) {
                    store.toggle(timer.id)
                }
                Button("+1 min") { store.addMinute(timer.id) }
                if !timer.finished && !timer.isRunning && remaining != timer.totalSeconds {
                    Button("Reset") { store.reset(timer.id) }
                }
            }
            .font(.caption)
            .buttonStyle(.bordered)
        }
        .padding(10)
        .frame(minWidth: 170, alignment: .leading)
        .background(
            (timer.finished ? Color.red.opacity(0.15) : Color.secondary.opacity(0.1)),
            in: RoundedRectangle(cornerRadius: 12)
        )
    }
}

/// Sheet to start a custom timer.
struct AddCookTimerSheet: View {
    @Environment(\.dismiss) private var dismiss
    let onAdd: (String, Int) -> Void

    @State private var label = ""
    @State private var hours = 0
    @State private var minutes = 10
    @State private var seconds = 0

    var body: some View {
        NavigationStack {
            Form {
                TextField("Label (e.g. Rice)", text: $label)
                Stepper("Hours: \(hours)", value: $hours, in: 0...24)
                Stepper("Minutes: \(minutes)", value: $minutes, in: 0...59)
                Stepper("Seconds: \(seconds)", value: $seconds, in: 0...55, step: 5)
                Section("Quick") {
                    HStack {
                        ForEach([1, 3, 5, 10, 15, 30], id: \.self) { m in
                            Button("\(m)m") {
                                hours = 0
                                minutes = m
                                seconds = 0
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                }
            }
            .navigationTitle("New Timer")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Start") {
                        let total = hours * 3600 + minutes * 60 + seconds
                        onAdd(label.trimmedNonEmpty ?? CookingDurationParser.formatClock(total, style: .words), total)
                        dismiss()
                    }
                    .disabled(hours * 3600 + minutes * 60 + seconds == 0)
                }
            }
        }
        .cookingSheetSize(width: 360, height: 360)
    }
}

/// Checkable ingredient list (shared by Cook Mode and Cook Session).
struct CookIngredientChecklist: View {
    let ingredients: [Ingredient]
    @Binding var checked: Set<String>
    var textScale: Double = 1.0

    var body: some View {
        ForEach(ingredients) { ing in
            Button {
                if checked.contains(ing.id) { checked.remove(ing.id) } else { checked.insert(ing.id) }
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Image(systemName: checked.contains(ing.id) ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(checked.contains(ing.id) ? .orange : .secondary)
                    Text(RecipeIngredientText.line(ing))
                        .font(RecipeTextScale.font(textScale))
                        .strikethrough(checked.contains(ing.id))
                        .foregroundStyle(checked.contains(ing.id) ? .secondary : .primary)
                        .multilineTextAlignment(.leading)
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }
}

// MARK: - Cook Mode

struct CookModeView: View {
    @Environment(\.dismiss) private var dismiss
    let recipe: Recipe
    var plannedEvent: CookingEvent?
    /// Externally owned timers (Cook Session shares one store across recipes).
    var timerStore: CookTimerStore?
    /// When false the "Done Cooking — Log Cook" finish is hidden (e.g. read-only previews).
    var allowsLogging: Bool = true

    @State private var ownTimers = CookTimerStore()
    @State private var stepIndex = 0
    @State private var ingredientChecks: Set<String> = []
    @State private var substepChecks: Set<String> = []
    @State private var showingIngredients = false
    @State private var showingAddTimer = false
    @State private var showingLogCook = false
    @AppStorage("cookyourbooks.cookmode.showSimplified") private var showSimplified = true
    @AppStorage(RecipeTextScale.storageKey) private var textScale: Double = 1.0

    private var timers: CookTimerStore { timerStore ?? ownTimers }

    private var currentStep: Instruction? {
        guard recipe.instructions.indices.contains(stepIndex) else { return nil }
        return recipe.instructions[stepIndex]
    }

    private var isLastStep: Bool { stepIndex + 1 >= recipe.instructions.count }

    private var hasAnySimplified: Bool {
        recipe.instructions.contains { !($0.simplifiedSteps ?? []).isEmpty }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 18) {
                if let step = currentStep {
                    stepHeader(step)
                    ScrollView {
                        stepBody(step)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    navigationButtons
                } else {
                    ContentUnavailableView("No Instructions", systemImage: "list.number")
                    if allowsLogging {
                        Button("Done Cooking — Log Cook") { showingLogCook = true }
                            .buttonStyle(.borderedProminent)
                            .tint(.orange)
                    }
                }
                CookTimersBar(store: timers)
            }
            .padding(24)
            .navigationTitle(recipe.title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { toolbarContent }
            .sheet(isPresented: $showingIngredients) { ingredientsSheet }
            .sheet(isPresented: $showingAddTimer) {
                AddCookTimerSheet { label, secs in timers.add(label: label, seconds: secs) }
            }
            .sheet(isPresented: $showingLogCook) {
                LogOrPlanCookSheet(mode: .log, recipeId: recipe.id, existing: plannedEvent, cookedRecipe: recipe) { dismiss() }
            }
        }
        .cookingSheetSize(width: 560, height: 520)
        .modifier(CookIdleTimerModifier())
        .onDisappear { if timerStore == nil { ownTimers.stop() } }
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            Button("Close") { dismiss() }
        }
        ToolbarItemGroup(placement: .primaryAction) {
            Button {
                showingIngredients = true
            } label: {
                Label("Ingredients", systemImage: "list.bullet.clipboard")
            }
            .keyboardShortcut("i", modifiers: .command)
            Button {
                showingAddTimer = true
            } label: {
                Label("Add Timer", systemImage: "timer")
            }
            Menu {
                if hasAnySimplified {
                    Toggle("Show Simplified Steps", isOn: $showSimplified)
                }
                Button("Larger Text") { textScale = RecipeTextScale.larger(textScale) }
                Button("Smaller Text") { textScale = RecipeTextScale.smaller(textScale) }
                if allowsLogging {
                    Divider()
                    Button("Log This Cook…") { showingLogCook = true }
                }
            } label: {
                Label("Options", systemImage: "textformat.size")
            }
        }
    }

    private func stepHeader(_ step: Instruction) -> some View {
        HStack {
            Text("Step \(stepIndex + 1) of \(recipe.instructions.count)")
                .font(.headline)
                .foregroundStyle(.orange)
            Spacer()
            if let temp = step.temperature {
                Label(temp.formatted, systemImage: "thermometer.medium")
                    .font(.subheadline.bold())
                    .foregroundStyle(.red)
            }
        }
    }

    @ViewBuilder
    private func stepBody(_ step: Instruction) -> some View {
        let simplified = step.simplifiedSteps ?? []
        VStack(alignment: .leading, spacing: 16) {
            if showSimplified && !simplified.isEmpty {
                ForEach(Array(simplified.enumerated()), id: \.offset) { idx, sub in
                    simplifiedRow(stepId: step.id, index: idx, sub: sub)
                }
                Text(step.text)
                    .font(RecipeTextScale.font(textScale, relative: 0.85))
                    .foregroundStyle(.secondary)
            } else {
                Text(step.text)
                    .font(RecipeTextScale.font(textScale, relative: 1.35))
                    .lineSpacing(6)
                    .textSelection(.enabled)
            }

            if let subs = step.subInstructions, !subs.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(subs, id: \.self) { sub in
                        Text("• \(sub)").font(RecipeTextScale.font(textScale))
                    }
                }
            }

            stepIngredients(step)

            let durations = CookingDurationParser.durations(for: step)
            if !durations.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Timers").font(.caption.uppercaseSmallCaps()).foregroundStyle(.secondary)
                    CookChipFlow(items: durations) { d in
                        Button {
                            timers.add(label: "Step \(step.stepNumber) · \(d.label)", seconds: d.seconds)
                            CookTimerAlert.tick()
                        } label: {
                            Label(d.label, systemImage: "timer")
                        }
                        .buttonStyle(.bordered)
                        .tint(.orange)
                    }
                }
            }

            if let notes = step.notes, !notes.isEmpty {
                Label(notes, systemImage: "lightbulb")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func simplifiedRow(stepId: String, index: Int, sub: SimplifiedStep) -> some View {
        let key = "\(stepId)#\(index)"
        let done = substepChecks.contains(key)
        return HStack(alignment: .firstTextBaseline, spacing: 10) {
            Button {
                if done { substepChecks.remove(key) } else { substepChecks.insert(key) }
            } label: {
                Image(systemName: done ? "checkmark.square.fill" : "square")
                    .foregroundStyle(done ? .orange : .secondary)
            }
            .buttonStyle(.plain)
            VStack(alignment: .leading, spacing: 2) {
                Text(sub.text)
                    .font(RecipeTextScale.font(textScale, relative: 1.2))
                    .strikethrough(done)
                    .foregroundStyle(done ? .secondary : .primary)
                if let notes = sub.notes, !notes.isEmpty {
                    Text(notes).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 4)
            if let temp = sub.temperature {
                Text(temp.formatted).font(.caption.bold()).foregroundStyle(.red)
            }
            if let dur = sub.durationSec, (1...CookingDurationParser.maximumSeconds).contains(dur) {
                Button {
                    timers.add(label: sub.text, seconds: dur)
                    CookTimerAlert.tick()
                } label: {
                    Label(CookingDurationParser.formatClock(dur, style: .words), systemImage: "timer")
                }
                .buttonStyle(.bordered)
                .tint(.orange)
            }
        }
    }

    @ViewBuilder
    private func stepIngredients(_ step: Instruction) -> some View {
        let referenced: [(Ingredient, Quantity?)] = step.ingredientRefs.compactMap { ref in
            recipe.ingredients.first { $0.id == ref.ingredientId }.map { ($0, ref.quantity) }
        }
        if !referenced.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text("For this step").font(.caption.uppercaseSmallCaps()).foregroundStyle(.secondary)
                ForEach(Array(referenced.enumerated()), id: \.offset) { _, pair in
                    let (ing, overrideQty) = pair
                    let qty = overrideQty ?? ing.quantity
                    Button {
                        if ingredientChecks.contains(ing.id) { ingredientChecks.remove(ing.id) } else { ingredientChecks.insert(ing.id) }
                    } label: {
                        HStack {
                            Image(systemName: ingredientChecks.contains(ing.id) ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(ingredientChecks.contains(ing.id) ? .orange : .secondary)
                            Text([qty?.formatted, ing.name].compactMap { $0 }.joined(separator: " "))
                                .font(RecipeTextScale.font(textScale, weight: .medium))
                                .strikethrough(ingredientChecks.contains(ing.id))
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
        }
    }

    private var navigationButtons: some View {
        HStack(spacing: 16) {
            Button {
                if stepIndex > 0 {
                    stepIndex -= 1
                    CookTimerAlert.tick()
                }
            } label: {
                Label("Previous", systemImage: "chevron.left").frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(stepIndex == 0)
            .keyboardShortcut(.leftArrow, modifiers: [])

            if isLastStep {
                if allowsLogging {
                    Button {
                        showingLogCook = true
                    } label: {
                        Label("Done Cooking — Log Cook", systemImage: "checkmark.seal.fill").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.green)
                } else {
                    Button {
                        dismiss()
                    } label: {
                        Label("Finish", systemImage: "checkmark").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.green)
                }
            } else {
                Button {
                    stepIndex += 1
                    CookTimerAlert.tick()
                } label: {
                    Label("Next", systemImage: "chevron.right").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
                .keyboardShortcut(.rightArrow, modifiers: [])
            }
        }
        .controlSize(.large)
    }

    private var ingredientsSheet: some View {
        NavigationStack {
            List {
                if let servings = recipe.servings {
                    Text(servings.formatted).font(.subheadline).foregroundStyle(.secondary)
                }
                CookIngredientChecklist(ingredients: recipe.ingredients, checked: $ingredientChecks, textScale: textScale)
            }
            .navigationTitle("Ingredients")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Uncheck All") { ingredientChecks.removeAll() }
                        .disabled(ingredientChecks.isEmpty)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { showingIngredients = false }
                }
            }
        }
        .cookingSheetSize(width: 380, height: 440)
        #if os(iOS)
        .presentationDetents([.medium, .large])
        #endif
    }

}

@MainActor
struct CookIdleTimerModifier: ViewModifier {
    #if os(iOS)
    @State private var id = UUID()
    private static var activeViews: Set<UUID> = []
    private static var previousValue = false
    #endif

    func body(content: Content) -> some View {
        #if os(iOS)
        content.onAppear {
            if Self.activeViews.isEmpty {
                Self.previousValue = UIApplication.shared.isIdleTimerDisabled
            }
            Self.activeViews.insert(id)
            UIApplication.shared.isIdleTimerDisabled = true
        }
        .onDisappear {
            if Self.activeViews.remove(id) != nil, Self.activeViews.isEmpty {
                UIApplication.shared.isIdleTimerDisabled = Self.previousValue
            }
        }
        #else
        content
        #endif
    }
}

/// Simple wrapping chip layout.
struct CookChipFlow<Item: Hashable, Content: View>: View {
    let items: [Item]
    @ViewBuilder let content: (Item) -> Content

    var body: some View {
        CookChipFlowLayout(spacing: 8) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                content(item)
            }
        }
    }
}

/// Minimal flow layout (iOS 16+/macOS 13+ `Layout`).
struct CookChipFlowLayout: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, widest: CGFloat = 0
        for sv in subviews {
            let size = sv.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > maxWidth {
                y += rowHeight + spacing
                x = 0
                rowHeight = 0
            }
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            widest = max(widest, x - spacing)
        }
        return CGSize(width: proposal.width ?? widest, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowHeight: CGFloat = 0
        for sv in subviews {
            let size = sv.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX {
                y += rowHeight + spacing
                x = bounds.minX
                rowHeight = 0
            }
            sv.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}
