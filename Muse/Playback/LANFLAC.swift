import AVFoundation

struct LANCompressedFormat: Codable {
    let rate: Double
    let channels: UInt32
    let flags: UInt32
    let block: UInt32
    let cookie: Data
    var encoding: LANEncoding?
    var windowed: Bool?
    var endpoint: LANAudioTCPEndpoint?
    var tcp: Bool { endpoint != nil }
    var packetFrames: Int { (8192 / Int(block)) * Int(block) }
}

struct LANCompressedBatch: Codable {
    let sizes: [Int]
    let bytes: Data
    let skip: Int
    let frames: Int
}

final class LANFLACReader: LANPacketReader, @unchecked Sendable {
    let id: UUID
    let queue = DispatchQueue(label: "Muse.LANFLACReader", qos: .userInitiated)
    let format: LANCompressedFormat
    private let file: AudioFileID
    private var packet: Int64 = 0
    private var skip = 0
    private var remaining: Int64
    private let maxBytes: Int

    init(_ url: URL, id: UUID, start: Double, windowed: Bool = false) throws {
        self.id = id
        let info = try AVAudioFile(forReading: url)
        let f = info.fileFormat.streamDescription.pointee
        guard f.mFormatID == kAudioFormatFLAC, (1...8192).contains(f.mFramesPerPacket),
              (8000...384000).contains(f.mSampleRate), (1...2).contains(f.mChannelsPerFrame),
              let cookie = info.fileFormat.magicCookie, (1...4096).contains(cookie.count),
              start.isFinite, start >= 0, info.length > 0 else { throw FlacError.notFlac }
        format = LANCompressedFormat(rate: f.mSampleRate, channels: f.mChannelsPerFrame, flags: f.mFormatFlags,
                               block: f.mFramesPerPacket, cookie: cookie, windowed: windowed ? true : nil)
        var handle: AudioFileID?
        guard AudioFileOpenURL(url as CFURL, .readPermission, kAudioFileFLACType, &handle) == noErr,
              let handle else { throw FlacError.notFlac }
        var bound: UInt32 = 0, size = UInt32(MemoryLayout.size(ofValue: bound))
        let frame = Int64(min(Double(info.length), start * f.mSampleRate))
        var translation = AudioFramePacketTranslation()
        translation.mFrame = frame
        var translationSize = UInt32(MemoryLayout.size(ofValue: translation))
        guard AudioFileGetProperty(handle, kAudioFilePropertyPacketSizeUpperBound, &size, &bound) == noErr,
              bound > 0, Int(bound) * (8192 / Int(f.mFramesPerPacket)) <= 512*1024,
              frame == 0 || frame == info.length || (AudioFileGetProperty(handle, kAudioFilePropertyFrameToPacket,
                  &translationSize, &translation) == noErr && translation.mFrameOffsetInPacket < f.mFramesPerPacket) else {
            AudioFileClose(handle); throw FlacError.notFlac
        }
        file = handle; maxBytes = Int(bound)
        packet = translation.mPacket; skip = Int(translation.mFrameOffsetInPacket)
        remaining = info.length - frame
    }

    deinit { AudioFileClose(file) }

    func next() throws -> LANMessage {
        guard remaining > 0 else { return .end(id) }
        var count = UInt32(8192 / Int(format.block))
        var size = UInt32(maxBytes) * count
        var descriptions = Array(repeating: AudioStreamPacketDescription(), count: Int(count))
        var bytes = Data(count: Int(size))
        let status = bytes.withUnsafeMutableBytes { raw in
            AudioFileReadPacketData(file, false, &size, &descriptions, packet, &count, raw.baseAddress!)
        }
        guard status == noErr || status == kAudioFileEndOfFileError, count > 0 else { throw FlacError.truncated }
        let sizes = descriptions.prefix(Int(count)).map { Int($0.mDataByteSize) }
        guard sizes.reduce(0,+) == Int(size) else { throw FlacError.truncated }
        let frames = min(Int64(count) * Int64(format.block) - Int64(skip), remaining)
        guard frames > 0 else { throw FlacError.truncated }
        let batch = LANCompressedBatch(sizes: sizes, bytes: bytes.prefix(Int(size)), skip: skip, frames: Int(frames))
        packet += Int64(count); remaining -= frames; skip = 0
        return .flac(id, batch)
    }
}

final class LANCompressedDecoder: @unchecked Sendable {
    let queue = DispatchQueue(label: "Muse.LANCompressedDecoder", qos: .userInitiated)
    let format: LANCompressedFormat
    private let converter: AVAudioConverter
    private let input: AVAudioFormat
    let output: AVAudioFormat

    init(_ format: LANCompressedFormat) throws {
        let encoding = format.encoding ?? .flac
        guard (8000...384000).contains(format.rate), (1...2).contains(format.channels),
              (1...8192).contains(format.block), (1...4096).contains(format.cookie.count),
              encoding == .flac || (encoding == .aac && format.rate == 48000 && format.block == 1024) else {
            throw MuseError.message(L10n.text("lan.format"))
        }
        var desc = AudioStreamBasicDescription(mSampleRate: format.rate,
            mFormatID: encoding == .aac ? kAudioFormatMPEG4AAC : kAudioFormatFLAC,
            mFormatFlags: format.flags, mBytesPerPacket: 0, mFramesPerPacket: format.block,
            mBytesPerFrame: 0, mChannelsPerFrame: format.channels, mBitsPerChannel: 0, mReserved: 0)
        guard let input = AVAudioFormat(streamDescription: &desc),
              let output = AVAudioFormat(standardFormatWithSampleRate: format.rate, channels: format.channels)
        else { throw FlacError.notFlac }
        input.magicCookie = format.cookie
        guard let converter = AVAudioConverter(from: input, to: output) else { throw FlacError.notFlac }
        if encoding == .aac { converter.primeMethod = .none }
        self.format = format; self.input = input; self.output = output; self.converter = converter
    }

    func decode(_ batch: LANCompressedBatch) throws -> AVAudioPCMBuffer {
        let sizes = batch.sizes, block = Int(format.block)
        let maximumSkip = format.encoding == .aac ? sizes.count * block : block
        guard (1...(8192/block)).contains(sizes.count), (0..<maximumSkip).contains(batch.skip),
              (1...(sizes.count*block-batch.skip)).contains(batch.frames),
              sizes.allSatisfy({ (1...524288).contains($0) }), let largest = sizes.max(),
              largest*sizes.count <= 524288, sizes.reduce(0,+) == batch.bytes.count,
              let pcm = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: UInt32(sizes.count*block))
        else { throw FlacError.truncated }
        let compressed = AVAudioCompressedBuffer(format: input, packetCapacity: UInt32(sizes.count), maximumPacketSize: largest)
        guard let descriptions = compressed.packetDescriptions else { throw FlacError.notFlac }
        var offset = 0
        for (i, size) in sizes.enumerated() {
            descriptions[i] = AudioStreamPacketDescription(mStartOffset: Int64(offset), mVariableFramesInPacket: 0, mDataByteSize: UInt32(size))
            offset += size
        }
        batch.bytes.copyBytes(to: compressed.data.assumingMemoryBound(to: UInt8.self), count: offset)
        compressed.byteLength = UInt32(offset); compressed.packetCount = UInt32(sizes.count)
        var supplied = false, error: NSError?
        let status = converter.convert(to: pcm, error: &error) { _, state in
            if supplied { state.pointee = .noDataNow; return nil }
            supplied = true; state.pointee = .haveData; return compressed
        }
        if let error { throw error }
        guard status != .error, Int(pcm.frameLength) >= batch.skip+batch.frames, let planes = pcm.floatChannelData
        else { throw FlacError.truncated }
        if batch.skip > 0 {
            for c in 0..<Int(format.channels) { memmove(planes[c], planes[c]+batch.skip, batch.frames*4) }
        }
        pcm.frameLength = UInt32(batch.frames)
        return pcm
    }
}
