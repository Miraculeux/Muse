import CoreAudio
import Foundation

final class OutputMonitor {
    private let system = AudioObjectID(kAudioObjectSystemObject)
    private var subscriptions: [(AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    init(change: @escaping () -> Void) {
        for selector in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultOutputDevice] {
            var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                      mElement: kAudioObjectPropertyElementMain)
            let block: AudioObjectPropertyListenerBlock = { _, _ in change() }
            if AudioObjectAddPropertyListenerBlock(system, &address, .main, block) == noErr {
                subscriptions.append((address, block))
            }
        }
    }
    deinit {
        for (var address, listener) in subscriptions {
            AudioObjectRemovePropertyListenerBlock(system, &address, .main, listener)
        }
    }
}
