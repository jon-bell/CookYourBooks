import CookYourBooksDomain
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

struct CookModeView: View {
    @Environment(\.dismiss) private var dismiss
    let recipe: Recipe

    @State private var stepIndex = 0
    @State private var timerSecondsRemaining: Int?
    @State private var timerActive = false

    private var currentStep: Instruction? {
        guard recipe.instructions.indices.contains(stepIndex) else { return nil }
        return recipe.instructions[stepIndex]
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 24) {
                if let step = currentStep {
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

                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            Text(step.text)
                                .font(.title2)
                                .lineSpacing(6)

                            let referencedIngredients = step.ingredientRefs.compactMap { ref in
                                recipe.ingredients.first { $0.id == ref.ingredientId }.map { ($0, ref.quantity) }
                            }
                            if !referencedIngredients.isEmpty {
                                VStack(alignment: .leading, spacing: 6) {
                                    Text("For this step").font(.caption.uppercaseSmallCaps()).foregroundStyle(.secondary)
                                    ForEach(referencedIngredients, id: \.0.id) { ing, overrideQty in
                                        let qty = overrideQty ?? ing.quantity
                                        Text("• \(qty?.formatted ?? "") \(ing.name)")
                                            .font(.callout.weight(.medium))
                                    }
                                }
                                .padding(12)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
                            }

                            if let simplified = step.simplifiedSteps, !simplified.isEmpty {
                                ForEach(simplified, id: \.text) { sub in
                                    HStack {
                                        Text("→ \(sub.text)").font(.body)
                                        Spacer()
                                        if let dur = sub.durationSec, dur > 0 {
                                            Button("\(dur / 60)m") {
                                                timerSecondsRemaining = dur
                                                timerActive = true
                                            }
                                            .buttonStyle(.bordered)
                                        }
                                    }
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }

                    if let remaining = timerSecondsRemaining {
                        HStack {
                            Label(formatTimer(remaining), systemImage: "timer")
                                .font(.title3.monospacedDigit().bold())
                            Spacer()
                            Button(timerActive ? "Pause" : "Resume") { timerActive.toggle() }
                            Button("Reset") {
                                timerActive = false
                                timerSecondsRemaining = nil
                            }
                        }
                        .padding()
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
                    }

                    HStack(spacing: 16) {
                        Button {
                            if stepIndex > 0 { stepIndex -= 1 }
                        } label: {
                            Label("Previous", systemImage: "chevron.left").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .disabled(stepIndex == 0)

                        Button {
                            if stepIndex + 1 < recipe.instructions.count { stepIndex += 1 }
                        } label: {
                            Label("Next", systemImage: "chevron.right").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.orange)
                        .disabled(stepIndex + 1 >= recipe.instructions.count)
                    }
                } else {
                    ContentUnavailableView("No Instructions", systemImage: "list.number")
                }
            }
            .padding(24)
            .navigationTitle(recipe.title)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .frame(minWidth: 520, minHeight: 460)
        .onAppear {
            #if canImport(UIKit)
            UIApplication.shared.isIdleTimerDisabled = true
            #endif
        }
        .onDisappear {
            #if canImport(UIKit)
            UIApplication.shared.isIdleTimerDisabled = false
            #endif
        }
        .task(id: timerActive) {
            while timerActive, let rem = timerSecondsRemaining, rem > 0 {
                try? await Task.sleep(for: .seconds(1))
                if timerActive, let cur = timerSecondsRemaining, cur > 0 {
                    timerSecondsRemaining = cur - 1
                }
            }
            if timerSecondsRemaining == 0 { timerActive = false }
        }
    }

    private func formatTimer(_ sec: Int) -> String {
        String(format: "%02d:%02d", sec / 60, sec % 60)
    }
}
