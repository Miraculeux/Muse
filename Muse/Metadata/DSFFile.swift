import Foundation

/// Native DSF (DSD Stream File) tag reader & writer.
///
/// Layout per Sony's DSF spec:
///   DSD chunk  (28 bytes):
///     [0..4)   "DSD "
///     [4..12)  chunk size (LE u64) = 28
///     [12..20) total file size (LE u64)
///     [20..28) metadata pointer (LE u64) — file offset of ID3v2 tag, or 0
///   fmt chunk  (52 bytes):  "fmt " + size + format/sample-rate/etc.
///   data chunk (variable):  "data" + size + DSD samples
///   [optional ID3v2 tag at file end, located by metadataPointer]
///
/// We never touch the audio. On write we (re)build the ID3v2 tag via the
/// existing MP3 writer code, append it after the data chunk, and patch the
/// DSD chunk's `total file size` and `metadata pointer` fields.
enum DSFError: Error, LocalizedError {
    case notDSF
    case truncated
    var errorDescription: String? {
        switch self {
        case .notDSF:     return L10n.text("file.dsfInvalid")
        case .truncated:  return L10n.text("file.dsfShort")
        }
    }
}

struct DSFFile {

    let url: URL
    /// Embedded ID3v2 tag (if any); summary reads retain title/track frames only.
    let id3Tag: Data?
    /// Stream-level audio properties read from the DSD/fmt chunks.
    let techInfo: MediaTechnicalInfo

    // MARK: - Read

    /// Read the embedded ID3v2 tag from a DSF file.
    ///
    /// Streams via `FileHandle` so we never pay a multi-GB mmap (or full
    /// file copy on network volumes) for a DSD album just to fetch a few
    /// KB of ID3 tag. Total bytes read: 80-byte DSD+fmt header + tag body.
    static func read(_ url: URL, summaryOnly: Bool = false) throws -> DSFFile {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        let fileSize = (try? handle.seekToEnd()) ?? 0
        try handle.seek(toOffset: 0)

        // 28-byte DSD chunk + 52-byte fmt chunk = 80 bytes total.
        let header = handle.readData(ofLength: 80)
        guard header.count >= 28,
              header[0] == 0x44, header[1] == 0x53,
              header[2] == 0x44, header[3] == 0x20
        else { throw DSFError.notDSF }                              // "DSD "

        let metaPtr = leU64(header, 20)

        // Parse fmt chunk for tech info (best-effort — missing/short header
        // is not fatal, we just return whatever fields we managed to read).
        var tech = MediaTechnicalInfo()
        tech.container = "DSF"
        tech.codec = "DSD"
        tech.isDSD = true
        if header.count >= 80,
           header[28] == 0x66, header[29] == 0x6D,
           header[30] == 0x74, header[31] == 0x20 {              // "fmt "
            // The fmt payload starts at 40; channel type precedes channel count.
            let channelNum  = leU32(header, 52)
            let sampleFreq  = leU32(header, 56)
            let sampleCount = leU64(header, 64)
            tech.channels = Int(channelNum)
            tech.sampleRate = Double(sampleFreq)
            // DSF's bits-per-sample field encodes bit order (1 = LSB, 8 = MSB).
            tech.bitsPerSample = 1
            if sampleFreq > 0 {
                tech.durationSeconds = Double(sampleCount) / Double(sampleFreq)
            }
            if sampleFreq > 0 && channelNum > 0 {
                tech.bitrate = Double(sampleFreq) * Double(channelNum)
            }
        }

        guard metaPtr > 0, metaPtr < fileSize else {
            return DSFFile(url: url, id3Tag: nil, techInfo: tech)
        }
        if summaryOnly {
            let blob = try? ID3v2File.readSummaryTag(
                handle: handle, offset: metaPtr, available: fileSize - metaPtr)
            try Task.checkCancellation()
            return DSFFile(url: url, id3Tag: blob, techInfo: tech)
        }
        try handle.seek(toOffset: metaPtr)
        let blob = handle.readData(ofLength: Int(fileSize - metaPtr))
        return DSFFile(url: url, id3Tag: blob, techInfo: tech)
    }

    /// Decode embedded ID3v2 tag (if any) into Vorbis-style entries + cover.
    func decoded() -> (entries: [(key: String, value: String)],
                       cover: (data: Data, mime: String)?) {
        guard let blob = id3Tag,
              let parsed = try? ID3v2File.parse(blob, url: url)
        else { return ([], nil) }
        return parsed.decoded()
    }

    // MARK: - Write

    /// Patch the embedded ID3v2 tag in-place. DSF stores the tag at the end
    /// of the file with its offset recorded in the 28-byte DSD chunk header
    /// (`metadataPointer` at bytes 20..28). We therefore:
    ///   1. Open the file for updating (no temp-file rewrite).
    ///   2. Truncate at the existing `bodyEnd` (= offset of old tag, or EOF).
    ///   3. Append the new tag.
    ///   4. Patch `totalFileSize` + `metadataPointer` in the DSD header.
    ///
    /// Net IO for a 600 MB DSD album is now ~a few KB instead of 1.2 GB,
    /// and the audio bytes are never read or written. The same approach is
    /// used by foobar2000 / dBpoweramp.
    static func write(url: URL,
                      entries: [(key: String, value: String)],
                      cover: (data: Data, mime: String)?) throws {
        let h = try FileHandle(forUpdating: url)
        defer { try? h.close() }

        try h.seek(toOffset: 0)
        var header = h.readData(ofLength: 28)
        guard header.count == 28,
              header[0] == 0x44, header[1] == 0x53,
              header[2] == 0x44, header[3] == 0x20
        else { throw DSFError.notDSF }

        let totalFileSize = try h.seekToEnd()
        let oldMetaPtr = leU64(header, 20)
        try h.seek(toOffset: 28)
        let chunks = try h.read(upToCount: 64) ?? Data()
        guard totalFileSize >= 92, leU64(header, 4) == 28, chunks.count == 64,
              chunks.prefix(4) == Data("fmt ".utf8), leU64(chunks, 4) == 52,
              chunks[52..<56] == Data("data".utf8),
              leU64(chunks, 56) >= 12, leU64(chunks, 56) <= totalFileSize - 80
        else { throw DSFError.truncated }
        let audioEnd = 80 + leU64(chunks, 56)
        guard oldMetaPtr == 0 || (oldMetaPtr >= audioEnd && oldMetaPtr <= totalFileSize)
        else { throw DSFError.truncated }
        let bodyEnd: UInt64 = (oldMetaPtr > 0 && oldMetaPtr <= totalFileSize)
            ? oldMetaPtr : totalFileSize

        let id3 = encodedID3(entries: entries, cover: cover)

        // 1) Truncate any existing ID3 tag (or trailing junk past bodyEnd).
        if totalFileSize != bodyEnd {
            try h.truncate(atOffset: bodyEnd)
        }

        // 2) Append the new tag at bodyEnd.
        try h.seek(toOffset: bodyEnd)
        try h.write(contentsOf: id3)

        // 3) Patch DSD header (bytes 12..28) with new totals.
        let newMetaPtr: UInt64 = id3.isEmpty ? 0 : bodyEnd
        let newTotalSize: UInt64 = bodyEnd + UInt64(id3.count)
        header.replaceSubrange(12..<20, with: leU64Bytes(newTotalSize))
        header.replaceSubrange(20..<28, with: leU64Bytes(newMetaPtr))
        try h.seek(toOffset: 0)
        try h.write(contentsOf: header)
    }

    private static func encodedID3(entries: [(key: String, value: String)],
                                   cover: (data: Data, mime: String)?) -> Data {
        var newFrames: [ID3Frame] = []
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
                newFrames.append(ID3Frame(id: "TYER", data: ID3Frame.encodeText(value)))
                newFrames.append(ID3Frame(id: "TDRC", data: ID3Frame.encodeText(value)))
            default:
                if let frameId = ID3v2File.frameByKey[key] {
                    newFrames.append(ID3Frame(id: frameId, data: ID3Frame.encodeText(value)))
                } else {
                    newFrames.append(ID3Frame(id: "TXXX",
                        data: ID3Frame.encodeTXXX(description: key, value: value)))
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
            newFrames.append(ID3Frame(id: "APIC",
                data: ID3Frame.encodeAPIC(data: cover.data, mime: cover.mime)))
        }
        return ID3v2File.encodeTag(frames: newFrames, padding: 1024)
    }
}

// MARK: - LE helpers (file-private)

fileprivate func leU64(_ d: Data, _ p: Int) -> UInt64 {
    var v: UInt64 = 0
    for i in 0..<8 { v |= UInt64(d[p + i]) << (8 * i) }
    return v
}

fileprivate func leU32(_ d: Data, _ p: Int) -> UInt32 {
    UInt32(d[p]) | (UInt32(d[p + 1]) << 8) | (UInt32(d[p + 2]) << 16) | (UInt32(d[p + 3]) << 24)
}

fileprivate func leU64Bytes(_ v: UInt64) -> Data {
    var out = [UInt8](repeating: 0, count: 8)
    for i in 0..<8 { out[i] = UInt8((v >> (8 * i)) & 0xFF) }
    return Data(out)
}
