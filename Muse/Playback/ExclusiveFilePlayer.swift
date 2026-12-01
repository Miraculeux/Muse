import AVFAudio
import AudioToolbox

struct ExclusiveRenderStart {
    private let deadline: ContinuousClock.Instant
    private var first: Double?
    private var confirmed = false

    init(now: ContinuousClock.Instant = .now) { deadline = now.advanced(by: .seconds(2)) }

    mutating func timedOut(position: Double, now: ContinuousClock.Instant = .now) -> Bool {
        if let first, position > first { confirmed = true }
        if first == nil { first = position }
        return !confirmed && now >= deadline
    }
}

/// Render in the process owning HogMode rather than relying on a media service.
@MainActor final class ExclusiveFilePlayer {
    let engine = AVAudioEngine(), node = AVAudioPlayerNode()
    let file: AVAudioFile
    let offset: Double
    private var renderStart = ExclusiveRenderStart()
    func startTimedOut(at position: Double) -> Bool { renderStart.timedOut(position: position) }
    var position: Double {
        guard let render = node.lastRenderTime, let time = node.playerTime(forNodeTime: render),
              time.sampleRate > 0 else { return offset }
        return offset + max(0, Double(time.sampleTime) / time.sampleRate)
    }
    init(url: URL, device: MuseDevice, start: Double, volume: Double, ended: @escaping @MainActor () -> Void) throws {
        file = try AVAudioFile(forReading: url); offset = start
        var id = device.id
        guard let unit = engine.outputNode.audioUnit,
              AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                   &id, UInt32(MemoryLayout.size(ofValue: id))) == noErr else {
            throw MuseError.message(L10n.text("exclusive.openFailed"))
        }
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: file.processingFormat)
        let frame = min(file.length, AVAudioFramePosition(start * file.processingFormat.sampleRate))
        let done: AVAudioPlayerNodeCompletionHandler = { _ in Task { @MainActor in ended() } }
        if frame == 0 {
            node.scheduleFile(file, at: nil, completionCallbackType: .dataPlayedBack, completionHandler: done)
        } else if let remaining = AVAudioFrameCount(exactly: file.length - frame), remaining > 0 {
            node.scheduleSegment(file, startingFrame: frame, frameCount: remaining, at: nil,
                                 completionCallbackType: .dataPlayedBack, completionHandler: done)
        } else { throw MuseError.message(L10n.text("exclusive.seekFailed")) }
        node.volume = Float(volume)
        try engine.start(); node.play()
        renderStart = ExclusiveRenderStart()
    }
    func stop() { node.stop(); engine.stop() }
}
