import AVFoundation

enum LANPCMFrames {
    static func buffer(_ bytes: Data, frames: Int, format: AVAudioFormat) throws -> AVAudioPCMBuffer {
        guard (1...8192).contains(frames), bytes.count == frames * 4 * Int(format.channelCount),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(frames)),
              let planes = buffer.floatChannelData else { throw MuseError.message(L10n.text("lan.format")) }
        buffer.frameLength = UInt32(frames)
        for channel in 0..<Int(format.channelCount) {
            _ = bytes.copyBytes(to: UnsafeMutableRawBufferPointer(start: planes[channel], count: frames * 4),
                                from: channel*frames*4..<(channel+1)*frames*4)
        }
        return buffer
    }

    static func data(_ buffer: AVAudioPCMBuffer) throws -> Data {
        guard let planes = buffer.floatChannelData else { throw MuseError.message(L10n.text("lan.format")) }
        var data = Data()
        for channel in 0..<Int(buffer.format.channelCount) {
            data.append(contentsOf: UnsafeRawBufferPointer(start: planes[channel], count: Int(buffer.frameLength) * 4))
        }
        return data
    }
}

final class LANReaderCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var reader: (any LANPacketReader)?
    private var cancelled = false
    func bind(_ reader: any LANPacketReader) throws {
        let cancelled = lock.withLock { self.reader = reader; return self.cancelled }
        if cancelled { reader.cancel(); throw CancellationError() }
    }
    func cancel() {
        let reader = lock.withLock { cancelled = true; return self.reader }
        reader?.cancel()
    }
}

struct LANNegotiatedSource {
    let reader: any LANPacketReader
    let profile: LANStreamProfile
    let fallbackReason: String?

    static func open(url: URL, id: UUID, start: Double, settings: LANStreamRequest,
                     isDSD: Bool, decoder: URL?, dsdFallbackRate: Int?,
                     cancellation: LANReaderCancellation = LANReaderCancellation()) throws -> Self {
        try Task.checkCancellation()
        var profile = settings.profile
        var reason: String?
        if profile.encoding == .dsd {
            do {
                let source = try LANDSDReader(url, id: id, start: start)
                guard source.source.sampleRate == profile.rate, source.origin < source.source.frames else {
                    throw MuseError.message(L10n.text("lan.format"))
                }
                return Self(reader: source, profile: profile, fallbackReason: nil)
            } catch {
                guard settings.capabilities.allowDSDConversion, let dsdFallbackRate else { throw error }
                reason = error.localizedDescription
                profile = .init(encoding: .pcm, rate: dsdFallbackRate, channels: profile.channels)
            }
        } else if profile.encoding == .flac {
            do {
                let source = try LANFLACReader(url, id: id, start: start, windowed: settings.windowed)
                guard source.format.rate == Double(profile.rate), Int(source.format.channels) == profile.channels else {
                    throw MuseError.message(L10n.text("lan.format"))
                }
                return Self(reader: source, profile: profile, fallbackReason: nil)
            } catch {
                reason = error.localizedDescription
                profile = .init(encoding: .pcm, rate: profile.rate, channels: profile.channels)
            }
        }
        guard settings.capabilities.receive.contains(where: { $0.supports(profile) }) else {
            throw MuseError.message(L10n.text("lan.noCompatibleFormat"))
        }
        let source: any LANPacketReader
        let rate: Double
        if isDSD {
            guard settings.capabilities.allowDSDConversion, let decoder else {
                throw MuseError.message(L10n.text("decoder.missing"))
            }
            let decodedRate = settings.capabilities.dacRates == nil ? LANDSDPCMReader.rate : profile.rate
            source = try LANDSDPCMReader(id: id, url: url, decoder: decoder, start: start, rate: decodedRate)
            rate = Double(decodedRate)
        } else {
            let file = try LANReader(url, id: id, start: start)
            guard Int(file.file.processingFormat.channelCount) == profile.channels else {
                throw MuseError.message(L10n.text("lan.format"))
            }
            source = file; rate = file.file.processingFormat.sampleRate
        }
        try cancellation.bind(source)
        return try Self(reader: LANTranscodedReader(source: source, inputRate: rate, profile: profile),
                        profile: profile, fallbackReason: reason)
    }
}

final class LANTranscodedReader: LANPacketReader, @unchecked Sendable {
    let id: UUID
    let queue = DispatchQueue(label: "Muse.LANTranscode", qos: .userInitiated)
    let profile: LANStreamProfile
    private(set) var compressedFormat: LANCompressedFormat?
    private let source: any LANPacketReader
    private let inputFormat: AVAudioFormat
    private let outputFormat: AVAudioFormat
    private let resampler: AVAudioConverter?
    private let encoder: AVAudioConverter?
    private var input: AVAudioPCMBuffer?
    private var inputOffset = 0
    private var pcm: AVAudioPCMBuffer?
    private var pcmOffset = 0
    private var suppliedFrames = 0, emittedFrames = 0, leadingFrames = 0
    private var first: LANMessage?
    private var ended = false
    private let cancellation = NSLock()
    private var cancelled = false

    init(source: any LANPacketReader, inputRate: Double, profile: LANStreamProfile) throws {
        guard (profile.encoding == .pcm || profile.encoding == .aac),
              LANCapabilities.pcmSourceRates.contains(inputRate), LANCapabilities.pcmWireRates.contains(profile.rate),
              (1...2).contains(profile.channels),
              let input = AVAudioFormat(standardFormatWithSampleRate: inputRate, channels: UInt32(profile.channels)),
              let output = AVAudioFormat(standardFormatWithSampleRate: Double(profile.rate), channels: UInt32(profile.channels))
        else { throw MuseError.message(L10n.text("lan.format")) }
        self.source = source; id = source.id; self.profile = profile
        inputFormat = input; outputFormat = output
        if inputRate != Double(profile.rate) {
            guard let converter = AVAudioConverter(from: input, to: output) else { throw MuseError.message(L10n.text("lan.format")) }
            converter.sampleRateConverterQuality = AVAudioQuality.max.rawValue
            resampler = converter
        } else { resampler = nil }
        if profile.encoding == .aac {
            guard profile.rate == 48000, [192000, 256000, 320000].contains(profile.bitRate),
                  let format = AVAudioFormat(settings: [AVFormatIDKey: kAudioFormatMPEG4AAC,
                      AVSampleRateKey: profile.rate, AVNumberOfChannelsKey: profile.channels]),
                  let converter = AVAudioConverter(from: output, to: format),
                  converter.applicableEncodeBitRates?.contains(NSNumber(value: profile.bitRate)) == true else {
                throw MuseError.message(L10n.text("lan.noCompatibleFormat"))
            }
            converter.bitRate = profile.bitRate
            converter.bitRateStrategy = AVAudioBitRateStrategy_Constant
            encoder = converter
            leadingFrames = Int(converter.primeInfo.leadingFrames)
            guard leadingFrames < 8192 else { throw MuseError.message(L10n.text("lan.format")) }
        } else { encoder = nil }
        do {
            first = try produce()
            if let encoder {
                guard let cookie = encoder.magicCookie, (1...4096).contains(cookie.count) else {
                    throw MuseError.message(L10n.text("lan.format"))
                }
                compressedFormat = LANCompressedFormat(rate: Double(profile.rate), channels: UInt32(profile.channels),
                    flags: encoder.outputFormat.streamDescription.pointee.mFormatFlags,
                    block: 1024, cookie: cookie, encoding: .aac, windowed: false)
            }
        } catch { source.cancel(); throw error }
    }

    private func checkCancellation() throws {
        if cancellation.withLock({ cancelled }) { throw CancellationError() }
        try Task.checkCancellation()
    }

    private func readInput(_ requested: Int) throws -> AVAudioPCMBuffer? {
        try checkCancellation()
        if input.map({ inputOffset == Int($0.frameLength) }) ?? true {
            switch try source.next() {
            case .samples(let id, let frames, let bytes) where id == self.id:
                input = try LANPCMFrames.buffer(bytes, frames: frames, format: inputFormat)
                inputOffset = 0
            case .end(let id) where id == self.id: return nil
            default: throw MuseError.message(L10n.text("lan.format"))
            }
        }
        guard let input else { throw MuseError.message(L10n.text("lan.format")) }
        let result = try slice(input, offset: inputOffset, count: requested)
        inputOffset += Int(result.frameLength)
        return result
    }

    private func slice(_ source: AVAudioPCMBuffer, offset: Int, count: Int) throws -> AVAudioPCMBuffer {
        let frames = min(count, Int(source.frameLength) - offset)
        guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: source.format, frameCapacity: UInt32(frames)),
              let from = source.floatChannelData, let to = buffer.floatChannelData else {
            throw MuseError.message(L10n.text("lan.format"))
        }
        buffer.frameLength = UInt32(frames)
        for channel in 0..<Int(source.format.channelCount) { memcpy(to[channel], from[channel] + offset, frames * 4) }
        return buffer
    }

    private func readPCM() throws -> AVAudioPCMBuffer? {
        guard let resampler else { return try readInput(8192) }
        guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: 8192) else {
            throw MuseError.message(L10n.text("lan.format"))
        }
        var error: NSError?, inputError: Error?
        let status = resampler.convert(to: output, error: &error) { [self] requested, state in
            do {
                guard let buffer = try readInput(Int(requested)) else { state.pointee = .endOfStream; return nil }
                state.pointee = .haveData; return buffer
            } catch { inputError = error; state.pointee = .noDataNow; return nil }
        }
        if let inputError { throw inputError }
        if let error { throw error }
        guard status != .error else { throw MuseError.message(L10n.text("lan.format")) }
        if output.frameLength == 0 {
            guard status == .endOfStream else { throw MuseError.message(L10n.text("decoder.incomplete")) }
            return nil
        }
        return output
    }

    private func encoderInput(_ requested: Int) throws -> AVAudioPCMBuffer? {
        if pcm.map({ pcmOffset == Int($0.frameLength) }) ?? true {
            pcm = try readPCM(); pcmOffset = 0
        }
        guard let pcm else { return nil }
        let result = try slice(pcm, offset: pcmOffset, count: requested)
        pcmOffset += Int(result.frameLength); suppliedFrames += Int(result.frameLength)
        return result
    }

    private func produce() throws -> LANMessage {
        try checkCancellation()
        guard !ended else { return .end(id) }
        guard let encoder else {
            guard let pcm = try readPCM() else { ended = true; return .end(id) }
            return .samples(id, Int(pcm.frameLength), try LANPCMFrames.data(pcm))
        }
        while true {
            try checkCancellation()
            let output = AVAudioCompressedBuffer(format: encoder.outputFormat, packetCapacity: 8,
                                                 maximumPacketSize: encoder.maximumOutputPacketSize)
            var error: NSError?, inputError: Error?
            let status = encoder.convert(to: output, error: &error) { [self] requested, state in
                do {
                    guard let buffer = try encoderInput(Int(requested)) else { state.pointee = .endOfStream; return nil }
                    state.pointee = .haveData; return buffer
                } catch { inputError = error; state.pointee = .noDataNow; return nil }
            }
            if let inputError { throw inputError }
            if let error { throw error }
            guard status != .error else { throw MuseError.message(L10n.text("lan.format")) }
            if status == .endOfStream { ended = true }
            if output.packetCount > 0 {
                guard let descriptions = output.packetDescriptions else { throw MuseError.message(L10n.text("lan.format")) }
                let sizes = (0..<Int(output.packetCount)).map { Int(descriptions[$0].mDataByteSize) }
                let decoded = Int(output.packetCount) * 1024
                let skip = min(leadingFrames, decoded)
                leadingFrames -= skip
                let frames = min(decoded - skip, suppliedFrames - emittedFrames)
                if frames > 0 {
                    let bytes = Data(bytes: output.data, count: Int(output.byteLength))
                    emittedFrames += frames
                    if ended, emittedFrames != suppliedFrames { throw MuseError.message(L10n.text("decoder.incomplete")) }
                    return .aac(id, LANCompressedBatch(sizes: sizes, bytes: bytes, skip: skip, frames: frames))
                }
            }
            if ended {
                guard emittedFrames == suppliedFrames else { throw MuseError.message(L10n.text("decoder.incomplete")) }
                return .end(id)
            }
        }
    }

    func next() throws -> LANMessage {
        try checkCancellation()
        if let first { self.first = nil; return first }
        return try produce()
    }
    func cancel() { cancellation.withLock { cancelled = true }; source.cancel() }
    deinit { source.cancel() }
}
