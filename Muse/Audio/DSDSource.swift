import Foundation

enum DoPError: LocalizedError {
    case malformed(String), unsupported(String), unsafeRoute(String), io(String)

    var errorDescription: String? {
        switch self {
        case .malformed(let s): return L10n.text("dsd.invalid", "\(s)")
        case .unsupported(let s): return L10n.text("dsd.unsupported", "\(s)")
        case .unsafeRoute(let s): return L10n.text("dop.unavailable", "\(s)")
        case .io(let s): return L10n.text("dop.io", "\(s)")
        }
    }
}

private extension Data {
    func number(_ offset: Int, _ count: Int, little: Bool = false) -> UInt64 {
        (0..<count).reduce(0) { ($0 << 8) | UInt64(self[offset + (little ? count - 1 - $1 : $1)]) }
    }
    func tag(_ offset: Int) -> String { String(decoding: self[offset..<offset+4], as: UTF8.self) }
}

struct DoPLayout: Equatable {
    let bytes: Int        // bytes per channel, not per frame
    let high: Bool
    let bigEndian: Bool

    @inline(__always)
    func write(_ p: UnsafeMutablePointer<UInt8>, first: UInt8, second: UInt8, marker: UInt8) {
        let shift = bytes == 4 && high ? 1 : 0
        if bytes == 4 { p[bigEndian ? (high ? 3 : 0) : (high ? 0 : 3)] = 0 }
        let lo = bigEndian ? bytes - 1 - shift : shift
        let step = bigEndian ? -1 : 1
        p[lo] = second
        p[lo + step] = first
        p[lo + 2 * step] = marker
    }
}

protocol RawDSDSource: IntegerStreamSource {
    func rawFrames(frame: UInt64, limit: Int) throws -> Data
}

/// Random access to bounded blocks. Only the producer thread touches the file after setup.
final class DSDSource: RawDSDSource {
    private let file: FileHandle
    private let length: UInt64
    private(set) var sampleRate = 0
    private(set) var samples: UInt64 = 0
    private var payload: UInt64 = 0
    private var block = 0 // 0 = DSDIFF channel-interleaved bytes
    private var lsb = false
    var carrier: Double { Double(sampleRate) / 16 }
    var frames: UInt64 { samples / 16 + (samples % 16 == 0 ? 0 : 1) }
    var duration: Double { Double(samples) / Double(sampleRate) }

    init(url: URL) throws {
        guard url.isFileURL else { throw DoPError.unsupported(L10n.text("dsd.localOnly")) }
        do {
            file = try FileHandle(forReadingFrom: url)
            length = try file.seekToEnd()
        } catch { throw DoPError.io(error.localizedDescription) }
        switch try read(0, 4).tag(0) {
        case "DSD ": try parseDSF()
        case "FRM8": try parseDFF()
        default: throw DoPError.unsupported(L10n.text("dsd.notContainer"))
        }
        guard [64,128,256,512].map({ 44100 * $0 }).contains(sampleRate) else {
            throw DoPError.unsupported(L10n.text("dsd.rate", "\(sampleRate)"))
        }
    }

    private func read(_ pos: UInt64, _ count: Int) throws -> Data {
        guard pos <= length, UInt64(count) <= length - pos else { throw DoPError.malformed(L10n.text("dsd.shortChunk")) }
        do {
            try file.seek(toOffset: pos)
            guard let d = try file.read(upToCount: count), d.count == count else { throw DoPError.io(L10n.text("dsd.shortRead")) }
            return d
        } catch { throw DoPError.io(error.localizedDescription) }
    }

    private func parseDSF() throws {
        let h = try read(0, 92)
        guard h.number(4,8,little:true) == 28, h.number(12,8,little:true) == length,
              h.tag(28) == "fmt ", h.number(32,8,little:true) == 52, h.tag(80) == "data"
        else { throw DoPError.malformed(L10n.text("dsd.header")) }
        guard h.number(40,4,little:true) == 1, h.number(44,4,little:true) == 0,
              h.number(48,4,little:true) == 2, h.number(52,4,little:true) == 2
        else { throw DoPError.unsupported(L10n.text("dsd.layout")) }
        let bits = h.number(60,4,little:true)
        guard bits == 1 || bits == 8 else { throw DoPError.unsupported(L10n.text("dsd.bitOrder")) }
        lsb = bits == 1
        sampleRate = Int(h.number(56,4,little:true))
        samples = h.number(64,8,little:true)
        block = Int(h.number(72,4,little:true))
        payload = 92
        let size = h.number(84,8,little:true)
        guard block == 4096, samples > 0, size >= 12, size - 12 <= length - payload,
              ((samples - 1) / UInt64(block * 8) + 1) * UInt64(block * 2) == size - 12
        else { throw DoPError.malformed(L10n.text("dsd.blocks")) }
    }

    private func parseDFF() throws {
        let h = try read(0,16)
        guard h.tag(12) == "DSD ", h.number(4,8) == length - 12 else { throw DoPError.malformed("FRM8") }
        var stereo = false, raw = false, prop = false
        func walk(_ start: UInt64, _ end: UInt64, _ properties: Bool) throws {
            var pos = start
            while pos < end {
                guard end - pos >= 12 else { throw DoPError.malformed(L10n.text("dff.header")) }
                let c = try read(pos,12), n = c.number(4,8), data = pos + 12
                guard n <= end - data, n % 2 <= end - data - n else { throw DoPError.malformed(L10n.text("dff.chunkSize")) }
                switch (properties,c.tag(0)) {
                case (false,"PROP"):
                    guard !prop, n >= 4, try read(data,4).tag(0) == "SND " else { throw DoPError.malformed("PROP") }
                    prop = true
                    try walk(data+4,data+n,true)
                case (true,"FS  "):
                    guard sampleRate == 0, n == 4 else { throw DoPError.malformed("FS") }
                    sampleRate = Int(try read(data,4).number(0,4))
                case (true,"CHNL"):
                    guard !stereo, n == 10 else { throw DoPError.unsupported(L10n.text("dff.stereo")) }
                    let ch = try read(data,10)
                    guard ch.number(0,2) == 2, ["SLFT","MLFT"].contains(ch.tag(2)),
                          ["SRGT","MRGT"].contains(ch.tag(6)) else { throw DoPError.unsupported(L10n.text("dff.channels")) }
                    stereo = true
                case (true,"CMPR"):
                    guard !raw, n >= 5 else { throw DoPError.malformed("CMPR") }
                    let codec = try read(data,4).tag(0)
                    guard codec == "DSD " else { throw DoPError.unsupported(L10n.text("dff.compression", "\(codec)")) }
                    raw = true
                case (false,"DST "): throw DoPError.unsupported("DST")
                case (false,"DSD "):
                    guard payload == 0, n > 0, n % 2 == 0, n <= UInt64.max / 4 else { throw DoPError.malformed(L10n.text("dff.data")) }
                    payload = data
                    samples = n * 4
                default: break
                }
                pos = data + n + n % 2
            }
        }
        try walk(16,length,false)
        guard prop, stereo, raw, sampleRate > 0, payload > 0 else { throw DoPError.malformed(L10n.text("dff.missing")) }
    }

    static private let reversed: [UInt8] = (0..<256).map { v in
        (0..<8).reduce(UInt8(0)) { a,b in (a << 1) | UInt8((v >> b) & 1) }
    }

    func seekFrame(_ seconds: Double) throws -> UInt64 {
        guard seconds.isFinite else { throw DoPError.malformed(L10n.text("dsd.seek")) }
        if seconds >= duration { return frames }
        return UInt64(max(0, seconds) * carrier)
    }

    /// Returns at most one DSF block (or 8192 DFF frames). Start a new marker sequence on seek.
    func packet(frame: UInt64, origin: UInt64, limit: Int, layout: DoPLayout) throws -> Data {
        let bytes = try rawFrames(frame: frame, limit: limit)
        return Self.pack(bytes, frame: frame-origin, layout: layout)
    }

    // Each frame carries two chronological MSB-first bytes per channel, left then right.
    func rawFrames(frame: UInt64, limit: Int) throws -> Data {
        guard frame < frames, limit > 0 else { return Data() }
        let offset = frame * 2
        let within = block == 0 ? 0 : Int(offset % UInt64(block))
        let n = min(Int(min(frames - frame, 8192)), limit, block == 0 ? 8192 : (block - within)/2)
        let availableBytes = (samples - 1)/8 + 1
        let count = Int(min(UInt64(n*2), availableBytes-offset))
        let base = block == 0 ? payload + offset*2 : payload + (offset/UInt64(block))*UInt64(2*block) + UInt64(within)
        let left = try read(base, block == 0 ? count*2 : count)
        let right = block == 0 ? Data() : try read(base+UInt64(block),count)
        let remainder = Int(samples % 8)
        func byte(_ i: Int, _ channel: Int) -> UInt8 {
            guard i < count else { return 0x69 }
            let raw = block == 0 ? left[i*2+channel] : (channel == 0 ? left[i] : right[i])
            let value = lsb ? Self.reversed[Int(raw)] : raw
            if remainder != 0 && offset + UInt64(i) == availableBytes-1 {
                let mask = UInt8.max << (8-remainder)
                return (value & mask) | (0x69 & ~mask)
            }
            return value
        }
        var result = Data(count:n*4)
        result.withUnsafeMutableBytes { (dest: UnsafeMutableRawBufferPointer) in
            for f in 0..<n {
                for ch in 0..<2 {
                    dest[f*4+ch*2] = byte(f*2,ch)
                    dest[f*4+ch*2+1] = byte(f*2+1,ch)
                }
            }
        }
        return result
    }

    static func pack(_ bytes: Data, frame: UInt64, layout: DoPLayout) -> Data {
        let n = bytes.count/4
        var result = Data(count:n*2*layout.bytes)
        guard n > 0 else { return result }
        result.withUnsafeMutableBytes { (dest: UnsafeMutableRawBufferPointer) in
            let p = dest.bindMemory(to:UInt8.self).baseAddress!
            bytes.withUnsafeBytes { (src: UnsafeRawBufferPointer) in
                for f in 0..<n {
                    let marker: UInt8 = (frame+UInt64(f)).isMultiple(of:2) ? 0x05 : 0xfa
                    for ch in 0..<2 {
                        let at = 4*f+2*ch
                        layout.write(p+(2*f+ch)*layout.bytes, first:src[at], second:src[at+1], marker:marker)
                    }
                }
            }
        }
        return result
    }
}

/// Built before starting I/O; the audio worker sees one immutable carrier-frame timeline.
final class DSDAlbumSource: RawDSDSource {
    static let maximumSuccessors = 63
    private struct Segment {
        let source: DSDSource
        let origin: UInt64
        let end: UInt64
    }
    private var segments: [Segment]
    let carrier: Double
    private(set) var frames: UInt64
    private(set) var trackFrames: [UInt64]
    var duration: Double { Double(frames) / carrier }

    init(first: DSDSource, start: UInt64) {
        precondition(start <= first.frames)
        carrier = first.carrier
        frames = first.frames - start
        segments = [Segment(source: first, origin: start, end: frames)]
        trackFrames = [frames]
    }

    static func prepare(first: DSDSource, start: UInt64, successors: [Song]) async throws -> DSDAlbumSource {
        let album = DSDAlbumSource(first: first, start: start)
        for song in successors.prefix(maximumSuccessors) {
            try Task.checkCancellation()
            guard song.url.isFileURL, song.isDSD, song.sacd == nil || song.sacd?.area == "stereo",
                  album.frames > 0, album.segments.last?.source.samples.isMultiple(of: 16) == true else { break }
            do {
                let asset: SACDAsset?
                if let track = song.sacd { asset = try await SACD.materialize(track, from: song.url) }
                else { asset = nil }
                let next = try await ExclusiveAudioControl.prepare { try DSDSource(url: asset?.url ?? song.url) }
                guard album.append(next) else { break }
            } catch {
                try Task.checkCancellation()
                // A later track may require PCM. Let its normal playback path handle it.
                NSLog("Muse: DoP continuation unavailable: %@", error.localizedDescription)
                break
            }
        }
        return album
    }

    func append(_ source: DSDSource) -> Bool {
        // A partial carrier word is padded only at stream EOF, never at an album boundary.
        guard frames > 0, segments.last?.source.samples.isMultiple(of: 16) == true,
              source.carrier == carrier, source.frames <= UInt64(Int64.max) - frames else { return false }
        frames += source.frames
        trackFrames.append(source.frames)
        segments.append(Segment(source: source, origin: 0, end: frames))
        return true
    }

    func seekFrame(_ seconds: Double) throws -> UInt64 {
        guard seconds.isFinite else { throw DoPError.malformed(L10n.text("dsd.seek")) }
        return seconds >= duration ? frames : UInt64(max(0, seconds) * carrier)
    }

    func rawFrames(frame: UInt64, limit: Int) throws -> Data {
        guard frame < frames, limit > 0 else { return Data() }
        var lo = 0, hi = segments.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if frame < segments[mid].end { hi = mid } else { lo = mid + 1 }
        }
        let part = segments[lo], start = lo == 0 ? 0 : segments[lo-1].end
        return try part.source.rawFrames(frame: part.origin + (frame - start), limit: limit)
    }

    func packet(frame: UInt64, origin: UInt64, limit: Int, layout: DoPLayout) throws -> Data {
        DSDSource.pack(try rawFrames(frame: frame, limit: limit), frame: frame-origin, layout: layout)
    }
}

/// After the device is primed, only this worker reads the local file. A slow read never
/// holds the FIFO lock or blocks the output pump and its route checks.
final class LocalAudioReadAhead: @unchecked Sendable {
    private let condition = NSCondition()
    private var chunks: [Data] = []
    private var head = 0
    private var offset = 0
    private var count = 0
    private var nextFrame: UInt64
    private var cancelled = false
    private var failure: Error?
    private let bytesPerFrame: Int
    private let rawDSD: Bool
    private let layout: DoPLayout
    var buffered: Int { condition.withLock { count } }

    init(source: any IntegerStreamSource, from start: UInt64, origin: UInt64, layout: DoPLayout) {
        nextFrame = start
        self.layout = layout
        let dsd = source as? any RawDSDSource
        rawDSD = dsd != nil
        bytesPerFrame = dsd == nil ? 2 * layout.bytes : 4
        let capacity = Int(source.carrier) * PCMHead.seconds
        DispatchQueue(label: "Muse.DoP.readAhead", qos: .userInitiated).async { [self] in
            var frame = start
            while frame < source.frames {
                condition.lock()
                while count == capacity && !cancelled { condition.wait() }
                let limit = min(capacity-count, 8192), done = cancelled
                condition.unlock()
                if done { return }
                do {
                    let data = try dsd?.rawFrames(frame: frame, limit: limit)
                        ?? source.packet(frame: frame, origin: origin, limit: limit, layout: layout)
                    guard !data.isEmpty else { throw DoPError.io(L10n.text("dop.unexpectedEOF")) }
                    condition.withLock {
                        if !cancelled { chunks.append(data); count += data.count/bytesPerFrame }
                    }
                    frame += UInt64(data.count/bytesPerFrame)
                } catch {
                    condition.withLock { failure = error }
                    return
                }
            }
        }
    }

    func packet(frame: UInt64, origin: UInt64, limit: Int, layout: DoPLayout) throws -> Data {
        guard layout == self.layout else { throw DoPError.io(L10n.text("dsd.seek")) }
        let raw: Data = try condition.withLock {
            if let failure { throw failure }
            guard frame == nextFrame else { throw DoPError.io(L10n.text("dsd.seek")) }
            guard head < chunks.count else { return Data() }
            let chunk = chunks[head]
            let size = min(limit*bytesPerFrame, chunk.count-offset)
            let bytes = chunk.subdata(in: offset..<offset+size)
            offset += size; count -= size/bytesPerFrame; nextFrame += UInt64(size/bytesPerFrame)
            if offset == chunk.count {
                chunks[head] = Data(); head += 1; offset = 0
                if head >= 64 && head >= chunks.count/2 { chunks.removeFirst(head); head = 0 }
            }
            condition.signal()
            return bytes
        }
        return rawDSD ? DSDSource.pack(raw, frame: frame-origin, layout: layout) : raw
    }

    func stop() { condition.withLock { cancelled = true; condition.signal() } }
}
