import CoreAudio
import Foundation

enum PCMRateMatch {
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
                throw MuseError.message("USB 输出已更改")
            }
            try HAL.set(device.id, kAudioDevicePropertyNominalSampleRate, rate)
        }, wait: { try await Task.sleep(for: .milliseconds(50)) })
    }

    @MainActor static func negotiate(rate: Double, current: () -> Double?, supports: () -> Bool,
                                     request: () throws -> Void, wait: () async throws -> Void) async throws -> String? {
        try Task.checkCancellation()
        guard rate.isFinite, rate > 0 else { return "源文件采样率未知，使用设备当前设置" }
        if current() == rate { return nil }
        guard supports() else { return "设备未报告支持源采样率，使用设备当前设置" }
        do { try request() }
        catch { return "未能切换设备采样率：\(error.localizedDescription)" }
        for _ in 0..<20 {
            if current() == rate { return nil }
            try await wait()
        }
        return current() == rate ? nil : "设备未在一秒内确认目标采样率，使用设备当前设置"
    }
}
