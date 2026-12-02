import AVFAudio

protocol IntegerStreamSource {
    var carrier: Double { get }
    var frames: UInt64 { get }
    var duration: Double { get }
    func seekFrame(_ seconds: Double) throws -> UInt64
    func packet(frame: UInt64, origin: UInt64, limit: Int, layout: DoPLayout) throws -> Data
}

extension DSDSource: IntegerStreamSource {}

final class IntegerPCMSource: IntegerStreamSource {
    private let file: AVAudioFile
    private let buffer: AVAudioPCMBuffer
    let carrier: Double
    let frames: UInt64
    var duration: Double { Double(frames) / carrier }

    init(url: URL) throws {
        let info = TechnicalInfoService.from(flac: try FlacFile.read(url, summaryOnly: true), fileSize: nil)
        guard info.channels == 2, let bits = info.bitsPerSample, (4...24).contains(bits),
              let rate = info.sampleRate, (1...655350).contains(rate) else {
            throw MuseError.message(L10n.text("integer.source"))
        }
        file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt32, interleaved: false)
        let format = file.processingFormat
        guard format.channelCount == 2, format.sampleRate == rate, file.length > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8192) else {
            throw MuseError.message(L10n.text("integer.source"))
        }
        self.buffer = buffer
        carrier = rate
        frames = UInt64(file.length)
    }

    func seekFrame(_ seconds: Double) throws -> UInt64 {
        guard seconds.isFinite else { throw MuseError.message(L10n.text("player.seekFailed")) }
        return UInt64(min(Double(frames), max(0, seconds) * carrier))
    }

    func packet(frame: UInt64, origin: UInt64, limit: Int, layout: DoPLayout) throws -> Data {
        if file.framePosition != Int64(frame) { file.framePosition = Int64(frame) }
        let count = min(limit, Int(buffer.frameCapacity), Int(frames - frame))
        try file.read(into: buffer, frameCount: AVAudioFrameCount(count))
        guard buffer.frameLength == count, let channels = buffer.int32ChannelData else {
            throw MuseError.message(L10n.text("dop.unexpectedEOF"))
        }
        var data = Data(count: count * 2 * layout.bytes)
        try data.withUnsafeMutableBytes { raw in
            let out = raw.bindMemory(to: UInt8.self)
            for i in 0..<count {
                for ch in 0..<2 {
                    // AVAudioFile expands signed PCM to full-scale Int32. Never discard an active bit.
                    let word = UInt32(bitPattern: channels[ch][i])
                    guard word & 255 == 0 else { throw MuseError.message(L10n.text("integer.precision")) }
                    layout.write(out.baseAddress! + (2*i+ch)*layout.bytes,
                                 first: UInt8(truncatingIfNeeded: word >> 16),
                                 second: UInt8(truncatingIfNeeded: word >> 8), marker: UInt8(word >> 24))
                }
            }
        }
        return data
    }
}
