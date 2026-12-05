import Foundation
import SwiftUI

enum MuseVolumeScale {
    static let range = -60.0...0.0

    static func decibels(for gain: Double) -> Double {
        gain > 0 ? 20 * log10(gain) : -.infinity
    }

    static func gain(for decibels: Double) -> Double {
        decibels == -.infinity ? 0 : pow(10, min(0, max(range.lowerBound, decibels)) / 20)
    }

    static func sliderValue(_ value: Double, in range: ClosedRange<Double>, step: Double) -> Double {
        let bounded = min(range.upperBound, max(range.lowerBound, value))
        if bounded == range.upperBound { return bounded }
        return min(range.upperBound, max(range.lowerBound,
            range.lowerBound + ((bounded - range.lowerBound) / step).rounded() * step))
    }
}

struct MuseVolumeControl: View {
    enum Unit {
        case decibels, percent

        func format(_ value: Double) -> String {
            if self == .decibels {
                return value.formatted(.number.precision(.fractionLength(1...3))) + " dB"
            }
            return value.formatted(.number.precision(.fractionLength(0...3))) + "%"
        }
    }

    let value: Double?
    let range: ClosedRange<Double>
    let step: Double
    let fineStep: Double
    let unit: Unit
    let muted: Bool
    var live = false
    var unavailableLabel: String?
    let commit: (Double) -> Void
    @State private var draft: Double?
    @State private var editing = false
    @State private var precisionOpen = false

    private var bounded: Double {
        min(range.upperBound, max(range.lowerBound, draft ?? value ?? range.lowerBound))
    }
    private var label: String {
        if let unavailableLabel { return unavailableLabel }
        guard let value = draft ?? value else { return L10n.text("volume.unknownDB") }
        if muted && draft == nil {
            return L10n.text(unit == .decibels ? "volume.silentDB" : "volume.muted")
        }
        return unit.format(value)
    }

    var body: some View {
        HStack(spacing: 6) {
            // Quantize the binding instead of drawing a native tick for every step.
            Slider(value: Binding(get: { bounded }, set: {
                let value = MuseVolumeScale.sliderValue($0, in: range, step: step)
                guard value != bounded else { return }
                draft = value
                if live || !editing { commit(value) }
                if !editing { draft = nil }
            }), in: range, onEditingChanged: { active in
                editing = active
                if !active {
                    if !live, let draft { commit(draft) }
                    draft = nil
                }
            })
            .accessibilityLabel(L10n.text("player.volume"))
            .accessibilityValue(label)
            .onKeyPress(keys: [.leftArrow, .rightArrow, .downArrow, .upArrow]) { press in
                adjust(press.key == .leftArrow || press.key == .downArrow ? -step : step)
                return .handled
            }
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: adjust(step)
                case .decrement: adjust(-step)
                @unknown default: break
                }
            }
            Button { precisionOpen.toggle() } label: {
                Text(label).font(.caption.monospacedDigit()).fixedSize()
                    .frame(minWidth: 64, alignment: .trailing)
            }
            .buttonStyle(.plain)
            .help(L10n.text("volume.precision"))
            .accessibilityLabel(L10n.text("volume.precision") + ", " + label)
            .popover(isPresented: $precisionOpen) {
                VStack(spacing: 10) {
                    Text(L10n.text("player.volume")).font(.headline)
                    Text(label).monospacedDigit()
                    adjustments(step)
                    if fineStep < step { adjustments(fineStep) }
                    Text(L10n.text(unit == .decibels ? "volume.relative" : "upnp.volumeNoDB"))
                        .font(.caption).foregroundStyle(.secondary)
                }.padding().frame(width: 260)
            }
        }
        .disabled(value == nil || unavailableLabel != nil)
        .onChange(of: value) { _, _ in if !editing { draft = nil } }
    }

    private func adjustments(_ amount: Double) -> some View {
        HStack {
            Button("-" + unit.format(amount)) { adjust(-amount) }.disabled(bounded <= range.lowerBound)
            Button("+" + unit.format(amount)) { adjust(amount) }.disabled(bounded >= range.upperBound)
        }
    }

    private func adjust(_ amount: Double) {
        draft = nil
        commit(min(range.upperBound, max(range.lowerBound, bounded + amount)))
    }
}
