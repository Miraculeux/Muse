import Foundation
import CoreAudio

struct MuseDevice: Identifiable, Hashable {
    let id: UInt32
    let uid: String
    let name: String
    let detail: String
    let rates: [Double]
}

enum AudioOutputs {
    static let carriers: [Double] = [176400, 352800, 705600, 1411200]

    /// A fresh, read-only snapshot. An advertised PCM carrier is necessary, but is
    /// not evidence that the DAC decodes DoP. Never persist approval by name or numeric ID.
    static func list() -> [MuseDevice] {
        let ids = HAL.array(UInt32(kAudioObjectSystemObject), kAudioHardwarePropertyDevices, zero: UInt32(0))
        return ids.compactMap { id -> MuseDevice? in
            let streams = HAL.outputs(id)
            guard !streams.isEmpty, let uid = HAL.uid(id), !uid.isEmpty else { return nil }
            let name = HAL.string(id,kAudioObjectPropertyName) ?? uid
            let usb = HAL.usb(id)
            let rates: [Double]
            if usb, streams.count == 1, HAL.alive(id) {
                let formats = HAL.formats(streams[0], kAudioStreamPropertyAvailablePhysicalFormats)
                let nominal = HAL.array(id, kAudioDevicePropertyAvailableNominalSampleRates, zero: AudioValueRange())
                rates = carriers.filter { r in
                    nominal.contains { HAL.includes($0,r) } && formats.contains { HAL.candidate($0,rate:r) != nil }
                }
            } else { rates = [] }
            return MuseDevice(id:id, uid:uid, name:name,
                              detail:usb ? L10n.text("output.usb") : L10n.text("output.system"), rates:rates)
        }.sorted { ($0.name,$0.uid) < ($1.name,$1.uid) }
    }

    static func defaultUID() -> String? {
        guard let id = HAL.value(UInt32(kAudioObjectSystemObject),kAudioHardwarePropertyDefaultOutputDevice,zero:UInt32(0)),
              id != kAudioObjectUnknown else { return nil }
        return HAL.uid(id)
    }

    static func authorize(_ device: MuseDevice, rate: Double, confirmed: Int) throws {
        guard [64,128,256,512].contains(confirmed), carriers.contains(rate),
              rate <= Double(confirmed)*44100/16, device.rates.contains(rate), !device.uid.isEmpty else {
            throw DoPError.unsafeRoute(L10n.text("dop.noCarrier"))
        }
    }

    // AVQueuePlayer exposes the requested UID, not necessarily the device rendering its audio.
    static func processOutputDevice() throws -> AudioHardwareDevice? {
        guard let process = try AudioHardwareSystem.shared.process(for: getpid()) else { return nil }
        let data = try process.propertyData(address: HAL.address(kAudioProcessPropertyDevices, kAudioObjectPropertyScopeOutput))
        guard !data.isEmpty else { return nil }
        guard data.count == MemoryLayout<AudioDeviceID>.size else { throw MuseError.message(L10n.text("status.chooseOutput")) }
        return AudioHardwareDevice(id: data.withUnsafeBytes { $0.loadUnaligned(as: AudioDeviceID.self) })
    }
}

enum HAL {
    static func address(_ selector: AudioObjectPropertySelector,
                        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector:selector, mScope:scope, mElement:kAudioObjectPropertyElementMain)
    }

    static func value<T>(_ obj: UInt32, _ selector: UInt32, scope: UInt32 = kAudioObjectPropertyScopeGlobal, zero: T) -> T? {
        var a = address(selector, scope), v = zero, n = UInt32(MemoryLayout<T>.size)
        let status = withUnsafeMutableBytes(of:&v) {
            AudioObjectGetPropertyData(obj,&a,0,nil,&n,$0.baseAddress!)
        }
        return status == noErr && n == MemoryLayout<T>.size ? v : nil
    }

    static func array<T>(_ obj: UInt32, _ selector: UInt32,
                         scope: UInt32 = kAudioObjectPropertyScopeGlobal, zero: T) -> [T] {
        var a = address(selector,scope), n: UInt32 = 0
        let stride = MemoryLayout<T>.stride
        guard AudioObjectGetPropertyDataSize(obj,&a,0,nil,&n) == noErr,
              n > 0, n <= 16*1024*1024, Int(n) % stride == 0 else { return [] }
        var v = Array(repeating:zero,count:Int(n)/stride)
        let status = v.withUnsafeMutableBytes { AudioObjectGetPropertyData(obj,&a,0,nil,&n,$0.baseAddress!) }
        guard status == noErr, Int(n) % stride == 0, Int(n)/stride <= v.count else { return [] }
        return Array(v.prefix(Int(n)/stride))
    }

    static func string(_ obj: UInt32, _ selector: UInt32) -> String? {
        var a = address(selector), ref: Unmanaged<CFString>?
        var n = UInt32(MemoryLayout.size(ofValue:ref))
        guard AudioObjectGetPropertyData(obj,&a,0,nil,&n,&ref) == noErr else { return nil }
        return ref?.takeRetainedValue() as String?
    }
    static func uid(_ id: UInt32) -> String? { string(id,kAudioDevicePropertyDeviceUID) }
    static func usb(_ id: UInt32) -> Bool {
        value(id,kAudioDevicePropertyTransportType,zero:UInt32(0)) == kAudioDeviceTransportTypeUSB
    }
    static func supportsPreferredPCMAccess(_ id: UInt32) -> Bool {
        usb(id) || builtInOutput(id) != nil
    }
    enum BuiltInOutput { case speaker, headphones }
    static func builtInOutput(_ id: UInt32) -> BuiltInOutput? {
        guard value(id, kAudioDevicePropertyTransportType, zero: UInt32(0)) == kAudioDeviceTransportTypeBuiltIn else { return nil }
        if let source = value(id, kAudioDevicePropertyDataSource, scope: kAudioObjectPropertyScopeOutput, zero: UInt32(0)) {
            switch source {
            case 0x6973706B: return .speaker // 'ispk'
            case 0x6864706E: return .headphones // 'hdpn'
            default: return nil
            }
        }
        let terminals = outputs(id).compactMap { value($0, kAudioStreamPropertyTerminalType, zero: UInt32(0)) }
        if terminals.contains(kAudioStreamTerminalTypeHeadphones) { return .headphones }
        return terminals.contains(kAudioStreamTerminalTypeSpeaker) ? .speaker : nil
    }
    static func alive(_ id: UInt32) -> Bool { value(id,kAudioDevicePropertyDeviceIsAlive,zero:UInt32(0)) == 1 }
    static func outputs(_ id: UInt32) -> [UInt32] {
        array(id,kAudioDevicePropertyStreams,scope:kAudioObjectPropertyScopeOutput,zero:UInt32(0))
    }
    static func formats(_ stream: UInt32, _ selector: UInt32) -> [AudioStreamRangedDescription] {
        array(stream,selector,zero:AudioStreamRangedDescription())
    }
    static func includes(_ range: AudioValueRange, _ rate: Double) -> Bool {
        range.mMinimum <= rate && rate <= range.mMaximum
    }
    static func candidate(_ ranged: AudioStreamRangedDescription, rate: Double) -> AudioStreamBasicDescription? {
        var f = ranged.mFormat
        guard includes(ranged.mSampleRateRange,rate), layout(f) != nil else { return nil }
        f.mSampleRate = rate
        return f
    }
    static func layout(_ f: AudioStreamBasicDescription) -> DoPLayout? {
        let flags = f.mFormatFlags
        let allowed = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsBigEndian |
                      kAudioFormatFlagIsPacked | kAudioFormatFlagIsAlignedHigh | kAudioFormatFlagIsNonMixable
        guard f.mFormatID == kAudioFormatLinearPCM, flags & ~allowed == 0,
              flags & kAudioFormatFlagIsSignedInteger != 0,
              f.mFramesPerPacket == 1, f.mChannelsPerFrame == 2,
              f.mBytesPerPacket == f.mBytesPerFrame
        else { return nil }
        if f.mBitsPerChannel == 32, f.mBytesPerFrame == 8, flags & kAudioFormatFlagIsPacked != 0 {
            // Genuine signed int32: DoP occupies bits 31...8; bits 7...0 must remain zero.
            return DoPLayout(bytes:4,high:true,bigEndian:flags & kAudioFormatFlagIsBigEndian != 0)
        }
        guard f.mBitsPerChannel == 24,
              f.mBytesPerFrame == 6 || (f.mBytesPerFrame == 8 && flags & kAudioFormatFlagIsPacked == 0)
        else { return nil }
        return DoPLayout(bytes:Int(f.mBytesPerFrame)/2,high:flags & kAudioFormatFlagIsAlignedHigh != 0,
                         bigEndian:flags & kAudioFormatFlagIsBigEndian != 0)
    }
    static func set<T>(_ obj: UInt32, _ selector: UInt32, _ newValue: T, scope: UInt32 = kAudioObjectPropertyScopeGlobal) throws {
        var a = address(selector, scope), v = newValue, writable: DarwinBoolean = false
        guard AudioObjectIsPropertySettable(obj,&a,&writable) == noErr, writable.boolValue else {
            throw DoPError.unsafeRoute(L10n.text("dop.notSettable", "\(selector)"))
        }
        let status = withUnsafeMutableBytes(of:&v) {
            AudioObjectSetPropertyData(obj,&a,0,nil,UInt32($0.count),$0.baseAddress!)
        }
        guard status == noErr else { throw DoPError.io(L10n.text("dop.setError", "\(selector)", "\(status)")) }
    }
}
