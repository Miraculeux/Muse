import Foundation
import SwiftUI

enum MuseVolumeScale {
    static let range = -60.0...0.0
    static let jackStepPercent = 0.1
    static let jackFinePercent = 0.01

    static func savedNumber(in preferences: UserDefaults, key: String) throws -> Double? {
        guard let object = preferences.object(forKey: key) else { return nil }
        guard let number = object as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite else { throw MuseError.message(L10n.text("volume.invalid")) }
        return number.doubleValue
    }

    static func savedGain(in preferences: UserDefaults, key: String) throws -> Double? {
        guard let gain = try savedNumber(in: preferences, key: key) else { return nil }
        guard (0...1).contains(gain) else { throw MuseError.message(L10n.text("volume.invalid")) }
        return gain
    }

    static func jackStep(at percent: Double, increasing: Bool) -> Double {
        // HAL levels arrive as Float scalars; compare on the displayed percentage grid.
        let level = sliderValue(percent, in: 0...100, step: jackFinePercent)
        return (increasing ? level < 1 : level <= 1) ? jackFinePercent : jackStepPercent
    }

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

    static func adjusted(_ value: Double, by amount: Double, in range: ClosedRange<Double>) -> Double {
        if value == -.infinity { return amount > 0 ? range.lowerBound : value }
        return min(range.upperBound, max(range.lowerBound, value + amount))
    }
}

enum JackVolume: Equatable {
    case hardware(Float) // Core Audio scalar; zero is mute.
    case software(Int)   // Whole dB below the jack's minimum selectable non-muted level.

    static let minimum: Float = 0.0001
    static let boundary = 31.0
    var scalar: Float {
        switch self { case .hardware(let level): level; case .software: Self.minimum }
    }
    var gain: Double {
        switch self { case .software(let db): MuseVolumeScale.gain(for: Double(db)); case .hardware(let level): level == 0 ? 0 : 1 }
    }
    var stored: Double {
        switch self { case .hardware(let level): Double(level); case .software(let db): Double(db) }
    }
    init(stored: Double) throws {
        if (0...1).contains(stored) { self = .hardware(Float(stored)) }
        else if (-30 ... -1).contains(stored), stored.rounded() == stored { self = .software(Int(stored)) }
        else { throw MuseError.message(L10n.text("volume.invalid")) }
    }
    static func saved(in preferences: UserDefaults, key: String, hardwareOnly: Bool = false) throws -> Self? {
        guard let value = try MuseVolumeScale.savedNumber(in: preferences, key: key) else { return nil }
        guard !hardwareOnly || value >= 0 else {
            throw MuseError.message(L10n.text("volume.invalid"))
        }
        return try Self(stored: value)
    }
    var position: Double {
        switch self {
        case .software(let db): return Self.boundary + Double(db)
        case .hardware(let level):
            guard level > 0 else { return 0 }
            return Self.boundary + (100 - Self.boundary) * log10(max(1, Double(level / Self.minimum))) / 4
        }
    }
    init(position: Double) {
        let boundary = Self.boundary
        if position < 0.5 { self = .hardware(0) }
        else if position.rounded() < boundary { self = .software(Int(position.rounded() - boundary)) }
        else {
            let percent = 0.01 * pow(10, 4 * (position - boundary) / (100 - boundary))
            self = .hardware(Float(MuseVolumeScale.sliderValue(percent, in: 0.01...100, step: 0.01) / 100))
        }
    }
    func nudged(up: Bool, fine: Bool = false) -> Self {
        switch self {
        case .hardware(0): return up ? .software(-30) : self
        case .software(let db): return Self(position: Self.boundary + Double(db + (up ? 1 : -1)))
        case .hardware(let level):
            if !up, level <= Self.minimum { return .software(-1) }
            let percent = Double(level) * 100
            let step = fine ? MuseVolumeScale.jackFinePercent : MuseVolumeScale.jackStep(at: percent, increasing: up)
            let next = MuseVolumeScale.sliderValue(percent + (up ? step : -step), in: 0.01...100, step: 0.01)
            return .hardware(Float(next / 100))
        }
    }
    var label: String {
        switch self {
        case .hardware(0): L10n.text("volume.muted")
        case .hardware(let level): MuseVolumeControl.Unit.percent.format(Double(level) * 100)
        case .software(let db): "\(db) dB"
        }
    }
}

struct JackVolumeControl: View {
    let value: JackVolume
    let commit: (JackVolume) -> Void
    @State private var precisionOpen = false

    var body: some View {
        HStack(spacing: 6) {
            VStack(spacing: 0) {
                Slider(value: Binding(get: { value.position }, set: { commit(JackVolume(position: $0)) }), in: 0...100)
                    .tint(value.stored < 0 ? .orange : .accentColor)
                    .accessibilityLabel(L10n.text("player.volume"))
                    .accessibilityValue(value.label)
                    .onKeyPress(keys: [.leftArrow, .rightArrow, .downArrow, .upArrow]) { press in
                        commit(value.nudged(up: press.key == .rightArrow || press.key == .upArrow))
                        return .handled
                    }
                    .accessibilityAdjustableAction { direction in
                        switch direction {
                        case .increment: commit(value.nudged(up: true))
                        case .decrement: commit(value.nudged(up: false))
                        @unknown default: break
                        }
                    }
                GeometryReader { geo in
                    HStack(spacing: 0) {
                        Text(L10n.text("volume.jack.software")).frame(width: geo.size.width * JackVolume.boundary / 100)
                        Divider()
                        Text(L10n.text("volume.jack.hardware")).frame(maxWidth: .infinity)
                    }.font(.caption2).lineLimit(1).minimumScaleFactor(0.7)
                }.frame(height: 15).allowsHitTesting(false)
            }
            Button(value.label) { precisionOpen.toggle() }
                .font(.caption.monospacedDigit()).buttonStyle(.plain).frame(minWidth: 64, alignment: .trailing)
                .help(L10n.text("volume.precision"))
                .popover(isPresented: $precisionOpen) {
                    VStack {
                        Text(L10n.text("volume.headphones.level"))
                        Text(value.label).monospacedDigit()
                        HStack {
                            Button("−") { commit(value.nudged(up: false, fine: true)) }.disabled(value == .hardware(0))
                            Button("+") { commit(value.nudged(up: true, fine: true)) }.disabled(value == .hardware(1))
                        }
                    }.padding()
                }
        }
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
                nudge(increasing: press.key == .rightArrow || press.key == .upArrow)
                return .handled
            }
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: nudge(increasing: true)
                case .decrement: nudge(increasing: false)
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

    private func nudge(increasing: Bool) {
        adjust(increasing ? step : -step)
    }

    private func adjust(_ amount: Double) {
        draft = nil
        guard let value else { return }
        let next = MuseVolumeScale.adjusted(value, by: amount, in: range)
        if next != value { commit(next) }
    }
}
