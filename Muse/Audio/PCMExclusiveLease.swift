import CoreAudio
import Foundation

final class PCMExclusiveLease {
    private let owner: () -> pid_t?
    private let setOwner: (pid_t) throws -> Void
    private var restoreSpeaker: (() throws -> Void)?
    private var acquired = false
    var held: Bool { acquired && owner() == getpid() }

    convenience init(device: MuseDevice, manageSpeakerVolume: Bool = false) throws {
        try self.init(owner: {
            guard HAL.uid(device.id) == device.uid, HAL.alive(device.id) else { return nil }
            return HAL.value(device.id, kAudioDevicePropertyHogMode, zero: pid_t(-1))
        }, setOwner: { try HAL.set(device.id, kAudioDevicePropertyHogMode, $0) })
        guard manageSpeakerVolume, HAL.builtInSpeaker(device.id) else { return }
        let scope = kAudioObjectPropertyScopeOutput
        let volumeKey = kAudioDevicePropertyVolumeScalar, muteKey = kAudioDevicePropertyMute
        do {
            guard let volume = HAL.value(device.id, volumeKey, scope: scope, zero: Float32(0)),
                  (0...1).contains(volume), let mute = HAL.value(device.id, muteKey, scope: scope, zero: UInt32(0)) else {
                throw MuseError.message(L10n.text("volume.speaker.unavailable"))
            }
            // Install rollback before changing either property; keep it across track skips.
            restoreSpeaker = {
                guard HAL.builtInSpeaker(device.id) else { throw MuseError.message(L10n.text("volume.speaker.unavailable")) }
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
            if volume != 1 { try HAL.set(device.id, volumeKey, Float32(1), scope: scope) }
            if mute != 0 { try HAL.set(device.id, muteKey, UInt32(0), scope: scope) }
        } catch {
            release()
            throw error
        }
    }

    init(owner: @escaping () -> pid_t?, setOwner: @escaping (pid_t) throws -> Void) throws {
        self.owner = owner; self.setOwner = setOwner
        guard let pid = owner() else { throw MuseError.message(L10n.text("exclusive.unreported")) }
        guard pid == -1 else { throw MuseError.message(L10n.text("exclusive.busy")) }
        try setOwner(getpid())
        acquired = true
        guard held else { throw MuseError.message(L10n.text("exclusive.unconfirmed")) }
    }
    func release() {
        guard held else { acquired = false; return }
        if let restoreSpeaker {
            do { try restoreSpeaker(); self.restoreSpeaker = nil }
            catch { NSLog("Muse: 恢复内置扬声器音量失败：%@", error.localizedDescription) }
        }
        do { try setOwner(-1); acquired = false }
        catch { NSLog("Muse: 释放 PCM 独占失败：%@", error.localizedDescription) }
    }
    deinit { release() }
}
