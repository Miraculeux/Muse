import Foundation
import CoreAudio
import os

enum ExclusiveAudioControl {
    static let queue = DispatchQueue(label: "Muse.DoP.control", qos: .userInitiated)

    static func run<Value>(_ body: @escaping () throws -> Value) async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try body() }) }
        }
    }

    static func prepare<Value>(_ body: @escaping () throws -> Value) async throws -> Value {
        try Task.checkCancellation()
        let result = try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try body() })
            }
        }
        try Task.checkCancellation()
        return result
    }

    static func drain() async {
        await withCheckedContinuation { continuation in queue.async { continuation.resume() } }
    }
}

/// One shot. Pause/seek by stopping, then creating a fresh session with the desired start time.
/// `confirmedMultiplier` is the user's per-UID DAC ceiling, not a rate to try on a device.
final class ExclusiveIntegerSession: @unchecked Sendable {
    private let driver: ExclusiveIntegerDriver
    var position: Double { driver.position }
    var finished: Bool { driver.finished }
    var failure: String? { driver.failure }
    var networkUnderrun: Bool { driver.networkUnderrun }
    var sampleRate: Double { driver.sampleRate }

    init(url: URL, device: MuseDevice, confirmedMultiplier: Int, start: Double) async throws {
        driver = try await ExclusiveAudioControl.prepare {
            try ExclusiveIntegerDriver(url: url, device: device, confirmedMultiplier: confirmedMultiplier, start: start)
        }
    }

    init(flac: URL, device: MuseDevice, start: Double) async throws {
        driver = try await ExclusiveAudioControl.prepare {
            guard HAL.usb(device.id) else { throw MuseError.message(L10n.text("integer.usb")) }
            return try ExclusiveIntegerDriver(flac: flac, device: device, start: start)
        }
    }

    init(networkDSD: NetworkDSDSource, device: MuseDevice, confirmedMultiplier: Int) throws {
        driver = try ExclusiveIntegerDriver(networkDSD: networkDSD, device: device, confirmedMultiplier: confirmedMultiplier)
    }

    func start() async throws {
        try await withTaskCancellationHandler {
            do {
                try Task.checkCancellation()
                try await ExclusiveAudioControl.run { [driver] in try driver.start() }
                try Task.checkCancellation()
            } catch {
                stop()
                await ExclusiveAudioControl.drain()
                throw error
            }
        } onCancel: { stop() }
    }

    func stop() {
        driver.interrupt()
        ExclusiveAudioControl.queue.async { [driver] in driver.stop() }
    }

    deinit {
        driver.interrupt()
        ExclusiveAudioControl.queue.async { [driver] in driver.stop() }
    }

    static func pcmError(_ error: Error) -> String { ExclusiveIntegerDriver.pcmError(error) }
}

// Mutable device state belongs to the control queue; only status/interrupt cross threads.
private final class ExclusiveIntegerDriver {
    private static let notifications = DispatchQueue(label:"Muse.DoP.route-events",qos:.userInteractive)
    private let device: MuseDevice
    private let confirmed: Int?
    private let source: any IntegerStreamSource
    private let origin: UInt64
    private var stream: UInt32 = 0
    private var hogged = false, used = false, configured = false
    private struct Status {
        var ring: DoPBuffer?
        var ended = false
        var error: String?
        var interrupted = false
    }
    private let playbackStatus = OSAllocatedUnfairLock(initialState: Status())
    private var ended: Bool {
        get { playbackStatus.withLock { $0.ended } }
        set { playbackStatus.withLock { $0.ended = newValue } }
    }
    private var errorText: String? {
        get { playbackStatus.withLock { $0.error } }
        set { playbackStatus.withLock { $0.error = newValue } }
    }
    private var oldRate: Double?, oldPhysical: AudioStreamBasicDescription?, oldVirtual: AudioStreamBasicDescription?
    private var proc: AudioDeviceIOProcID?
    private var ring: DoPBuffer?
    private var readAhead: LocalAudioReadAhead?
    private var clock: DispatchSourceTimer?
    private var listeners: [(UInt32,AudioObjectPropertyAddress,AudioObjectPropertyListenerBlock)] = []
    private var id: UInt32 { device.id }
    private var rate: Double { source.carrier }
    var sampleRate: Double { rate }
    static func pcmError(_ error: Error) -> String {
        switch error {
        case DoPError.unsafeRoute(let reason), DoPError.io(let reason): return reason
        default: return error.localizedDescription
        }
    }
    private var nextCheck: UInt64 = 0
    private var lastProgress: Int64 = -1
    private var lastProgressTime: UInt64 = 0
    private var changeDeadline: UInt64 = 0
    private var restoring = false

    init(url: URL, device: MuseDevice, confirmedMultiplier: Int, start: Double) throws {
        source = try DSDSource(url:url)
        origin = try source.seekFrame(start)
        self.device = device
        confirmed = confirmedMultiplier
        try AudioOutputs.authorize(device,rate:source.carrier,confirmed:confirmedMultiplier)
    }

    init(flac: URL, device: MuseDevice, start: Double) throws {
        let pcm = try IntegerPCMSource(url: flac)
        source = pcm
        origin = try pcm.seekFrame(start)
        self.device = device
        confirmed = nil
    }

    init(networkDSD: NetworkDSDSource, device: MuseDevice, confirmedMultiplier: Int) throws {
        source = networkDSD
        origin = 0
        self.device = device
        confirmed = confirmedMultiplier
        try AudioOutputs.authorize(device, rate: source.carrier, confirmed: confirmedMultiplier)
    }

    func interrupt() {
        playbackStatus.withLock {
            $0.interrupted = true
            $0.ring?.invalidate(4)
        }
    }
    private func checkInterrupted() throws {
        if playbackStatus.withLock({ $0.interrupted }) { throw CancellationError() }
    }
    var position: Double {
        let buffer = playbackStatus.withLock { $0.ring }
        return min(source.duration, Double(origin + UInt64(buffer?.consumed ?? 0))/rate)
    }
    var finished: Bool { ended }
    var failure: String? { errorText }
    var networkUnderrun: Bool {
        source is NetworkDSDSource && playbackStatus.withLock { $0.ring?.fault == 2 }
    }

    private var sameDevice: Bool { HAL.uid(id) == device.uid && HAL.alive(id) && HAL.usb(id) }
    private var owns: Bool { sameDevice && HAL.value(id,kAudioDevicePropertyHogMode,zero:pid_t(-1)) == getpid() }
    private func format(_ property: UInt32) -> AudioStreamBasicDescription? {
        HAL.value(stream,property,zero:AudioStreamBasicDescription())
    }
    private func nominal() -> Double? { HAL.value(id,kAudioDevicePropertyNominalSampleRate,zero:0.0) }
    private func identical(_ a: AudioStreamBasicDescription?, _ b: AudioStreamBasicDescription) -> Bool {
        guard let a else { return false }
        return a.mSampleRate == b.mSampleRate && a.mFormatID == b.mFormatID && a.mFormatFlags == b.mFormatFlags &&
            a.mBytesPerPacket == b.mBytesPerPacket && a.mFramesPerPacket == b.mFramesPerPacket &&
            a.mBytesPerFrame == b.mBytesPerFrame && a.mChannelsPerFrame == b.mChannelsPerFrame && a.mBitsPerChannel == b.mBitsPerChannel
    }
    private func waitFor(_ condition: () -> Bool) throws {
        while DispatchTime.now().uptimeNanoseconds < changeDeadline {
            if !restoring { try checkInterrupted() }
            guard owns, HAL.outputs(id) == [stream] else { throw DoPError.unsafeRoute(L10n.text("dop.lostDevice")) }
            if condition() { return }
            Thread.sleep(forTimeInterval:0.01)
        }
        throw DoPError.unsafeRoute(L10n.text("dop.noAck"))
    }
    private func setFormat(_ property: UInt32, _ target: AudioStreamBasicDescription) throws {
        try waitFor { true }
        if !identical(format(property),target) {
            try HAL.set(stream,property,target)
            try waitFor { identical(format(property),target) }
        }
    }
    private func setRate(_ target: Double) throws {
        try waitFor { true }
        if nominal() != target {
            try HAL.set(id,kAudioDevicePropertyNominalSampleRate,target)
            try waitFor { nominal() == target }
        }
    }
    private func verified(_ r: DoPBuffer) -> Bool {
        guard owns, HAL.outputs(id) == [stream], nominal() == rate,
              let p = format(kAudioStreamPropertyPhysicalFormat), let v = format(kAudioStreamPropertyVirtualFormat)
        else { return false }
        return p.mSampleRate == rate && HAL.layout(p) == r.layout && compatible(v,p)
    }
    private func compatible(_ v: AudioStreamBasicDescription, _ p: AudioStreamBasicDescription) -> Bool {
        var client = v
        let flag = kAudioFormatFlagIsNonMixable
        client.mFormatFlags = v.mFormatFlags & ~flag | p.mFormatFlags & flag
        return identical(client,p)
    }

    func start() throws {
        try checkInterrupted()
        guard !used else { throw DoPError.unsafeRoute(L10n.text("dop.reused")) }
        used = true
        if origin == source.frames { ended = true; return }
        do { try open() }
        catch is CancellationError { close(); throw CancellationError() }
        catch { errorText = error.localizedDescription; close(); throw error }
    }

    private func open() throws {
        guard let live = AudioOutputs.list().first(where:{ $0.id == id && $0.uid == device.uid }), sameDevice else {
            throw DoPError.unsafeRoute(L10n.text("dop.unplug"))
        }
        if let confirmed { try AudioOutputs.authorize(live,rate:rate,confirmed:confirmed) }
        let streams = HAL.outputs(id)
        guard streams.count == 1, HAL.value(id,kAudioDevicePropertyHogMode,zero:pid_t(-1)) == -1 else {
            throw DoPError.unsafeRoute(L10n.text("dop.busy"))
        }
        try checkInterrupted()
        stream = streams[0]
        try HAL.set(id,kAudioDevicePropertyHogMode,getpid())
        hogged = true
        guard owns, let previousRate = nominal(), let physical = format(kAudioStreamPropertyPhysicalFormat),
              let virtual = format(kAudioStreamPropertyVirtualFormat) else { throw DoPError.unsafeRoute(L10n.text("dop.noSnapshot")) }
        oldRate = previousRate; oldPhysical = physical; oldVirtual = virtual
        let candidates = HAL.formats(stream,kAudioStreamPropertyAvailablePhysicalFormats).compactMap { HAL.candidate($0,rate:rate) }
        let virtuals = HAL.formats(stream,kAudioStreamPropertyAvailableVirtualFormats).compactMap { HAL.candidate($0,rate:rate) }
        let matching = candidates.filter { p in compatible(virtual,p) || virtuals.contains { compatible($0,p) } }
        // Some drivers expose the matching virtual format only after switching physical format.
        // Pick a single advertised candidate, never start IO to test alternative configurations.
        let choices = matching.isEmpty ? candidates : matching
        guard let target = choices.first(where:{ identical(physical,$0) }) ??
                choices.first(where:{ $0.mFormatFlags & kAudioFormatFlagIsNonMixable != 0 }) ?? choices.first,
              let layout = HAL.layout(target) else { throw DoPError.unsafeRoute(L10n.text("dop.noInt")) }
        configured = true
        changeDeadline = DispatchTime.now().uptimeNanoseconds + 1_000_000_000
        try setRate(rate)
        try setFormat(kAudioStreamPropertyPhysicalFormat,target)
        if let f = format(kAudioStreamPropertyVirtualFormat), compatible(f,target) {
            // Already byte-identical; don't negotiate a converter.
        } else {
            let virtuals = HAL.formats(stream,kAudioStreamPropertyAvailableVirtualFormats).compactMap { HAL.candidate($0,rate:rate) }
            guard let v = virtuals.first(where:{ compatible($0,target) }) else {
                throw DoPError.unsafeRoute(L10n.text("dop.conversion"))
            }
            try setFormat(kAudioStreamPropertyVirtualFormat,v)
        }
        let r = DoPBuffer(layout:layout,total:source.frames-origin,capacity:max(1,Int(rate/4)), dsd: confirmed != nil)
        ring = r
        playbackStatus.withLock {
            $0.ring = r
            if $0.interrupted { r.invalidate(4) }
        }
        try fill(r)
        try checkInterrupted()
        // The block owns the buffer, never the session. A late notification/callback after
        // disconnection cannot dereference a released client refCon or follow the default route.
        guard AudioDeviceCreateIOProcIDWithBlock(&proc,id,nil,{ _,_,_,out,_ in r.render(out) }) == noErr,
              let proc else { throw DoPError.io(L10n.text("dop.noProc")) }
        for (obj,selector,scope) in [
            (id,kAudioDevicePropertyDeviceIsAlive,kAudioObjectPropertyScopeGlobal),
            (id,kAudioDevicePropertyHogMode,kAudioObjectPropertyScopeGlobal),
            (id,kAudioDevicePropertyNominalSampleRate,kAudioObjectPropertyScopeGlobal),
            (id,kAudioDevicePropertyStreams,kAudioObjectPropertyScopeOutput),
            (stream,kAudioStreamPropertyPhysicalFormat,kAudioObjectPropertyScopeGlobal),
            (stream,kAudioStreamPropertyVirtualFormat,kAudioObjectPropertyScopeGlobal)
        ] {
            var a = HAL.address(selector,scope)
            let listener: AudioObjectPropertyListenerBlock = { _,_ in r.invalidate(3) }
            guard AudioObjectAddPropertyListenerBlock(obj,&a,Self.notifications,listener) == noErr else {
                throw DoPError.unsafeRoute(L10n.text("dop.monitor"))
            }
            listeners.append((obj,a,listener))
        }
        guard verified(r), r.fault == 0 else { throw DoPError.unsafeRoute(L10n.text("dop.changed")) }
        try checkInterrupted()
        let status = AudioDeviceStart(id,proc)
        guard status == noErr else { throw DoPError.io(L10n.text("dop.startError", "\(status)")) }
        try checkInterrupted()
        if !(source is NetworkDSDSource), r.produced < r.total {
            readAhead = LocalAudioReadAhead(source: source, from: origin + UInt64(r.produced), origin: origin, layout: layout)
        }
        let t = DispatchSource.makeTimerSource(queue: ExclusiveAudioControl.queue)
        t.schedule(deadline:.now(),repeating:.milliseconds(8),leeway:.milliseconds(1))
        t.setEventHandler { [weak self] in self?.pump() }
        clock = t; t.resume()
    }
    private func fill(_ r: DoPBuffer) throws {
        // Snapshot free space: a slow producer cannot loop forever chasing the IOProc.
        var space = r.capacity - Int(r.produced-r.consumed)
        while space > 0 && r.produced < r.total && r.fault == 0 {
            try checkInterrupted()
            let frame = origin + UInt64(r.produced)
            let packet = try readAhead?.packet(frame: frame, origin: origin, limit: space, layout: r.layout)
                ?? source.packet(frame: frame, origin: origin, limit: space, layout: r.layout)
            if packet.isEmpty && (readAhead != nil || source is NetworkDSDSource) { break }
            guard !packet.isEmpty else { throw DoPError.io(L10n.text("dop.unexpectedEOF")) }
            r.append(packet)
            space -= packet.count/(2*r.layout.bytes)
        }
    }
    private func pump() {
        guard let r = ring, clock != nil else { return }
        if playbackStatus.withLock({ $0.interrupted }) { close(); return }
        do {
            switch r.fault {
            case 0: break
            case 2: throw DoPError.io(L10n.text("dop.underrun"))
            default: throw DoPError.unsafeRoute(L10n.text("dop.disconnected"))
            }
            let now = DispatchTime.now().uptimeNanoseconds
            if now >= nextCheck {
                guard verified(r) else { throw DoPError.unsafeRoute(L10n.text("dop.lost")) }
                nextCheck = now + 250_000_000
            }
            if r.drained { ended = true; close(); return }
            if lastProgress != r.consumed { lastProgress = r.consumed; lastProgressTime = now }
            if now - lastProgressTime > 2_000_000_000 { throw DoPError.io(L10n.text("dop.stalled")) }
            try fill(r)
        } catch { errorText = confirmed == nil ? Self.pcmError(error) : error.localizedDescription; close() }
    }
    func stop() { used = true; close() }

    private func close() {
        restoring = true
        defer { restoring = false }
        readAhead?.stop(); readAhead = nil
        clock?.cancel(); clock = nil
        ring?.invalidate(4)
        if let proc {
            _ = AudioDeviceStop(id,proc)
            _ = AudioDeviceDestroyIOProcID(id,proc)
            self.proc = nil
        }
        for (obj,address,block) in listeners {
            var a = address
            _ = AudioObjectRemovePropertyListenerBlock(obj,&a,Self.notifications,block)
        }
        listeners.removeAll()
        if hogged && owns {
            if configured && HAL.outputs(id) == [stream] {
                changeDeadline = DispatchTime.now().uptimeNanoseconds + 1_000_000_000
                if let oldRate { try? setRate(oldRate) }
                if let oldPhysical { try? setFormat(kAudioStreamPropertyPhysicalFormat,oldPhysical) }
                if let oldVirtual { try? setFormat(kAudioStreamPropertyVirtualFormat,oldVirtual) }
            }
            // HogMode is a toggle. Never release on a reused ID or if no longer the owner.
            if owns { try? HAL.set(id,kAudioDevicePropertyHogMode,pid_t(-1)) }
        }
        hogged = false; configured = false
    }
}
