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

/// Device-bound file playback; the caller owns any exclusive lease.
@MainActor final class ExclusiveFilePlayer {
    let engine = AVAudioEngine(), node = AVAudioPlayerNode()
    let file: AVAudioFile
    private(set) var offset: Double
    private let ended: @MainActor () -> Void
    private var scheduleID = UUID()
    var duration: Double { Double(file.length) / file.processingFormat.sampleRate }
    private var renderStart = ExclusiveRenderStart()
    func startTimedOut(at position: Double) -> Bool { renderStart.timedOut(position: position) }
    var position: Double {
        guard let render = node.lastRenderTime, let time = node.playerTime(forNodeTime: render),
              time.sampleRate > 0 else { return offset }
        return offset + max(0, Double(time.sampleTime) / time.sampleRate)
    }
    init(url: URL, device: MuseDevice, start: Double, volume: Double, ended: @escaping @MainActor () -> Void) throws {
        file = try AVAudioFile(forReading: url); offset = start; self.ended = ended
        var id = device.id
        try engine.outputNode.withAudioUnit { unit in
            guard let unit,
                  AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                       &id, UInt32(MemoryLayout.size(ofValue: id))) == noErr else {
                throw MuseError.message(L10n.text("exclusive.openFailed"))
            }
        }
        engine.attach(node)
        try engine.connectNode(node, to: engine.mainMixerNode, format: file.processingFormat)
        node.volume = Float(volume)
        try schedule(start)
        do { try engine.start(); try node.playAudio() }
        catch { node.stop(); engine.stop(); throw error }
    }

    func pauseForSeek() {
        scheduleID = UUID()
        node.pause()
    }

    func seek(_ start: Double) throws {
        scheduleID = UUID()
        node.stop()
        try schedule(start)
        try node.playAudio()
    }

    private func schedule(_ start: Double) throws {
        let frame = min(file.length, AVAudioFramePosition(start * file.processingFormat.sampleRate))
        offset = Double(frame) / file.processingFormat.sampleRate
        let token = scheduleID
        let done: @Sendable (AVAudioPlayerNodeCompletionCallbackType) -> Void = { [weak self] _ in
            Task { @MainActor in
                guard let self, self.scheduleID == token else { return }
                self.ended()
            }
        }
        if frame == 0 {
            node.scheduleFile(file, at: nil, completionCallbackType: .dataPlayedBack, completionHandler: done)
        } else if let remaining = AVAudioFrameCount(exactly: file.length - frame), remaining > 0 {
            node.scheduleSegment(file, startingFrame: frame, frameCount: remaining, at: nil,
                                 completionCallbackType: .dataPlayedBack, completionHandler: done)
        } else { throw MuseError.message(L10n.text("exclusive.seekFailed")) }
        renderStart = ExclusiveRenderStart()
    }
    func stop() { scheduleID = UUID(); node.stop(); engine.stop() }
}
