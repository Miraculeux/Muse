import Foundation

/// Native FLAC metadata reader & writer.
///
/// FLAC stream layout:
///   "fLaC" (4 bytes) | metadata blocks | audio frames
///
/// Each metadata block:
///   1 byte  : <last(1)><type(7)>
///   3 bytes : data length (BE)
///   N bytes : data
///
/// Block types we care about:
///   0 = STREAMINFO  (mandatory, first)
///   4 = VORBIS_COMMENT
///   6 = PICTURE
///
/// Vorbis comment encoding is little-endian (per Vorbis spec), unlike the
/// surrounding FLAC framing which is big-endian.
enum FlacError: Error, LocalizedError {
    case notFlac
    case truncated
    case invalidVorbisComment
    case writeFailed(String)

    var errorDescription: String? {
        switch self {
        case .notFlac: return L10n.text("file.flacInvalid")
        case .truncated: return L10n.text("file.flacShort")
        case .invalidVorbisComment: return L10n.text("file.flacTags")
        case .writeFailed(let s): return L10n.text("file.flacWrite", "\(s)")
        }
    }
}

struct FlacBlock {
    var isLast: Bool
    var type: UInt8        // 0..126, 127 reserved
    var data: Data
}

enum FlacBlockType {
    static let streamInfo:    UInt8 = 0
    static let padding:       UInt8 = 1
    static let application:   UInt8 = 2
    static let seekTable:     UInt8 = 3
    static let vorbisComment: UInt8 = 4
    static let cueSheet:      UInt8 = 5
    static let picture:       UInt8 = 6
}

struct FlacFile {
    let url: URL
    var blocks: [FlacBlock]
    /// Offset in the file where the audio frames begin (right after the last metadata block).
    var audioOffset: Int
    /// Optional ID3v2 tag bytes that appear before the `fLaC` marker. Some
    /// taggers prepend an ID3v2 tag to FLAC files; we preserve this prefix
    /// verbatim on write so existing data is not lost.
    var id3Prefix: Data = Data()

    // MARK: Reading

    /// Stream the FLAC metadata area via `FileHandle` so opening a folder
    /// of multi-hundred-MB FLACs on a slow external/network volume only
    /// reads ~a few KB per file (or up to the size of an embedded cover).
    /// `Data(contentsOf:, .mappedIfSafe)` silently falls back to a full
    /// file copy on non-local volumes, which made sidebar title precompute
    /// O(album_bytes) instead of O(metadata_bytes).
    /// Summary reads retain STREAMINFO and Vorbis comments and seek past all other blocks;
    /// the resulting partial model is for reading, not rewriting the file.
    static func read(_ url: URL, summaryOnly: Bool = false) throws -> FlacFile {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let fileSize = summaryOnly ? try handle.seekToEnd() : 0
        if summaryOnly { try handle.seek(toOffset: 0) }

        // Optional ID3v2 prefix: peek 10 bytes, parse syncsafe size, then
        // read the whole tag back in (we preserve it verbatim on write).
        var prefix = Data()
        var startOffset = 0
        let head = handle.readData(ofLength: 10)
        if head.count >= 10, head[0] == 0x49, head[1] == 0x44, head[2] == 0x33 {
            let flags = head[5]
            let tagSize = Int(head[6] & 0x7F) << 21
                | Int(head[7] & 0x7F) << 14
                | Int(head[8] & 0x7F) << 7
                | Int(head[9] & 0x7F)
            let footer = (flags & 0x10) != 0 ? 10 : 0
            let totalID3 = 10 + tagSize + footer
            if summaryOnly {
                guard UInt64(totalID3) <= fileSize else { throw FlacError.truncated }
                try handle.seek(toOffset: UInt64(totalID3))
            } else {
                try handle.seek(toOffset: 0)
                prefix = handle.readData(ofLength: totalID3)
                guard prefix.count == totalID3 else { throw FlacError.truncated }
            }
            startOffset = totalID3
        } else {
            try handle.seek(toOffset: UInt64(startOffset))
        }

        let marker = handle.readData(ofLength: 4)
        guard marker.count == 4,
              marker[0] == 0x66, marker[1] == 0x4C,
              marker[2] == 0x61, marker[3] == 0x43
        else { throw FlacError.notFlac }

        var blocks: [FlacBlock] = []
        var p = startOffset + 4
        while true {
            if summaryOnly { try Task.checkCancellation() }
            let header = handle.readData(ofLength: 4)
            guard header.count == 4 else { throw FlacError.truncated }
            let isLast = (header[0] & 0x80) != 0
            let type = header[0] & 0x7F
            let len = (Int(header[1]) << 16) | (Int(header[2]) << 8) | Int(header[3])
            p += 4
            if summaryOnly && type != FlacBlockType.vorbisComment && type != FlacBlockType.streamInfo {
                guard UInt64(p + len) <= fileSize else { throw FlacError.truncated }
                try handle.seek(toOffset: UInt64(p + len))
            } else {
                let body = handle.readData(ofLength: len)
                guard body.count == len else { throw FlacError.truncated }
                blocks.append(FlacBlock(isLast: isLast, type: type, data: body))
            }
            p += len
            if isLast { break }
        }
        return FlacFile(url: url, blocks: blocks, audioOffset: p, id3Prefix: prefix)
    }

    /// Parse a FLAC file from an in-memory `Data` buffer. Retained for tests
    /// and the few code paths that already have the full bytes in memory.
    static func parse(_ data: Data, url: URL) throws -> FlacFile {
        var prefix = Data()
        var startOffset = 0

        // Skip an optional ID3v2 prefix ("ID3" + 2 version + 1 flags + 4 syncsafe size).
        if data.count >= 10,
           data[0] == 0x49, data[1] == 0x44, data[2] == 0x33 {
            let flags = data[5]
            let tagSize = Int(data[6] & 0x7F) << 21
                | Int(data[7] & 0x7F) << 14
                | Int(data[8] & 0x7F) << 7
                | Int(data[9] & 0x7F)
            // Bit 4 of flags indicates a 10-byte footer (ID3v2.4).
            let footer = (flags & 0x10) != 0 ? 10 : 0
            let totalID3 = 10 + tagSize + footer
            guard totalID3 <= data.count else { throw FlacError.truncated }
            prefix = data.subdata(in: 0..<totalID3)
            startOffset = totalID3
        }

        guard startOffset + 4 <= data.count,
              data[startOffset] == 0x66,
              data[startOffset + 1] == 0x4C,
              data[startOffset + 2] == 0x61,
              data[startOffset + 3] == 0x43
        else { throw FlacError.notFlac }

        var blocks: [FlacBlock] = []
        var p = startOffset + 4
        while true {
            guard p + 4 <= data.count else { throw FlacError.truncated }
            let header = data[p]
            let isLast = (header & 0x80) != 0
            let type = header & 0x7F
            let len = (Int(data[p+1]) << 16) | (Int(data[p+2]) << 8) | Int(data[p+3])
            p += 4
            guard p + len <= data.count else { throw FlacError.truncated }
            blocks.append(FlacBlock(isLast: isLast, type: type, data: data.subdata(in: p..<(p+len))))
            p += len
            if isLast { break }
        }
        return FlacFile(url: url, blocks: blocks, audioOffset: p, id3Prefix: prefix)
    }

    // MARK: Vorbis comment

    var vorbisCommentBlockIndex: Int? {
        blocks.firstIndex { $0.type == FlacBlockType.vorbisComment }
    }

    var vorbisComment: VorbisComment {
        get {
            guard let i = vorbisCommentBlockIndex,
                  let vc = try? VorbisComment.decode(blocks[i].data)
            else { return VorbisComment(vendor: "MediaTagger", entries: []) }
            return vc
        }
    }

    mutating func setVorbisComment(_ vc: VorbisComment) {
        let encoded = vc.encode()
        if let i = vorbisCommentBlockIndex {
            blocks[i].data = encoded
        } else {
            // STREAMINFO must remain first; encoding repairs last-block flags.
            let newBlock = FlacBlock(isLast: false, type: FlacBlockType.vorbisComment, data: encoded)
            blocks.append(newBlock)
        }
    }

    // MARK: Picture

    /// Returns the front-cover (type 3) PICTURE block if present,
    /// otherwise falls back to the first decodable picture block.
    var firstPicture: FlacPicture? {
        var fallback: FlacPicture?
        for b in blocks where b.type == FlacBlockType.picture {
            guard let pic = try? FlacPicture.decode(b.data) else { continue }
            if pic.pictureType == 3 { return pic }
            if fallback == nil { fallback = pic }
        }
        return fallback
    }

    mutating func setFrontCover(_ picture: FlacPicture?) {
        // Replace all PICTURE blocks with a single front cover for maximum compatibility.
        blocks.removeAll { $0.type == FlacBlockType.picture }
        if let picture {
            let data = picture.encode()
            blocks.append(FlacBlock(isLast: false, type: FlacBlockType.picture, data: data))
        }
    }

    // MARK: Writing

    /// Serialise blocks back to a `Data` of header+blocks (without audio frames),
    /// fixing the last-block flag and padding the metadata area to minimise
    /// rewriting of audio data when possible.
    ///
    /// Default padding is **256 KiB**: large enough to absorb a typical embedded
    /// cover (~50–500 KB JPEG) plus future tag tweaks in-place, so a single
    /// audio-body rewrite happens at most once per file. Cost on disk is
    /// negligible compared to multi-MB audio bodies, and FLAC players ignore
    /// padding bytes entirely.
    func encodeMetadataArea(targetSize: Int? = nil) throws -> Data {
        var normalized = blocks
        // Rebuild padding in blocks no larger than the 24-bit length limit.
        normalized.removeAll { $0.type == FlacBlockType.padding }
        for i in normalized.indices { normalized[i].isLast = false }

        var body = Data()
        for b in normalized {
            guard b.data.count <= 0xFF_FFFF else {
                throw FlacError.writeFailed("Metadata block exceeds the FLAC size limit")
            }
            body.append(encodeBlockHeader(isLast: false, type: b.type, length: b.data.count))
            body.append(b.data)
        }
        let nonPaddingSize = body.count
        let target = targetSize ?? (nonPaddingSize + 4 + 256 * 1024)
        var paddingSize = max(4, target - nonPaddingSize)
        while paddingSize > 0 {
            var blockSize = min(paddingSize, 0xFF_FFFF + 4)
            if paddingSize > blockSize && paddingSize - blockSize < 4 {
                blockSize -= 4 - (paddingSize - blockSize)
            }
            body.append(encodeBlockHeader(isLast: blockSize == paddingSize,
                                          type: FlacBlockType.padding, length: blockSize - 4))
            body.append(Data(count: blockSize - 4))
            paddingSize -= blockSize
        }
        return body
    }

    private func encodeBlockHeader(isLast: Bool, type: UInt8, length: Int) -> Data {
        var d = Data(count: 4)
        d[0] = (isLast ? 0x80 : 0x00) | (type & 0x7F)
        d[1] = UInt8((length >> 16) & 0xFF)
        d[2] = UInt8((length >> 8) & 0xFF)
        d[3] = UInt8(length & 0xFF)
        return d
    }

    /// Writes the file in-place. If the new metadata area fits within the
    /// existing one (using padding), we patch the metadata bytes directly
    /// via `FileHandle.seek` so multi-GB FLACs don't get rewritten just to
    /// retitle a track. Otherwise we stream the audio frames into a new
    /// temp file alongside the new header and atomically swap it in.
    func write() throws {
        let prefixLen = id3Prefix.count
        let originalMetadataLen = audioOffset - prefixLen - 4 // excluding ID3v2 prefix and "fLaC"

        // Try to fit into existing metadata area: patch bytes in place.
        let inPlace = try encodeMetadataArea(targetSize: originalMetadataLen)
        if inPlace.count == originalMetadataLen {
            let h = try FileHandle(forUpdating: url)
            defer { try? h.close() }
            try h.seek(toOffset: UInt64(prefixLen + 4))
            try h.write(contentsOf: inPlace)
            return
        }

        // Otherwise rewrite: stream audio frames into a temp file.
        let area = try encodeMetadataArea()
        let fileSize = try IOStreaming.fileSize(of: url)
        let audioBytes = fileSize > UInt64(audioOffset) ? fileSize - UInt64(audioOffset) : 0

        try IOStreaming.writeAtomically(to: url) { tmpURL in
            let dest = try FileHandle(forWritingTo: tmpURL)
            defer { try? dest.close() }
            if prefixLen > 0 { try dest.write(contentsOf: id3Prefix) }
            try dest.write(contentsOf: Data([0x66, 0x4C, 0x61, 0x43]))
            try dest.write(contentsOf: area)

            let src = try FileHandle(forReadingFrom: url)
            defer { try? src.close() }
            try src.seek(toOffset: UInt64(audioOffset))
            if audioBytes > 0 {
                try IOStreaming.stream(from: src, into: dest, byteCount: audioBytes)
            }
        }
    }
}

// MARK: - VorbisComment

struct VorbisComment {
    var vendor: String
    var entries: [(key: String, value: String)]

    static func decode(_ data: Data) throws -> VorbisComment {
        var r = LittleEndianReader(data)
        guard let vendorLen = r.readU32() else { throw FlacError.invalidVorbisComment }
        guard let vendorBytes = r.read(Int(vendorLen)) else { throw FlacError.invalidVorbisComment }
        let vendor = String(data: vendorBytes, encoding: .utf8) ?? ""
        guard let count = r.readU32() else { throw FlacError.invalidVorbisComment }
        guard Int(count) <= (data.endIndex - r.pos) / 4 else { throw FlacError.invalidVorbisComment }
        var entries: [(String, String)] = []
        entries.reserveCapacity(Int(count))
        for _ in 0..<count {
            guard let len = r.readU32(), let bytes = r.read(Int(len)) else {
                throw FlacError.invalidVorbisComment
            }
            let s = String(data: bytes, encoding: .utf8) ?? ""
            if let eq = s.firstIndex(of: "=") {
                let key = String(s[..<eq]).uppercased()
                let value = String(s[s.index(after: eq)...])
                entries.append((key, value))
            } else {
                entries.append((s.uppercased(), ""))
            }
        }
        return VorbisComment(vendor: vendor, entries: entries)
    }

    func encode() -> Data {
        var out = Data()
        let vendorBytes = Data(vendor.utf8)
        out.append(le32(UInt32(vendorBytes.count)))
        out.append(vendorBytes)
        out.append(le32(UInt32(entries.count)))
        for (k, v) in entries {
            let line = "\(k)=\(v)"
            let lb = Data(line.utf8)
            out.append(le32(UInt32(lb.count)))
            out.append(lb)
        }
        return out
    }

    private func le32(_ v: UInt32) -> Data {
        var le = v.littleEndian
        return Data(bytes: &le, count: 4)
    }
}

// MARK: - PICTURE block

struct FlacPicture {
    var pictureType: UInt32  // 3 = front cover
    var mimeType: String
    var description: String
    var width: UInt32
    var height: UInt32
    var depth: UInt32
    var colors: UInt32
    var data: Data

    static func decode(_ d: Data) throws -> FlacPicture {
        var r = BigEndianReader(d)
        guard let type = r.readU32(),
              let mimeLen = r.readU32(),
              let mimeBytes = r.read(Int(mimeLen)),
              let descLen = r.readU32(),
              let descBytes = r.read(Int(descLen)),
              let w = r.readU32(),
              let h = r.readU32(),
              let depth = r.readU32(),
              let colors = r.readU32(),
              let dataLen = r.readU32(),
              let img = r.read(Int(dataLen))
        else { throw FlacError.invalidVorbisComment }
        return FlacPicture(
            pictureType: type,
            mimeType: String(data: mimeBytes, encoding: .ascii) ?? "",
            description: String(data: descBytes, encoding: .utf8) ?? "",
            width: w, height: h, depth: depth, colors: colors,
            data: img
        )
    }

    func encode() -> Data {
        var out = Data()
        out.append(be32(pictureType))
        let mime = Data(mimeType.utf8)
        out.append(be32(UInt32(mime.count)))
        out.append(mime)
        let desc = Data(description.utf8)
        out.append(be32(UInt32(desc.count)))
        out.append(desc)
        out.append(be32(width))
        out.append(be32(height))
        out.append(be32(depth))
        out.append(be32(colors))
        out.append(be32(UInt32(data.count)))
        out.append(data)
        return out
    }

    private func be32(_ v: UInt32) -> Data {
        var be = v.bigEndian
        return Data(bytes: &be, count: 4)
    }
}

// MARK: - Readers

private struct LittleEndianReader {
    let data: Data
    var pos: Int = 0
    init(_ d: Data) { self.data = d; self.pos = d.startIndex }

    mutating func read(_ n: Int) -> Data? {
        guard pos + n <= data.endIndex else { return nil }
        let slice = data.subdata(in: pos..<(pos + n))
        pos += n
        return slice
    }
    mutating func readU32() -> UInt32? {
        guard let b = read(4) else { return nil }
        return b.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }.littleEndian
    }
}

private struct BigEndianReader {
    let data: Data
    var pos: Int = 0
    init(_ d: Data) { self.data = d; self.pos = d.startIndex }

    mutating func read(_ n: Int) -> Data? {
        guard pos + n <= data.endIndex else { return nil }
        let slice = data.subdata(in: pos..<(pos + n))
        pos += n
        return slice
    }
    mutating func readU32() -> UInt32? {
        guard let b = read(4) else { return nil }
        let v = b.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        return UInt32(bigEndian: v)
    }
}
