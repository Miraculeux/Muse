import Foundation

/// Native ID3v2 reader & writer.
///
/// Supports reading ID3v2.3 and ID3v2.4 text frames, COMM (comment) and APIC
/// (picture). Writes ID3v2.3 with UTF-16 (BOM) encoding for maximum
/// compatibility, regardless of the original tag version.
///
/// The on-disk layout we touch:
///   [optional ID3v2 tag at the start] [audio frames] [optional ID3v1 trailer]
/// We never disturb the audio or the ID3v1 trailer.

enum ID3Error: Error, LocalizedError {
    case truncated
    case writeFailed(String)
    var errorDescription: String? {
        switch self {
        case .truncated: return L10n.text("file.mp3Short")
        case .writeFailed(let s): return L10n.text("file.mp3Write", "\(s)")
        }
    }
}

/// The two operations needed to scan a tag without buffering skipped frames.
protocol ID3TagReader {
    func readData(ofLength length: Int) -> Data
    func seek(toOffset offset: UInt64) throws
}

extension FileHandle: ID3TagReader {}

/// In-memory representation of an MP3 file's ID3v2 tag plus the rest of the
/// file body (audio + optional ID3v1 trailer) preserved verbatim.
struct ID3v2File {
    let url: URL
    /// Frames in iteration order. Frame IDs are normalised to 4-char ASCII
    /// (v2.2 not supported — vanishingly rare).
    var frames: [ID3Frame]
    /// Bytes after the ID3v2 tag (audio + ID3v1 if present).
    var body: Data

    // MARK: Read

    /// Stream the ID3v2 tag header + frames via `FileHandle`. We never load
    /// the audio body during a read (sidebar title prefetch + tag editor
    /// don't need it), so retitling pre-flight on a 500 MB MP3 reads ~tag
    /// size, not the whole file.
    /// Summary reads retain TIT2/TRCK only, seeking past every other frame.
    static func read(_ url: URL, summaryOnly: Bool = false) throws -> ID3v2File {
        let h = try FileHandle(forReadingFrom: url)
        defer { try? h.close() }
        let head = h.readData(ofLength: 10)
        let hasID3 = head.count >= 10
            && head[0] == 0x49 && head[1] == 0x44 && head[2] == 0x33
        guard hasID3 else {
            // No ID3v2 prefix. `body` is intentionally empty here; the only
            // callers that need the body bytes (write paths) construct the
            // file via `parse(_:url:)` on the full data they already have.
            return ID3v2File(url: url, frames: [], body: Data())
        }
        if summaryOnly {
            let fileSize = try h.seekToEnd()
            return try parse(readSummaryTag(handle: h, offset: 0, available: fileSize), url: url)
        }
        let tagSize = Int(syncsafe(head[6], head[7], head[8], head[9]))
        try h.seek(toOffset: 0)
        let tag = h.readData(ofLength: 10 + tagSize)
        guard tag.count == 10 + tagSize else { throw ID3Error.truncated }
        // Reuse the existing parser; the body field will be empty for the
        // file-handle path (parse fills it with everything past the tag).
        return try parse(tag, url: url)
    }

    /// Build a small tag containing only sidebar frames. Embedded-ID3 containers
    /// reuse this reader and the normal parser/decoder, without loading APIC.
    static func readSummaryTag(handle: any ID3TagReader, offset: UInt64,
                               available: UInt64, retaining ids: Set<String> = ["TIT2", "TRCK"]) throws -> Data {
        try Task.checkCancellation()
        guard available >= 10 else { throw ID3Error.truncated }
        try handle.seek(toOffset: offset)
        var head = handle.readData(ofLength: 10)
        guard head.count == 10 else { throw ID3Error.truncated }
        guard head.prefix(3) == Data("ID3".utf8) else { return head }
        let major = head[3]
        let tagSize = Int(syncsafe(head[6], head[7], head[8], head[9]))
        guard UInt64(10 + tagSize) <= available else { throw ID3Error.truncated }
        if major == 3 && head[5] & 0x80 != 0 {
            // v2.3 inserts unsynchronization bytes across the whole tag, so
            // the stored frame lengths cannot be used for file seeks.
            let payload = handle.readData(ofLength: tagSize)
            guard payload.count == tagSize else { throw ID3Error.truncated }
            let parsed = try parse(head + payload, url: URL(fileURLWithPath: "/"))
            try Task.checkCancellation()
            return encodeTag(frames: parsed.frames.filter { ids.contains($0.id) }, padding: 0)
        }
        let end = 10 + tagSize
        var p = 10
        if head[5] & 0x40 != 0, p + 4 <= end {
            let sizeBytes = handle.readData(ofLength: 4)
            guard sizeBytes.count == 4 else { throw ID3Error.truncated }
            p += major >= 4
                ? Int(syncsafe(sizeBytes[0], sizeBytes[1], sizeBytes[2], sizeBytes[3]))
                : Int(beUInt32(sizeBytes, 0)) + 4
        }
        var frames = Data()
        while p + 10 <= end {
            try Task.checkCancellation()
            try handle.seek(toOffset: offset + UInt64(p))
            let header = handle.readData(ofLength: 10)
            guard header.count == 10 else { throw ID3Error.truncated }
            if header[0] == 0 { break }
            let id = String(bytes: header.prefix(4), encoding: .ascii) ?? "????"
            let size = major >= 4
                ? Int(syncsafe(header[4], header[5], header[6], header[7]))
                : Int(beUInt32(header, 4))
            let dataStart = p + 10
            guard dataStart + size <= end else { break }
            if ids.contains(id) {
                let payload = handle.readData(ofLength: size)
                guard payload.count == size else { throw ID3Error.truncated }
                frames.append(header)
                frames.append(payload)
            }
            p = dataStart + size
        }
        // The retained frames keep their original version/encoding. The
        // extended header is omitted, so clear its flag and adjust tag size.
        head[5] &= ~0x40
        let size = frames.count
        head[6] = UInt8((size >> 21) & 0x7F)
        head[7] = UInt8((size >> 14) & 0x7F)
        head[8] = UInt8((size >> 7) & 0x7F)
        head[9] = UInt8(size & 0x7F)
        head.append(frames)
        return head
    }

    static func parse(_ original: Data, url: URL) throws -> ID3v2File {
        var data = original
        guard data.count >= 10 else { throw ID3Error.truncated }
        let hasID3 = data[0] == 0x49 && data[1] == 0x44 && data[2] == 0x33  // "ID3"
        guard hasID3 else {
            // No ID3v2 tag at all — return an empty one and treat the whole file as body.
            return ID3v2File(url: url, frames: [], body: data)
        }
        let major = data[3]
        let _    = data[4]   // revision (ignored)
        let flags = data[5]
        var tagSize = Int(syncsafe(data[6], data[7], data[8], data[9]))
        guard data.count >= 10 + tagSize else { throw ID3Error.truncated }
        let originalEnd = 10 + tagSize
        if major == 3 && flags & 0x80 != 0 {
            let payload = deunsynchronized(data.subdata(in: 10..<originalEnd))
            data = data.prefix(10) + payload
            tagSize = payload.count
        }

        var p = 10
        // Skip extended header if present.
        if flags & 0x40 != 0, p + 4 <= data.count {
            let extSize: Int
            if major >= 4 {
                extSize = Int(syncsafe(data[p], data[p+1], data[p+2], data[p+3]))
            } else {
                extSize = Int(beUInt32(data, p)) + 4 // v2.3 includes the size field
            }
            p += extSize
        }

        let end = 10 + tagSize
        var frames: [ID3Frame] = []
        while p + 10 <= end {
            // A null frame ID indicates start of padding.
            if data[p] == 0 { break }
            let id = String(bytes: data[p..<(p+4)], encoding: .ascii) ?? "????"
            let size: Int
            if major >= 4 {
                size = Int(syncsafe(data[p+4], data[p+5], data[p+6], data[p+7]))
            } else {
                size = Int(beUInt32(data, p+4))
            }
            let formatFlags = data[p + 9]
            let dataStart = p + 10
            guard dataStart + size <= end else { break }
            var frameData = data.subdata(in: dataStart..<(dataStart + size))
            p = dataStart + size
            if major >= 4 {
                // Compressed/encrypted frames cannot be decoded as plain text.
                if formatFlags & 0x0C != 0 { continue }
                if flags & 0x80 != 0 || formatFlags & 0x02 != 0 {
                    frameData = deunsynchronized(frameData)
                }
                let prefix = (formatFlags & 0x40 != 0 ? 1 : 0) + (formatFlags & 0x01 != 0 ? 4 : 0)
                guard frameData.count >= prefix else { continue }
                frameData = Data(frameData.dropFirst(prefix))
            } else {
                if formatFlags & 0xC0 != 0 { continue }
                if formatFlags & 0x20 != 0 {
                    guard !frameData.isEmpty else { continue }
                    frameData = Data(frameData.dropFirst())
                }
            }
            frames.append(ID3Frame(id: id, data: frameData))
        }

        let body = original.subdata(in: originalEnd..<original.count)
        return ID3v2File(url: url, frames: frames, body: body)
    }

    private static func deunsynchronized(_ data: Data) -> Data {
        var output = Data()
        output.reserveCapacity(data.count)
        var previous: UInt8?
        for byte in data {
            if previous != 0xFF || byte != 0 { output.append(byte) }
            previous = byte
        }
        return output
    }

    // MARK: High-level accessors (Vorbis-style keys)

    static let frameByKey: [String: String] = [
        "TITLE":       "TIT2",
        "ARTIST":      "TPE1",
        "ALBUMARTIST": "TPE2",
        "ALBUM":       "TALB",
        "DATE":        "TDRC",   // v2.4 spelling; we also write TYER on v2.3 below
        "GENRE":       "TCON",
        "COMPOSER":    "TCOM",
        "COMMENT":     "COMM",
        // TRACKNUMBER/TRACKTOTAL collapse to "n/total" in TRCK
        // DISCNUMBER/DISCTOTAL collapse to "n/total" in TPOS
    ]

    static let keyByFrame: [String: String] = [
        "TIT2": "TITLE",
        "TPE1": "ARTIST",
        "TPE2": "ALBUMARTIST",
        "TALB": "ALBUM",
        "TDRC": "DATE",
        "TYER": "DATE",
        "TCON": "GENRE",
        "TCOM": "COMPOSER",
        "COMM": "COMMENT",
    ]

    /// Decodes all known frames into Vorbis-style key/value pairs (TRCK/TPOS
    /// split into number/total). Picture frame returned separately.
    func decoded() -> (entries: [(key: String, value: String)], cover: (data: Data, mime: String)?) {
        var out: [(String, String)] = []
        var cover: (Data, String)?
        var coverType: UInt8?

        for f in frames {
            switch f.id {
            case "TXXX":
                if let tag = ID3Frame.decodeTXXX(f.data) { out.append(tag) }
            case "APIC":
                if let pic = ID3Frame.decodeAPIC(f.data),
                   cover == nil || (pic.type == 3 && coverType != 3) {
                    cover = (pic.data, pic.mime)
                    coverType = pic.type
                }
            case "TRCK":
                if let s = ID3Frame.decodeText(f.data) {
                    let (n, t) = splitSlash(s)
                    out.append(("TRACKNUMBER", n))
                    if let t { out.append(("TRACKTOTAL", t)) }
                }
            case "TPOS":
                if let s = ID3Frame.decodeText(f.data) {
                    let (n, t) = splitSlash(s)
                    out.append(("DISCNUMBER", n))
                    if let t { out.append(("DISCTOTAL", t)) }
                }
            case "COMM":
                if let s = ID3Frame.decodeCOMM(f.data) {
                    out.append(("COMMENT", s))
                }
            default:
                if let key = Self.keyByFrame[f.id], let s = ID3Frame.decodeText(f.data) {
                    // Avoid duplicate DATE if both TDRC and TYER exist.
                    if key == "DATE" && out.contains(where: { $0.0 == "DATE" }) { continue }
                    out.append((key, s))
                }
            }
        }
        return (out, cover)
    }

    // MARK: Write

    /// Replaces ID3v2 frames with ones derived from `entries` and `cover`,
    /// then writes the file back. `entries` are Vorbis-style keys; unknown
    /// keys become TXXX user-defined frames.
    ///
    /// Streams the audio body through a `FileHandle` instead of loading the
    /// whole file into memory, so retagging a 500 MB MP3 only does ~100 KB
    /// of metadata IO plus one sequential audio copy.
    static func write(
        url: URL,
        entries: [(key: String, value: String)],
        cover: (data: Data, mime: String)?
    ) throws {
        let bodyOffset = try probeBodyOffset(url)

        // Build frames.
        var newFrames: [ID3Frame] = []

        // Collect track/disc number+total before emitting.
        var trackNum: String?, trackTot: String?
        var discNum: String?, discTot: String?

        for (rawKey, value) in entries {
            let key = rawKey.uppercased()
            guard !value.isEmpty else { continue }
            switch key {
            case "TRACKNUMBER": trackNum = value
            case "TRACKTOTAL":  trackTot = value
            case "DISCNUMBER":  discNum  = value
            case "DISCTOTAL":   discTot  = value
            case "COMMENT":
                newFrames.append(ID3Frame(id: "COMM", data: ID3Frame.encodeCOMM(value)))
            case "DATE":
                // Write both TYER and TDRC for compatibility.
                newFrames.append(ID3Frame(id: "TYER", data: ID3Frame.encodeText(value)))
                newFrames.append(ID3Frame(id: "TDRC", data: ID3Frame.encodeText(value)))
            default:
                if let frameId = frameByKey[key] {
                    newFrames.append(ID3Frame(id: frameId, data: ID3Frame.encodeText(value)))
                } else {
                    // Unknown standard key -> TXXX user-defined text frame.
                    newFrames.append(ID3Frame(id: "TXXX", data: ID3Frame.encodeTXXX(description: key, value: value)))
                }
            }
        }
        if let trackNum {
            let s = trackTot.map { "\(trackNum)/\($0)" } ?? trackNum
            newFrames.append(ID3Frame(id: "TRCK", data: ID3Frame.encodeText(s)))
        }
        if let discNum {
            let s = discTot.map { "\(discNum)/\($0)" } ?? discNum
            newFrames.append(ID3Frame(id: "TPOS", data: ID3Frame.encodeText(s)))
        }
        if let cover {
            newFrames.append(ID3Frame(id: "APIC", data: ID3Frame.encodeAPIC(data: cover.data, mime: cover.mime)))
        }

        // Try in-place patch first: if the new tag (with generous padding)
        // fits inside the slot the old tag occupied (`bodyOffset` bytes
        // before the audio frames), we can just overwrite those bytes via
        // `FileHandle` and skip the multi-GB audio rewrite entirely. We
        // also generously bump the default padding to 64 KiB so subsequent
        // small edits (cover swap, title tweak, …) keep hitting this path.
        let defaultPadding = 64 * 1024
        let preferredTag = encodeTag(frames: newFrames, padding: defaultPadding)
        if bodyOffset > 0, preferredTag.count <= bodyOffset {
            // Pad to exactly `bodyOffset` so the on-disk offset is unchanged.
            let extraPadding = bodyOffset - preferredTag.count
            let tag = encodeTag(frames: newFrames, padding: defaultPadding + extraPadding)
            precondition(tag.count == bodyOffset, "in-place ID3 tag must match slot size")
            do {
                let h = try FileHandle(forUpdating: url)
                defer { try? h.close() }
                try h.seek(toOffset: 0)
                try h.write(contentsOf: tag)
            } catch {
                throw ID3Error.writeFailed(error.localizedDescription)
            }
            return
        }

        // Fall back to a full rewrite — but stamp 64 KiB of padding so the
        // *next* edit will land in the in-place path above.
        let tag = preferredTag

        let totalSize = try IOStreaming.fileSize(of: url)
        let bodyBytes = totalSize > UInt64(bodyOffset) ? totalSize - UInt64(bodyOffset) : 0

        do {
            try IOStreaming.writeAtomically(to: url) { tmpURL in
                let dest = try FileHandle(forWritingTo: tmpURL)
                defer { try? dest.close() }
                try dest.write(contentsOf: tag)

                if bodyBytes > 0 {
                    let src = try FileHandle(forReadingFrom: url)
                    defer { try? src.close() }
                    try src.seek(toOffset: UInt64(bodyOffset))
                    try IOStreaming.stream(from: src, into: dest, byteCount: bodyBytes)
                }
            }
        } catch {
            throw ID3Error.writeFailed(error.localizedDescription)
        }
    }

    /// Returns the byte offset where the audio body begins, by reading only
    /// the 10-byte ID3v2 header (if any). For files without an ID3v2 prefix
    /// the body starts at offset 0.
    private static func probeBodyOffset(_ url: URL) throws -> Int {
        let h = try FileHandle(forReadingFrom: url)
        defer { try? h.close() }
        let header = try h.read(upToCount: 10) ?? Data()
        guard header.count >= 10,
              header[0] == 0x49, header[1] == 0x44, header[2] == 0x33
        else { return 0 }
        let major = header[3]
        let flags = header[5]
        let tagSize = Int(header[6] & 0x7F) << 21
            | Int(header[7] & 0x7F) << 14
            | Int(header[8] & 0x7F) << 7
            | Int(header[9] & 0x7F)
        // Bit 4 of flags indicates a 10-byte footer in ID3v2.4.
        let footer = (major >= 4 && (flags & 0x10) != 0) ? 10 : 0
        let offset = 10 + tagSize + footer
        guard UInt64(offset) <= (try h.seekToEnd()) else { throw ID3Error.truncated }
        return offset
    }

    /// Encodes an ID3v2.3 tag (header + frames + padding).
    static func encodeTag(frames: [ID3Frame], padding: Int) -> Data {
        var framesData = Data()
        for f in frames {
            // v2.3 frame: 4-byte ID + 4-byte BE size (NOT syncsafe) + 2 flags + data
            framesData.append(Data(f.id.utf8))
            framesData.append(beUInt32Bytes(UInt32(f.data.count)))
            framesData.append(contentsOf: [0x00, 0x00])
            framesData.append(f.data)
        }
        let totalContent = framesData.count + padding
        var out = Data()
        out.append(contentsOf: [0x49, 0x44, 0x33])  // "ID3"
        out.append(contentsOf: [0x03, 0x00])        // v2.3.0
        out.append(0x00)                            // flags
        out.append(syncsafeBytes(UInt32(totalContent)))
        out.append(framesData)
        out.append(Data(count: padding))
        return out
    }
}

// MARK: - Frame

struct ID3Frame {
    let id: String   // 4-char ASCII
    let data: Data

    // MARK: Decoders

    /// Decodes a text-information frame ("T***"), honouring its encoding byte.
    static func decodeText(_ d: Data) -> String? {
        guard !d.isEmpty else { return nil }
        let enc = d[d.startIndex]
        let payload = d.dropFirst()
        let raw = decodeString(payload, encoding: enc) ?? ""
        // Some encoders embed multiple values separated by NUL.
        return raw.split(separator: "\0").first.map(String.init) ?? raw
    }

    static func decodeCOMM(_ d: Data) -> String? {
        guard d.count >= 5 else { return nil }
        let enc = d[d.startIndex]
        // Skip 3-byte language code.
        var p = d.startIndex + 4
        // Short description (terminated string in `enc`)
        let (_, after) = readTerminatedString(d, from: p, encoding: enc)
        p = after
        guard p <= d.endIndex else { return nil }
        let raw = decodeString(d.subdata(in: p..<d.endIndex), encoding: enc) ?? ""
        // Trim trailing null terminators that some encoders leave in the payload.
        return raw.trimmingCharacters(in: CharacterSet(charactersIn: "\0"))
    }

    static func decodeTXXX(_ d: Data) -> (String, String)? {
        guard let encoding = d.first else { return nil }
        let (key, after) = readTerminatedString(d, from: d.startIndex + 1, encoding: encoding)
        guard !key.isEmpty, after < d.endIndex,
              let value = decodeString(d.subdata(in: after..<d.endIndex), encoding: encoding)
        else { return nil }
        return (key.uppercased(), value.trimmingCharacters(in: CharacterSet(charactersIn: "\0")))
    }

    static func decodeAPIC(_ d: Data) -> (data: Data, mime: String, type: UInt8)? {
        guard d.count >= 4 else { return nil }
        let enc = d[d.startIndex]
        var p = d.startIndex + 1
        // MIME (latin-1, null-terminated)
        guard let nul = d[p..<d.endIndex].firstIndex(of: 0) else { return nil }
        let mime = String(data: d.subdata(in: p..<nul), encoding: .isoLatin1) ?? ""
        p = nul + 1
        guard p < d.endIndex else { return nil }
        let picType = d[p]
        p += 1
        let (_, after) = readTerminatedString(d, from: p, encoding: enc)
        p = after
        guard p <= d.endIndex else { return nil }
        return (d.subdata(in: p..<d.endIndex), mime, picType)
    }

    // MARK: Encoders (we always write encoding 1 = UTF-16 with BOM)

    static func encodeText(_ s: String) -> Data {
        var d = Data()
        d.append(0x01)                       // encoding
        d.append(utf16WithBOM(s))
        return d
    }

    static func encodeCOMM(_ s: String) -> Data {
        var d = Data()
        d.append(0x01)                       // encoding
        d.append(contentsOf: [0x65, 0x6E, 0x67]) // "eng" language
        d.append(utf16WithBOM(""))           // empty short description (with BOM + terminator)
        d.append(utf16WithBOM(s))
        return d
    }

    static func encodeTXXX(description: String, value: String) -> Data {
        var d = Data()
        d.append(0x01)
        d.append(utf16WithBOM(description))
        d.append(utf16WithBOM(value))
        return d
    }

    static func encodeAPIC(data: Data, mime: String) -> Data {
        // ID3v2.3 APIC layout per spec:
        //   <text encoding>     1 byte
        //   <MIME type>         text string $00       (always ASCII / latin-1)
        //   <picture type>      1 byte
        //   <description>       text string $00 (00)  (terminator depends on enc)
        //   <picture data>      binary
        //
        // We deliberately use encoding 0x00 (ISO-8859-1) with an empty
        // description (just the single null terminator). Many embedded
        // players (Sony Walkman / Hi-Res Player firmware in particular)
        // have buggy ID3v2 parsers that refuse APIC frames whose
        // description encoding is 0x01 (UTF-16) — even when the description
        // payload is just the BOM + null. The description text is never
        // displayed by any sane player; using encoding 0 here matches what
        // foobar2000 / Mp3tag / dBpoweramp emit and is the maximum-
        // compatibility choice.
        var d = Data()
        d.append(0x00)                       // encoding: ISO-8859-1
        d.append(Data(mime.utf8))            // MIME (ASCII)
        d.append(0x00)                       // mime null terminator
        d.append(0x03)                       // picture type: front cover
        d.append(0x00)                       // empty description + single null
        d.append(data)
        return d
    }
}

// MARK: - Helpers

private func syncsafe(_ b0: UInt8, _ b1: UInt8, _ b2: UInt8, _ b3: UInt8) -> UInt32 {
    UInt32(b0 & 0x7F) << 21 | UInt32(b1 & 0x7F) << 14 | UInt32(b2 & 0x7F) << 7 | UInt32(b3 & 0x7F)
}

private func syncsafeBytes(_ v: UInt32) -> Data {
    Data([
        UInt8((v >> 21) & 0x7F),
        UInt8((v >> 14) & 0x7F),
        UInt8((v >> 7)  & 0x7F),
        UInt8(v & 0x7F)
    ])
}

private func beUInt32(_ d: Data, _ p: Int) -> UInt32 {
    UInt32(d[p]) << 24 | UInt32(d[p+1]) << 16 | UInt32(d[p+2]) << 8 | UInt32(d[p+3])
}

private func beUInt32Bytes(_ v: UInt32) -> Data {
    Data([
        UInt8((v >> 24) & 0xFF),
        UInt8((v >> 16) & 0xFF),
        UInt8((v >> 8)  & 0xFF),
        UInt8(v & 0xFF)
    ])
}

private func splitSlash(_ s: String) -> (String, String?) {
    if let i = s.firstIndex(of: "/") {
        return (String(s[..<i]), String(s[s.index(after: i)...]))
    }
    return (s, nil)
}

private func utf16WithBOM(_ s: String) -> Data {
    var d = Data([0xFF, 0xFE])  // little-endian BOM
    for u in s.utf16 {
        d.append(UInt8(u & 0xFF))
        d.append(UInt8((u >> 8) & 0xFF))
    }
    // Null terminator (2 bytes for UTF-16).
    d.append(contentsOf: [0x00, 0x00])
    return d
}

private func decodeString(_ d: Data, encoding: UInt8) -> String? {
    switch encoding {
    case 0:
        return String(data: d, encoding: .isoLatin1)
    case 1:
        // UTF-16 with BOM
        if d.count >= 2 {
            let bom = (d[d.startIndex], d[d.startIndex + 1])
            let payload = d.dropFirst(2)
            if bom == (0xFF, 0xFE) {
                return String(data: payload, encoding: .utf16LittleEndian)
            } else if bom == (0xFE, 0xFF) {
                return String(data: payload, encoding: .utf16BigEndian)
            }
        }
        return String(data: d, encoding: .utf16)
    case 2:
        return String(data: d, encoding: .utf16BigEndian)
    case 3:
        return String(data: d, encoding: .utf8)
    default:
        return String(data: d, encoding: .isoLatin1)
    }
}

/// Reads a string up to (and including) its null terminator from `data` starting at `from`.
/// Returns the decoded string and the index just past the terminator.
private func readTerminatedString(_ data: Data, from start: Int, encoding: UInt8) -> (String, Int) {
    if encoding == 1 || encoding == 2 {
        var p = start
        while p + 1 < data.endIndex {
            if data[p] == 0 && data[p+1] == 0 { break }
            p += 2
        }
        let s = decodeString(data.subdata(in: start..<p), encoding: encoding) ?? ""
        return (s, min(p + 2, data.endIndex))
    } else {
        var p = start
        while p < data.endIndex && data[p] != 0 { p += 1 }
        let s = decodeString(data.subdata(in: start..<p), encoding: encoding) ?? ""
        return (s, min(p + 1, data.endIndex))
    }
}
