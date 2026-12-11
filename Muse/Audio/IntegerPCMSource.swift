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
    private let input: FileHandle
    private let file: AVAudioFile
    private let buffer: AVAudioPCMBuffer
    private var recoveredTail: (start: UInt64, pcm: Data)?
    let carrier: Double
    let frames: UInt64
    var duration: Double { Double(frames) / carrier }

    init(url: URL) throws {
        input = try FileHandle(forReadingFrom: url)
        let pinned = URL(fileURLWithPath: "/dev/fd/\(input.fileDescriptor)")
        let info = TechnicalInfoService.from(flac: try FlacFile.read(pinned, summaryOnly: true), fileSize: nil)
        guard info.channels == 2, let bits = info.bitsPerSample, (4...24).contains(bits),
              let rate = info.sampleRate, (1...655350).contains(rate) else {
            throw MuseError.message(L10n.text("integer.source"))
        }
        try input.seek(toOffset: 0)
        file = try AVAudioFile(forReading: pinned, commonFormat: .pcmFormatInt32, interleaved: false)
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
        guard frame < frames, limit > 0 else { return Data() }
        let wanted = min(limit, Int(buffer.frameCapacity), Int(frames - frame))
        if let tail = recoveredTail, frame >= tail.start {
            return packTail(tail.pcm, offset: Int(frame-tail.start), count: wanted, layout: layout)
        }
        if file.framePosition != Int64(frame) { file.framePosition = Int64(frame) }
        var count = 0
        do {
            try file.read(into: buffer, frameCount: AVAudioFrameCount(wanted))
            count = Int(buffer.frameLength)
        } catch let error as NSError where error.domain == NSOSStatusErrorDomain && error.code == -39 {
            // Some FLACs yield eofErr before the last, shorter compressed block.
        }
        if count == 0 {
            let tail = try recoverTail(from: frame)
            recoveredTail = (frame, tail)
            return packTail(tail, offset: 0, count: wanted, layout: layout)
        }
        guard let channels = buffer.int32ChannelData else { throw MuseError.message(L10n.text("integer.source")) }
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

    private func recoverTail(from frame: UInt64) throws -> Data {
        // A FLAC block contains at most 65535 samples per channel. Do not paper over
        // an arbitrary mid-stream failure or accept a shorter, padded or resampled tail.
        guard frames-frame <= 65535 else { throw MuseError.message(L10n.text("dop.unexpectedEOF")) }
        guard let decoder = PCMStream.decoder else { throw MuseError.message(L10n.text("integer.decoderMissing")) }
        let process = Process(), pipe = Pipe()
        process.executableURL = decoder
        let seek = max(0, Int(Double(frame) / carrier) - 1)
        process.arguments = ["-nostdin", "-v", "error", "-copyts", "-ss", "\(seek)", "-err_detect", "crccheck+explode",
                             "-f", "flac", "-i", "/dev/fd/0", "-map", "0:a:0",
                             "-af", "atrim=start_pts=\(frame):end_pts=\(frames)", "-c:a", "pcm_s24le", "-f", "s24le", "pipe:1"]
        process.standardOutput = pipe
        // Do not reopen the library path: a tag rewrite or file replacement may
        // have moved a different recording there since the native reader opened.
        let nativeOffset = try input.offset()
        try input.seek(toOffset: 0)
        process.standardInput = input
        try process.run()
        let reader = pipe.fileHandleForReading
        defer {
            try? reader.close()
            if process.isRunning { process.terminate(); process.waitUntilExit() }
        }
        let expected = Int(frames-frame)*6
        var pcm = Data()
        while let chunk = try reader.read(upToCount: min(65536, expected+1-pcm.count)), !chunk.isEmpty {
            pcm += chunk
            guard pcm.count <= expected else { throw MuseError.message(L10n.text("dop.unexpectedEOF")) }
        }
        process.waitUntilExit()
        try input.seek(toOffset: nativeOffset)
        guard process.terminationStatus == 0, pcm.count == expected else {
            throw MuseError.message(L10n.text("dop.unexpectedEOF"))
        }
        return pcm
    }

    private func packTail(_ pcm: Data, offset: Int, count: Int, layout: DoPLayout) -> Data {
        let start = offset * 6
        if layout.bytes == 3 && !layout.bigEndian { return pcm.subdata(in: start..<start+count*6) }
        var data = Data(count: count*2*layout.bytes)
        data.withUnsafeMutableBytes { raw in
            let out = raw.bindMemory(to: UInt8.self).baseAddress!
            for i in 0..<count*2 {
                let p = start+3*i
                layout.write(out+i*layout.bytes, first: pcm[p+1], second: pcm[p], marker: pcm[p+2])
            }
        }
        return data
    }
}
