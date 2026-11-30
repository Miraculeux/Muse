import CoreAudio
import Foundation

final class PCMExclusiveLease {
    private let owner: () -> pid_t?
    private let setOwner: (pid_t) throws -> Void
    private var acquired = false
    var held: Bool { acquired && owner() == getpid() }

    convenience init(device: MuseDevice) throws {
        try self.init(owner: {
            guard HAL.uid(device.id) == device.uid, HAL.alive(device.id) else { return nil }
            return HAL.value(device.id, kAudioDevicePropertyHogMode, zero: pid_t(-1))
        }, setOwner: { try HAL.set(device.id, kAudioDevicePropertyHogMode, $0) })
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
        do { try setOwner(-1); acquired = false }
        catch { NSLog("Muse: 释放 PCM 独占失败：%@", error.localizedDescription) }
    }
    deinit { release() }
}
