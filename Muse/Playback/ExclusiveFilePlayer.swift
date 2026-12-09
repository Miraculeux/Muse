import AVFAudio
import AudioToolbox
import Accelerate

/// Keep scheduleFile's fast path for unity gain. Tagged files share the same node timeline,
/// but scale bounded, decoded buffers before scheduling, not after a delayed end notification.
private final class GainScheduler: @unchecked Sendable {
    typealias Completion = @Sendable (AVAudioPlayerNodeCompletionCallbackType) -> Void
    private struct Job {
        let file: AVAudioFile, gain: Float, done: Completion
        var frame: AVAudioFramePosition
    }
    private let queue = DispatchQueue(label: "Muse.PCM.gain", qos: .userInitiated)
    private let node: AVAudioPlayerNode
    private var jobs: [Job] = []
    private var inFlight = 0, revision = 0
    private let errorLock = NSLock()
    private var failure: (file: AVAudioFile, error: Error)?
    init(_ node: AVAudioPlayerNode) { self.node = node }
    func error(for file: AVAudioFile) -> Error? {
        errorLock.withLock { failure?.file === file ? failure?.error : nil }
    }
    func reset() {
        queue.sync { revision &+= 1; jobs.removeAll(); inFlight = 0; errorLock.withLock { failure = nil } }
    }
    func schedule(_ file: AVAudioFile, frame: AVAudioFramePosition, gain: Float, done: @escaping Completion) throws {
        try queue.sync {
            if let failure { throw failure.error }
            jobs.append(Job(file: file, gain: gain, done: done, frame: frame))
            do { try fill() } catch {
                if jobs.first?.file === file, jobs.first?.frame == frame {
                    jobs.removeFirst()
                    throw error
                }
                recordFailure(error)
            }
        }
    }
    private func recordFailure(_ error: Error) {
        if let file = jobs.first?.file { errorLock.withLock { failure = (file, error) } }
        jobs.removeAll()
    }
    private func fill() throws {
        while let job = jobs.first {
            let remaining = job.file.length - job.frame
            guard remaining > 0 else { throw MuseError.message(L10n.text("exclusive.seekFailed")) }
            if job.gain == 1 {
                if job.frame == 0 {
                    node.scheduleFile(job.file, at: nil, completionCallbackType: .dataPlayedBack, completionHandler: job.done)
                } else if let n = AVAudioFrameCount(exactly: remaining) {
                    node.scheduleSegment(job.file, startingFrame: job.frame, frameCount: n, at: nil,
                                         completionCallbackType: .dataPlayedBack, completionHandler: job.done)
                } else { throw MuseError.message(L10n.text("exclusive.seekFailed")) }
                jobs.removeFirst()
                continue
            }
            guard inFlight < 4 else { return }
            let count = AVAudioFrameCount(min(16_384, remaining))
            guard let buffer = AVAudioPCMBuffer(pcmFormat: job.file.processingFormat, frameCapacity: count),
                  let planes = buffer.floatChannelData else { throw MuseError.message(L10n.text("pcm.openFailed")) }
            if job.file.framePosition != job.frame { job.file.framePosition = job.frame }
            try job.file.read(into: buffer, frameCount: count)
            guard buffer.frameLength > 0 else { throw MuseError.message(L10n.text("decoder.incomplete")) }
            var scale = job.gain
            for c in 0..<Int(buffer.format.channelCount) {
                vDSP_vsmul(planes[c], 1, &scale, planes[c], 1, vDSP_Length(buffer.frameLength))
            }
            let last = Int64(buffer.frameLength) == remaining, token = revision
            if last { jobs.removeFirst() } else { jobs[0].frame += Int64(buffer.frameLength) }
            if !last { inFlight += 1 }
            node.scheduleBuffer(buffer, completionCallbackType: last ? .dataPlayedBack : .dataConsumed) { [weak self] type in
                if last { job.done(type) }
                else { self?.refill(token) }
            }
        }
    }
    private func refill(_ token: Int) {
        queue.async { [weak self] in
            guard let self, token == self.revision, self.failure == nil else { return }
            self.inFlight -= 1
            do { try self.fill() } catch { self.recordFailure(error) }
        }
    }
}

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
    let engine: AVAudioEngine
    private var speakerOutput: AUAudioUnit?
    let node = AVAudioPlayerNode()
    private let outputGain: PCMOutputGain
    func setEQ(_ value: HeadphoneEQ?) { outputGain.setEQ(value) }
    func setVolume(_ volume: Double) { outputGain.set(volume: volume, gain: 1) }
    private lazy var scheduler = GainScheduler(node)
    // A corrupt lookahead must not interrupt the track still being rendered.
    var failure: Error? { scheduler.error(for: file) }
    private var gain: Float
    private var pendingGains: [Float] = []
    private var file: AVAudioFile
    private var pending: [AVAudioFile] = []
    var queuedURLs: [URL] { pending.map(\.url) }
    func gainsMatch(current: Float, queued: [Float]) -> Bool { gain == current && pendingGains == queued }
    var needsLookahead: Bool {
        pending.reduce(0.0) { $0 + Double($1.length) / $1.processingFormat.sampleRate } < 1
    }
    private var timelineOrigin: AVAudioFramePosition = 0
    private let ended: @MainActor (URL?) -> Void
    private var scheduleID = UUID()
    private var segment = 0
    private var completions = Set<Int>()
    var duration: Double { Double(file.length) / file.processingFormat.sampleRate }
    var frameCount: AVAudioFramePosition { file.length }
    private var renderStart = ExclusiveRenderStart()
    func startTimedOut(at position: Double) -> Bool { renderStart.timedOut(position: position) }
    var currentFrame: AVAudioFramePosition {
        guard let render = node.lastRenderTime, render.isSampleTimeValid || render.isHostTimeValid,
              let time = node.playerTime(forNodeTime: render),
              time.sampleRate > 0 else { return max(0, -timelineOrigin) }
        let frame = time.sampleRate == file.processingFormat.sampleRate ? time.sampleTime :
            AVAudioFramePosition((Double(time.sampleTime) * file.processingFormat.sampleRate / time.sampleRate).rounded())
        return min(file.length, max(0, frame - timelineOrigin))
    }
    var position: Double { Double(currentFrame) / file.processingFormat.sampleRate }
    static func isLocalCandidate(_ url: URL) -> Bool {
        url.isFileURL && ["flac", "wav", "wave", "aif", "aiff", "aifc", "caf"].contains(url.pathExtension.lowercased())
    }
    private static func supportsContinuation(_ file: AVAudioFile) -> Bool {
        let id = file.fileFormat.streamDescription.pointee.mFormatID
        return file.length > 0 && (id == kAudioFormatLinearPCM || id == kAudioFormatFLAC)
    }
    convenience init(url: URL, device: MuseDevice, start: Double, volume: Double, gain: Float = 1,
                     directSpeaker: Bool = false, ended: @escaping @MainActor (URL?) -> Void) throws {
        let engine = AVAudioEngine()
        if directSpeaker {
            // Hogging the built-in speaker can remove the system default. Drive the graph
            // from the selected HAL device instead of AVAudioEngine's default-device aggregate.
            let description = AudioComponentDescription(componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_HALOutput,
                                                        componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
            let output = try AUAudioUnit(componentDescription: description)
            try output.setDeviceID(device.id)
            guard let format = AVAudioFormat(standardFormatWithSampleRate: output.outputBusses[0].format.sampleRate, channels: 2) else {
                throw MuseError.message(L10n.text("exclusive.openFailed"))
            }
            try output.inputBusses[0].setFormat(format)
            try engine.enableManualRenderingMode(.realtime, format: format, maximumFrameCount: output.maximumFramesToRender)
            try self.init(url: url, engine: engine, start: start, volume: volume, gain: gain, ended: ended)
            output.outputProvider = Self.speakerProvider(engine.manualRenderingBlock)
            try output.allocateRenderResources()
            speakerOutput = output
            return
        }
        var id = device.id
        try engine.outputNode.withAudioUnit { unit in
            guard let unit,
                  AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                       &id, UInt32(MemoryLayout.size(ofValue: id))) == noErr else {
                throw MuseError.message(L10n.text("exclusive.openFailed"))
            }
        }
        try self.init(url: url, engine: engine, start: start, volume: volume, gain: gain, ended: ended)
    }

    init(url: URL, engine: AVAudioEngine, start: Double, volume: Double, gain: Float = 1, ended: @escaping @MainActor (URL?) -> Void) throws {
        self.gain = gain
        file = try AVAudioFile(forReading: url); self.engine = engine; self.ended = ended
        engine.attach(node)
        outputGain = try PCMOutputGain(engine: engine, node: node, format: file.processingFormat)
        setVolume(volume)
        try schedule(frame(at: start))
    }
    private nonisolated static func speakerProvider(_ render: @escaping AVAudioEngineManualRenderingBlock) -> AURenderPullInputBlock {
        { _, _, frames, _, buffers in
            var error: OSStatus = noErr
            switch render(frames, buffers, &error) {
            case .success: return noErr
            case .cannotDoInCurrentContext: return kAudioUnitErr_CannotDoInCurrentContext
            default: return error == noErr ? kAudioUnitErr_FailedInitialization : error
            }
        }
    }

    func play() throws {
        do { try engine.start(); try node.playAudio(); try speakerOutput?.startHardware(); renderStart = ExclusiveRenderStart() }
        catch { node.stop(); engine.stop(); throw error }
    }

    func pauseForSeek() {
        scheduleID = UUID()
        node.pause()
    }

    func seek(_ start: Double, gain: Float? = nil) throws {
        try reschedule(frame: frame(at: start), gain: gain)
    }

    func reschedule(frame: AVAudioFramePosition, gain: Float? = nil) throws {
        scheduleID = UUID()
        scheduler.reset()
        if let gain { self.gain = gain }
        node.stop()
        outputGain.resetEQ()
        pending.removeAll(); pendingGains.removeAll(); completions.removeAll(); segment = 0
        try schedule(frame)
    }

    // at:nil appends to the node's sample timeline, not to a wall-clock timer.
    @discardableResult func append(_ url: URL, gain: Float = 1) -> Bool {
        guard Self.isLocalCandidate(url), Self.supportsContinuation(file),
              let next = try? AVAudioFile(forReading: url), Self.supportsContinuation(next),
              next.processingFormat == file.processingFormat,
              next.processingFormat.channelCount <= 2 || next.processingFormat.channelLayout != nil else { return false }
        do { try scheduler.schedule(next, frame: 0, gain: gain, done: completion(for: segment + pending.count + 1)) }
        catch { return false }
        pending.append(next); pendingGains.append(gain)
        return true
    }

    private func completion(for index: Int) -> @Sendable (AVAudioPlayerNodeCompletionCallbackType) -> Void {
        let token = scheduleID
        return { [weak self] _ in
            Task { @MainActor in
                guard let self, self.scheduleID == token else { return }
                self.completions.insert(index)
                while self.scheduleID == token, self.completions.remove(self.segment) != nil {
                    self.segment += 1
                    let next = self.pending.isEmpty ? nil : self.pending.removeFirst()
                    if let next {
                        self.timelineOrigin += self.file.length
                        self.file = next
                        self.gain = self.pendingGains.removeFirst()
                        self.renderStart = ExclusiveRenderStart()
                    }
                    self.ended(next?.url)
                }
            }
        }
    }
    private func frame(at seconds: Double) -> AVAudioFramePosition {
        guard seconds.isFinite, seconds > 0 else { return 0 }
        guard seconds < duration else { return file.length }
        return min(file.length - 1, AVAudioFramePosition((seconds * file.processingFormat.sampleRate).rounded()))
    }
    private func schedule(_ frame: AVAudioFramePosition) throws {
        timelineOrigin = -frame
        let done = completion(for: segment)
        try scheduler.schedule(file, frame: frame, gain: gain, done: done)
        renderStart = ExclusiveRenderStart()
    }
    func stop() {
        speakerOutput?.stopHardware()
        speakerOutput?.deallocateRenderResources()
        speakerOutput = nil
        scheduleID = UUID(); scheduler.reset(); node.stop(); engine.stop()
    }
}
