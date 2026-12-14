import CoreAudio
import Foundation

enum PCMRateMatch {
    static func serverDetail(source: Double, dsd: Bool, input: Double) -> L10n.Message? {
        guard source.isFinite, source > 0 else { return nil }
        let rate = dsd ? Double(LANDSDPCMReader.rate) : source
        var lines: [L10n.Message] = []
        if dsd { lines.append(.key("rate.serverDSD", .literal("\(rate / 1000)"))) }
        if input != rate {
            lines.append(.key("rate.serverSRC", .literal("\(rate / 1000)"), .literal("\(input / 1000)")))
        }
        return lines.isEmpty ? nil : .lines(lines)
    }

    @MainActor static func networkDetail(input: Double, output: Double?, matching: Bool, note: String?) -> L10n.Message? {
        guard let output, output.isFinite, output > 0 else {
            return note.map { .lines([.key("rate.unknown"), .literal($0)]) } ?? .key("rate.unknown")
        }
        guard input != output else { return nil }
        let reason = note.map(L10n.Message.literal) ?? .key(matching ? "rate.changed" : "rate.current")
        return .lines([.literal("SRC: \(input / 1000) → \(output / 1000) kHz"), reason])
    }

    @MainActor static func preferDSDConversionRates(
        attempt: (Double) async throws -> String?
    ) async throws -> [String] {
        var failures: [String] = []
        for rate in [176_400.0, 88_200.0] {
            try Task.checkCancellation()
            guard let reason = try await attempt(rate) else { break }
            failures.append("\(rate / 1000) kHz：\(reason)")
        }
        return failures
    }
    static func canPrequeue(current: Double, next: Double, matching: Bool) -> Bool {
        !matching || (current > 0 && current == next)
    }

    @MainActor static func configure(_ device: MuseDevice, rate: Double) async throws -> String? {
        try await negotiate(rate: rate, current: {
            HAL.value(device.id, kAudioDevicePropertyNominalSampleRate, zero: Double(0))
        }, supports: {
            HAL.array(device.id, kAudioDevicePropertyAvailableNominalSampleRates, zero: AudioValueRange())
                .contains { HAL.includes($0, rate) }
        }, request: {
            guard HAL.uid(device.id) == device.uid, HAL.alive(device.id), HAL.usb(device.id) else {
                throw MuseError.message(L10n.text("output.usbChanged"))
            }
            try HAL.set(device.id, kAudioDevicePropertyNominalSampleRate, rate)
        }, wait: { try await Task.sleep(for: .milliseconds(50)) })
    }

    @MainActor static func negotiate(rate: Double, current: () -> Double?, supports: () -> Bool,
                                     request: () throws -> Void, wait: () async throws -> Void) async throws -> String? {
        try Task.checkCancellation()
        guard rate.isFinite, rate > 0 else { return L10n.text("rate.noSource") }
        if current() == rate { return nil }
        guard supports() else { return L10n.text("rate.unsupported") }
        do { try request() }
        catch { return L10n.text("rate.switchFailed", "\(error.localizedDescription)") }
        for _ in 0..<20 {
            if current() == rate { return nil }
            try await wait()
        }
        return current() == rate ? nil : L10n.text("rate.timeout")
    }
}
