import CoreAudio
import Foundation

final class OutputMonitor {
    private var rateListener: (AudioDeviceID, AudioObjectPropertyListenerBlock)?
    private var rateAddress = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate,
        mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)

    func observeRate(_ device: AudioDeviceID?, change: @escaping () -> Void) {
        guard device != rateListener?.0 else { return }
        if let (id, block) = rateListener {
            AudioObjectRemovePropertyListenerBlock(id, &rateAddress, .main, block)
            rateListener = nil
        }
        guard let device else { return }
        let block: AudioObjectPropertyListenerBlock = { _, _ in change() }
        let status = AudioObjectAddPropertyListenerBlock(device, &rateAddress, .main, block)
        if status == noErr { rateListener = (device, block) }
        else { NSLog("Muse: cannot observe sample rate for device %u: %d", device, status) }
    }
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
        observeRate(nil) {}
        for (var address, listener) in subscriptions {
            AudioObjectRemovePropertyListenerBlock(system, &address, .main, listener)
        }
    }
}
