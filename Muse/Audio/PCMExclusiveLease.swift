import CoreAudio
import Foundation

final class PCMExclusiveLease {
    let id = UUID()
    enum RouteError: Error { case sourceChanged }
    private let owner: () -> pid_t?
    private let setOwner: (pid_t) throws -> Void
    private var restoreVolume: (() throws -> Void)?
    private var acquiredSource: HAL.BuiltInOutput?
    private var headphoneDevice: MuseDevice?
    private(set) var headphoneLevel: Float?
    private var acquired = false
    var isHeadphoneJack: Bool { headphoneDevice != nil }
    var headphoneRouteIsValid: Bool {
        guard let headphoneDevice else { return true }
        return held && HAL.builtInOutput(headphoneDevice.id) == .headphones
    }
    var held: Bool { acquired && owner() == getpid() }

    func resolveDefault(in devices: [MuseDevice], device: MuseDevice,
                        defaultUID: @autoclosure () -> String?) -> MuseDevice? {
        // Hogging a built-in output can make macOS advertise a temporary default.
        if acquiredSource == nil, let uid = defaultUID() {
            return devices.first { $0.uid == uid }
        }
        if isHeadphoneJack || held {
            return devices.first { $0.uid == device.uid && $0.id == device.id }
        }
        guard acquiredSource != nil, let uid = defaultUID() else { return nil }
        return devices.first { $0.uid == uid }
    }

    convenience init(device: MuseDevice, manageSpeakerVolume: Bool = false, manageHeadphoneVolume: Bool = false,
                     savedHeadphoneLevel: Float? = nil, legacyHeadphoneLevel: Float? = nil,
                     softwareVolume: Double = 1, expectingHeadphoneJack: Bool) throws {
        try self.init(source: HAL.builtInOutput(device.id), owner: {
            guard HAL.uid(device.id) == device.uid, HAL.alive(device.id) else { return nil }
            return HAL.value(device.id, kAudioDevicePropertyHogMode, zero: pid_t(-1))
        }, setOwner: { try HAL.set(device.id, kAudioDevicePropertyHogMode, $0) })
        let output = acquiredSource
        if (output == .headphones) != expectingHeadphoneJack {
            release()
            throw RouteError.sourceChanged
        }
        if output == .headphones { headphoneDevice = device }
        guard (manageSpeakerVolume && output == .speaker) || (manageHeadphoneVolume && isHeadphoneJack) else { return }
        let scope = kAudioObjectPropertyScopeOutput
        let volumeKey = kAudioDevicePropertyVolumeScalar, muteKey = kAudioDevicePropertyMute
        do {
            guard let volume = HAL.value(device.id, volumeKey, scope: scope, zero: Float32(0)),
                  (0...1).contains(volume), let mute = HAL.value(device.id, muteKey, scope: scope, zero: UInt32(0)) else {
                throw MuseError.message(L10n.text("volume.device.unavailable"))
            }
            // Install rollback before changing either property; keep it across track skips.
            restoreVolume = {
                guard HAL.builtInOutput(device.id) == output else { throw MuseError.message(L10n.text("volume.device.unavailable")) }
                do {
                    if mute != 0 { try HAL.set(device.id, muteKey, mute, scope: scope) }
                    try HAL.set(device.id, volumeKey, volume, scope: scope)
                } catch {
                    // Do not hand a full-volume, unmuted speaker back to other apps on failure.
                    try HAL.set(device.id, muteKey, UInt32(1), scope: scope)
                    throw error
                }
                try HAL.set(device.id, muteKey, mute, scope: scope)
            }
            guard held, HAL.builtInOutput(device.id) == output else {
                throw MuseError.message(L10n.text("volume.device.unavailable"))
            }
            if isHeadphoneJack {
                headphoneLevel = mute == 0 ? volume : 0
                // Fold the old software attenuation into the device's own (nonlinear) gain curve.
                let target = try savedHeadphoneLevel ?? Self.combinedLevel(
                    legacyHeadphoneLevel ?? (mute == 0 ? volume : 0), gain: softwareVolume,
                    dbRange: HAL.value(device.id, kAudioDevicePropertyVolumeRangeDecibels, scope: scope, zero: AudioValueRange()),
                    toScalar: { HAL.value(device.id, kAudioDevicePropertyVolumeDecibelsToScalar, scope: scope, zero: $0) })
                if target != headphoneLevel {
                    try setHeadphoneLevel(target)
                }
            } else {
                if volume != 1 { try HAL.set(device.id, volumeKey, Float32(1), scope: scope) }
                if mute != 0 {
                    guard held, HAL.builtInOutput(device.id) == .speaker else {
                        throw MuseError.message(L10n.text("volume.device.unavailable"))
                    }
                    try HAL.set(device.id, muteKey, UInt32(0), scope: scope)
                }
            }
        } catch {
            release()
            throw error
        }
    }

    static func combinedLevel(_ level: Float, gain: Double, dbRange: AudioValueRange?,
                              toScalar: (Float) -> Float?) throws -> Float {
        guard (0...1).contains(level), (0...1).contains(gain) else {
            throw MuseError.message(L10n.text("volume.device.unavailable"))
        }
        if gain == 0 || level == 0 { return 0 }
        if gain == 1 { return level }
        guard let dbRange, dbRange.mMinimum.isFinite, dbRange.mMaximum.isFinite,
              dbRange.mMinimum < dbRange.mMaximum else {
            throw MuseError.message(L10n.text("volume.device.unavailable"))
        }
        // On the Mac jack ScalarToDecibels is linear even when the actual gain curve isn't.
        // Invert DecibelsToScalar instead, using the quieter bound.
        var low = Float(dbRange.mMinimum), high = Float(dbRange.mMaximum)
        for _ in 0..<20 {
            let mid = (low + high) / 2
            guard let scalar = toScalar(mid), (0...1).contains(scalar) else {
                throw MuseError.message(L10n.text("volume.device.unavailable"))
            }
            if scalar <= level { low = mid } else { high = mid }
        }
        let target = low + Float(MuseVolumeScale.decibels(for: gain))
        if target <= Float(dbRange.mMinimum) { return 0 }
        guard let result = toScalar(target), (0...level).contains(result) else {
            throw MuseError.message(L10n.text("volume.device.unavailable"))
        }
        return result
    }

    func setHeadphoneLevel(_ level: Float) throws {
        guard (0...1).contains(level), headphoneLevel != nil, let device = headphoneDevice, headphoneRouteIsValid else {
            throw MuseError.message(L10n.text("volume.device.unavailable"))
        }
        let scope = kAudioObjectPropertyScopeOutput
        try HAL.set(device.id, kAudioDevicePropertyVolumeScalar, level, scope: scope)
        let targetMute = UInt32(level == 0 ? 1 : 0)
        guard headphoneRouteIsValid,
              let mute = HAL.value(device.id, kAudioDevicePropertyMute, scope: scope, zero: UInt32(0)) else {
            throw MuseError.message(L10n.text("volume.device.unavailable"))
        }
        if mute != targetMute {
            try HAL.set(device.id, kAudioDevicePropertyMute, targetMute, scope: scope)
        }
        headphoneLevel = level
    }

    init(source: @autoclosure () -> HAL.BuiltInOutput? = nil,
         owner: @escaping () -> pid_t?, setOwner: @escaping (pid_t) throws -> Void) throws {
        self.owner = owner; self.setOwner = setOwner
        guard let pid = owner() else { throw MuseError.message(L10n.text("exclusive.unreported")) }
        guard pid == -1 else { throw MuseError.message(L10n.text("exclusive.busy")) }
        try setOwner(getpid())
        acquired = true
        guard held else { throw MuseError.message(L10n.text("exclusive.unconfirmed")) }
        acquiredSource = source()
    }
    func release() {
        guard held else { acquired = false; return }
        if let restoreVolume {
            do { try restoreVolume(); self.restoreVolume = nil }
            catch { NSLog("Muse: 恢复设备音量失败：%@", error.localizedDescription) }
        }
        do { try setOwner(-1); acquired = false }
        catch { NSLog("Muse: 释放 PCM 独占失败：%@", error.localizedDescription) }
    }
    deinit { release() }
}
