import AVFAudio
import AudioToolbox
import Foundation

/// Only decoded floating-point audio enters this graph. DoP never uses it.
@MainActor
final class PCMStream {
    let engine = AVAudioEngine()
    let node = AVAudioPlayerNode()
    private let process = Process()
    private var reader: Task<Void, Never>?
    private var active = true
    private var pending = 0
    private var eof = false
    private var onEnd: ((String?) -> Void)?
    private let startTime: Double
    private(set) var sampleRate: Double = 0
    var position: Double {
        guard let time = node.lastRenderTime, let pt = node.playerTime(forNodeTime: time),
              pt.sampleRate > 0 else { return startTime }
        return startTime + max(0, Double(pt.sampleTime) / pt.sampleRate)
    }

    static var decoder: URL? {
        Bundle.main.url(forAuxiliaryExecutable: "muse-decoder")
            ?? Bundle.main.url(forResource: "muse-decoder", withExtension: nil)
    }
    init(url: URL, device: MuseDevice, start: Double, volume: Double, onEnd: @escaping (String?) -> Void) throws {
        startTime = start
        self.onEnd = onEnd
        guard let executable = Self.decoder else { throw MuseError.message(L10n.text("decoder.missing")) }
        var target = AudioDeviceID(device.id)
        let output = engine.outputNode
        guard let unit = output.audioUnit else { throw MuseError.message(L10n.text("pcm.openFailed")) }
        let status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                          &target, UInt32(MemoryLayout.size(ofValue: target)))
        guard status == noErr else { throw MuseError.message(L10n.text("pcm.deviceFailed", "\(status)")) }
        sampleRate = output.outputFormat(forBus: 0).sampleRate
        guard (8_000...768_000).contains(sampleRate),
              let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2)
        else { throw MuseError.message(L10n.text("pcm.noRate")) }
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        node.volume = Float(volume)
        process.executableURL = executable
        // Output-side seek remains sample-accurate on inputs without a seek index.
        process.arguments = ["-nostdin", "-hide_banner", "-loglevel", "error", "-xerror",
                             "-i", url.path, "-ss", String(start), "-map", "0:a:0", "-vn",
                             "-ac", "2", "-ar", String(Int(sampleRate.rounded())), "-f", "f32le", "pipe:1"]
        let pipe = Pipe(), errors = Pipe()
        process.standardOutput = pipe
        process.standardError = errors
        let diagnostic = Task.detached { () -> String in
            let h = errors.fileHandleForReading
            var tail = Data()
            while let data = try? h.read(upToCount: 4096), !data.isEmpty {
                tail.append(data); tail = Data(tail.suffix(2048))
            }
            return String(decoding: tail, as: UTF8.self)
        }
        do {
            try engine.start()
            try process.run()
        } catch {
            engine.stop()
            try? errors.fileHandleForWriting.close()
            throw error
        }
        // Size by playback time, not pipe packet size, including at high DAC rates.
        let blockBytes = Int(sampleRate / 20) * 8
        let process = self.process
        let permits = AsyncStream<Void>.makeStream()
        for _ in 0..<12 { permits.continuation.yield(()) }
        reader = Task.detached(priority: .userInitiated) { [weak self] in
            let input = pipe.fileHandleForReading
            var available = permits.stream.makeAsyncIterator()
            defer { permits.continuation.finish(); try? input.close() }
            var leftover = Data()
            do {
                var atEnd = false
                while !Task.isCancelled && !atEnd {
                    while leftover.count < blockBytes && !Task.isCancelled {
                        guard let chunk = try input.read(upToCount: blockBytes - leftover.count), !chunk.isEmpty else {
                            atEnd = true; break
                        }
                        leftover.append(chunk)
                    }
                    let frames = leftover.count / 8
                    guard frames > 0 else { continue }
                    guard await available.next() != nil, !Task.isCancelled,
                          let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(frames)),
                          let planes = buffer.floatChannelData else { return }
                    buffer.frameLength = UInt32(frames)
                    leftover.withUnsafeBytes { bytes in
                        for i in 0..<frames {
                            planes[0][i] = bytes.loadUnaligned(fromByteOffset: i * 8, as: Float.self)
                            planes[1][i] = bytes.loadUnaligned(fromByteOffset: i * 8 + 4, as: Float.self)
                        }
                    }
                    leftover = Data(leftover.dropFirst(frames * 8))
                    await self?.schedule(buffer, permit: permits.continuation)
                }
                guard !Task.isCancelled else { return }
                process.waitUntilExit()
                let message = await diagnostic.value
                if process.terminationStatus != 0 || !leftover.isEmpty {
                    throw MuseError.message(L10n.text("decoder.failed", "\(message.isEmpty ? L10n.text("decoder.incomplete") : message)"))
                }
                await self?.drained()
            } catch {
                if !Task.isCancelled { await self?.end(error.localizedDescription) }
            }
        }
    }
    private func schedule(_ buffer: AVAudioPCMBuffer, permit: AsyncStream<Void>.Continuation) {
        guard active else { return }
        pending += 1
        node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            permit.yield(())
            Task { @MainActor in
                guard let self, self.active else { return }
                self.pending -= 1
                if self.pending == 0 && self.eof { self.end(nil) }
            }
        }
        if pending >= 6 && !node.isPlaying { node.play() }
    }
    private func drained() {
        eof = true
        if pending == 0 { end(nil) }
        else if active && !node.isPlaying { node.play() }
    }
    private func end(_ error: String?) { guard active else { return }; onEnd?(error) }
    func stop() {
        active = false; onEnd = nil
        reader?.cancel()
        if process.isRunning { process.terminate() }
        node.stop(); engine.stop()
    }
}
