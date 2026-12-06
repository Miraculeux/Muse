import AVFAudio
import AudioToolbox
import Foundation
import AVFoundation
import Accelerate
import MediaToolbox

/// Mixer volume is specified only for 0...1. A flat EQ provides the positive
/// dB stage; attenuation stays on the mixer, including exact digital mute.
final class PCMOutputGain {
    private let boost = AVAudioUnitEQ(numberOfBands: 0)
    private let mixer: AVAudioMixerNode

    init(engine: AVAudioEngine, node: AVAudioPlayerNode, format: AVAudioFormat) throws {
        mixer = engine.mainMixerNode
        engine.attach(boost)
        try engine.connectNode(node, to: boost, format: format)
        try engine.connectNode(boost, to: mixer, format: format)
    }

    func set(volume: Double, gain: Float) {
        boost.globalGain = gain > 1 ? 20 * log10(gain) : 0
        mixer.outputVolume = Float(volume) * min(1, gain)
    }

    var multiplier: Float { mixer.outputVolume * pow(10, boost.globalGain / 20) }
}

final class PCMPlaybackItem: AVPlayerItem, @unchecked Sendable {
    private var gainTrack: AVAssetTrack?
    private var boosts: [Float: MTAudioProcessingTap] = [:]

    @MainActor static func load(_ song: Song) async throws -> PCMPlaybackItem {
        let asset = AVURLAsset(url: song.url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let item = PCMPlaybackItem(asset: asset)
        if let tags = song.replayGain, tags.trackDB != nil || tags.albumDB != nil {
            item.gainTrack = try await asset.loadTracks(withMediaType: .audio).first
            for gain in Set([tags.multiplier(.track), tags.multiplier(.album)]) where gain > 1 {
                item.boosts[gain] = try NativePCMBoost.tap(gain)
            }
        }
        return item
    }

    func setGain(_ gain: Float) {
        guard gain != 1, let gainTrack else { audioMix = nil; return }
        let parameters = AVMutableAudioMixInputParameters(track: gainTrack)
        if gain > 1 {
            parameters.audioTapProcessor = boosts[gain]
        } else {
            parameters.setVolume(gain, at: .zero)
        }
        let mix = AVMutableAudioMix()
        mix.inputParameters = [parameters]
        audioMix = mix
    }
}

// AVAudioMix volume is limited to unity. Scale the decoded PCM in place for
// positive gain; each queued item owns its tap and thus its exact boundary.
private final class NativePCMBoost {
    private let gain: Float
    private var floatPCM = false
    private var scratch: AVAudioPCMBuffer?
    private var toFloat: AudioConverterRef?, fromFloat: AudioConverterRef?
    private init(_ gain: Float) { self.gain = gain }
    private static func state(_ tap: MTAudioProcessingTap) -> NativePCMBoost {
        Unmanaged<NativePCMBoost>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
    }
    static func tap(_ gain: Float) throws -> MTAudioProcessingTap {
        let state = NativePCMBoost(gain)
        var callbacks = MTAudioProcessingTapCallbacks(version: 0, clientInfo: Unmanaged.passUnretained(state).toOpaque(),
            init: { _, client, storage in
                storage.pointee = Unmanaged<NativePCMBoost>.fromOpaque(client!).retain().toOpaque()
            }, finalize: { Unmanaged<NativePCMBoost>.fromOpaque(MTAudioProcessingTapGetStorage($0)).release() },
            prepare: { tap, maxFrames, format in NativePCMBoost.state(tap).prepare(format.pointee, maxFrames) },
            unprepare: { NativePCMBoost.state($0).unprepare() }, process: { tap, count, _, buffers, frames, flags in
                guard MTAudioProcessingTapGetSourceAudio(tap, count, buffers, flags, nil, frames) == noErr
                else { frames.pointee = 0; return }
                NativePCMBoost.state(tap).scale(buffers, frames: frames.pointee)
            })
        var tap: MTAudioProcessingTap?
        let status = withExtendedLifetime(state) {
            MTAudioProcessingTapCreate(nil, &callbacks, kMTAudioProcessingTapCreationFlag_PreEffects, &tap)
        }
        guard status == noErr, let tap else { throw MuseError.message(L10n.text("pcm.openFailed")) }
        return tap
    }
    private func prepare(_ input: AudioStreamBasicDescription, _ maxFrames: Int) {
        floatPCM = input.mBitsPerChannel == 32 &&
            input.mFormatFlags & (kAudioFormatFlagIsFloat | kAudioFormatFlagIsBigEndian) == kAudioFormatFlagIsFloat
        guard !floatPCM,
              let float = AVAudioFormat(standardFormatWithSampleRate: input.mSampleRate, channels: input.mChannelsPerFrame),
              let capacity = AVAudioFrameCount(exactly: maxFrames) else { return }
        var source = input
        guard AudioConverterNew(&source, float.streamDescription, &toFloat) == noErr,
              AudioConverterNew(float.streamDescription, &source, &fromFloat) == noErr else { return }
        scratch = AVAudioPCMBuffer(pcmFormat: float, frameCapacity: capacity)
    }
    private func unprepare() {
        if let toFloat { AudioConverterDispose(toFloat) }
        if let fromFloat { AudioConverterDispose(fromFloat) }
        toFloat = nil; fromFloat = nil; scratch = nil
    }
    private func scale(_ list: UnsafeMutablePointer<AudioBufferList>, frames: Int) {
        guard frames > 0 else { return }
        var pcm = list
        if !floatPCM {
            guard let scratch, let toFloat, frames <= scratch.frameCapacity else { return }
            scratch.frameLength = UInt32(frames)
            pcm = scratch.mutableAudioBufferList
            guard AudioConverterConvertComplexBuffer(toFloat, UInt32(frames), list, pcm) == noErr else { return }
        }
        var gain = gain
        for buffer in UnsafeMutableAudioBufferListPointer(pcm) {
            guard let samples = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
            vDSP_vsmul(samples, 1, &gain, samples, 1, vDSP_Length(frames * Int(buffer.mNumberChannels)))
        }
        if !floatPCM, let fromFloat {
            AudioConverterConvertComplexBuffer(fromFloat, UInt32(frames), pcm, list)
        }
    }
}

struct PCMHead {
    static let seconds = 5
    let url: URL
    let rate: Int
    let data: Data
    let modified: Date
    let size: Int
    var asset: SACDAsset?

    func matches(_ source: URL, rate outputRate: Int) -> Bool {
        guard source == url, outputRate == rate,
              let v = try? source.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) else { return false }
        return v.fileSize == size && v.contentModificationDate == modified
    }

    static func arguments(_ url: URL, rate: Int, start: Double = 0, skipFrames: Int = 0, headOnly: Bool = false) -> [String] {
        // Keep a full second of decoder/resampler history, aligned to whole seconds
        // so the output sample grid is unchanged at every supported integer rate.
        let inputStart = max(0, floor(start) - 1)
        var args = ["-nostdin", "-hide_banner", "-loglevel", "error", "-xerror"]
        if inputStart > 0 { args += ["-ss", String(inputStart), "-noaccurate_seek"] }
        args += ["-i", url.path, "-map", "0:a:0", "-vn"]
        // FFmpeg parses microseconds; subtraction noise must not truncate one away.
        if start > 0 { args += ["-ss", String(format: "%.6f", start - inputStart)] }
        // Trim after resampling. The cached head and the live tail meet at an exact output frame.
        let format = (inputStart > 0 ? "atrim=start=0," : "") +
            "aformat=sample_fmts=flt:sample_rates=\(rate):channel_layouts=stereo"
        args += ["-af", skipFrames == 0 ? format : "\(format),atrim=start_sample=\(skipFrames)"]
        if headOnly { args += ["-t", String(seconds)] }
        return args + ["-ac", "2", "-ar", String(rate), "-f", "f32le", "pipe:1"]
    }

    // Called on the lookahead worker. Never open an audio output for speculative decoding.
    static func decode(_ url: URL, rate: Int, executable: URL, asset: SACDAsset? = nil) async throws -> Self {
        let v = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        guard let modified = v.contentModificationDate, let size = v.fileSize, (8000...768000).contains(rate)
        else { throw MuseError.message(L10n.text("pcm.noRate")) }
        let process = Process(), pipe = Pipe()
        process.executableURL = executable
        process.arguments = arguments(url, rate: rate, headOnly: true)
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try Task.checkCancellation()
        try process.run()
        return try await withTaskCancellationHandler {
            defer {
                try? pipe.fileHandleForReading.close()
                if process.isRunning { process.terminate() }
                process.waitUntilExit()
            }
            var data = Data()
            while true {
                try Task.checkCancellation()
                guard let chunk = try pipe.fileHandleForReading.read(upToCount: 65536), !chunk.isEmpty else { break }
                data.append(chunk)
                guard data.count <= rate * seconds * 8 else { throw MuseError.message(L10n.text("decoder.incomplete")) }
            }
            process.waitUntilExit()
            try Task.checkCancellation()
            guard process.terminationStatus == 0, !data.isEmpty, data.count.isMultiple(of: 8)
            else { throw MuseError.message(L10n.text("decoder.incomplete")) }
            return Self(url: url, rate: rate, data: data, modified: modified, size: size, asset: asset)
        } onCancel: { if process.isRunning { process.terminate() } }
    }
}

/// Only decoded floating-point audio enters this graph. DoP never uses it.
@MainActor
final class PCMStream {
    let engine = AVAudioEngine()
    let node = AVAudioPlayerNode()
    let outputGain: PCMOutputGain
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
    init(url: URL, device: MuseDevice, start: Double, volume: Double, gain: Float = 1, head: PCMHead? = nil,
         decoderURL: URL? = nil, onEnd: @escaping (String?) -> Void) throws {
        startTime = start
        self.onEnd = onEnd
        guard let executable = decoderURL ?? Self.decoder else { throw MuseError.message(L10n.text("decoder.missing")) }
        var target = AudioDeviceID(device.id)
        let output = engine.outputNode
        try output.withAudioUnit { unit in
            guard let unit else { throw MuseError.message(L10n.text("pcm.openFailed")) }
            let status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                              &target, UInt32(MemoryLayout.size(ofValue: target)))
            guard status == noErr else { throw MuseError.message(L10n.text("pcm.deviceFailed", "\(status)")) }
        }
        sampleRate = output.outputFormat(forBus: 0).sampleRate
        guard (8_000...768_000).contains(sampleRate),
              let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2)
        else { throw MuseError.message(L10n.text("pcm.noRate")) }
        engine.attach(node)
        outputGain = try PCMOutputGain(engine: engine, node: node, format: format)
        outputGain.set(volume: volume, gain: gain)
        process.executableURL = executable
        // The bounded preroll preserves decoder history before the exact output-side trim.
        let rate = Int(sampleRate.rounded())
        let prefix = start == 0 && head?.matches(url, rate: rate) == true ? head?.data : nil
        process.arguments = PCMHead.arguments(url, rate: rate, start: start, skipFrames: (prefix?.count ?? 0) / 8)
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
        let blockFrames = (rate + 3) / 4
        let blockBytes = blockFrames * 8
        let process = self.process
        let permits = AsyncStream<Void>.makeStream()
        for _ in 0..<(PCMHead.seconds * 4 + 2) { permits.continuation.yield(()) }
        reader = Task.detached(priority: .userInitiated) { [weak self] in
            let input = pipe.fileHandleForReading
            var available = permits.stream.makeAsyncIterator()
            defer { permits.continuation.finish(); try? input.close() }
            var leftover = Data()
            var prefixOffset = 0
            var firstBlock = true
            do {
                var atEnd = false
                while !Task.isCancelled && !atEnd {
                    // Start with at most 1024 frames; use larger blocks for sustained read-ahead.
                    let wanted = firstBlock ? min(blockBytes, 1024 * 8) : blockBytes
                    if let prefix, prefixOffset < prefix.count {
                        let end = min(prefixOffset + wanted, prefix.count)
                        leftover.append(prefix[prefixOffset..<end])
                        prefixOffset = end
                    }
                    while leftover.count < wanted && !Task.isCancelled {
                        guard let chunk = try input.read(upToCount: wanted - leftover.count), !chunk.isEmpty else {
                            atEnd = true; break
                        }
                        leftover.append(chunk)
                        if firstBlock && leftover.count >= 8 { break }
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
                    try await self?.schedule(buffer, permit: permits.continuation)
                    firstBlock = false
                }
                guard !Task.isCancelled else { return }
                process.waitUntilExit()
                let message = await diagnostic.value
                if process.terminationStatus != 0 || !leftover.isEmpty {
                    throw MuseError.message(L10n.text("decoder.failed", "\(message.isEmpty ? L10n.text("decoder.incomplete") : message)"))
                }
                try await self?.drained()
            } catch {
                if !Task.isCancelled { await self?.end(error.localizedDescription) }
            }
        }
    }
    private func schedule(_ buffer: AVAudioPCMBuffer, permit: AsyncStream<Void>.Continuation) throws {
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
        if !node.isPlaying { try node.playAudio() }
    }
    private func drained() throws {
        eof = true
        if pending == 0 { end(nil) }
        else if active && !node.isPlaying { try node.playAudio() }
    }
    private func end(_ error: String?) { guard active else { return }; onEnd?(error) }
    func stop() {
        active = false; onEnd = nil
        reader?.cancel()
        if process.isRunning { process.terminate() }
        node.stop(); engine.stop()
    }
}
