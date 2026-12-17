import Foundation

enum OggAudio {
    static let extensions: Set<String> = ["ogg", "oga", "opus"]

    static func read(_ url: URL, summaryOnly: Bool = false) throws -> (MediaMetadata, MediaTechnicalInfo) {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let corrupt = CocoaError(.fileReadCorruptFile)
        func read(_ count: Int) throws -> Data {
            guard count > 0 else { return Data() }
            guard let bytes = try file.read(upToCount: count), bytes.count == count else { throw corrupt }
            return bytes
        }
        let capture = Data("OggS".utf8)
        var serial: Data?
        var packets = [Data]()
        var packet = Data()
        while packets.count < 2 {
            try Task.checkCancellation()
            let page = try read(27)
            guard page.starts(with: capture), page[4] == 0, page[26] > 0,
                  (page[5] & 2 != 0) == (serial == nil),
                  (page[5] & 1 != 0) == !packet.isEmpty else { throw corrupt }
            if serial == nil { serial = page.subdata(in: 14..<18) }
            guard page[14..<18] == serial else { throw corrupt }
            let lengths = try read(Int(page[26]))
            // Both codecs require the identification packet alone on the first page.
            if packets.isEmpty {
                guard lengths.last != 255, lengths.dropLast().allSatisfy({ $0 == 255 }) else { throw corrupt }
            }
            let body = try read(lengths.reduce(0) { $0 + Int($1) })
            var offset = 0
            for length in lengths {
                let end = offset + Int(length)
                guard packet.count + Int(length) <= 32 * 1024 * 1024 else { throw corrupt }
                packet.append(body[offset..<end])
                offset = end
                if length < 255 {
                    packets.append(packet)
                    packet = Data()
                    if packets.count == 2 { break }
                }
            }
        }

        let header = packets[0], tags = packets[1]
        let codec: String, rate: Double, channels: Int, skip: Int64, prefix: Int
        if header.starts(with: "OpusHead".utf8), header.count >= 19, tags.starts(with: "OpusTags".utf8) {
            codec = "Opus"
            rate = 48000
            channels = Int(header[9])
            guard header[8] < 16, header[18] == 0 ? channels <= 2 : header.count >= 21 + channels else { throw corrupt }
            skip = Int64(header[10]) + 256 * Int64(header[11])
            prefix = 8
        } else if header.starts(with: "\u{1}vorbis".utf8), header.count == 30,
                  tags.starts(with: "\u{3}vorbis".utf8) {
            guard header[7..<11].allSatisfy({ $0 == 0 }), header[29] & 1 != 0 else { throw corrupt }
            codec = "Vorbis"
            rate = Double(header[12..<16].reversed().reduce(UInt32(0)) { ($0 << 8) | UInt32($1) })
            channels = Int(header[11])
            skip = 0
            prefix = 7
        } else {
            throw corrupt
        }
        guard channels > 0, rate > 0 else { throw corrupt }

        // A page has at most 255 segments of 255 bytes plus its lacing table.
        let size = try file.seekToEnd()
        let count = min(size, 27 + 255 + 255 * 255)
        try file.seek(toOffset: size - count)
        let tail = try read(Int(count))
        var searchEnd = tail.count
        var lastPage: Int?
        while let index = tail.range(of: capture, options: .backwards, in: 0..<searchEnd)?.lowerBound {
            searchEnd = index
            guard index + 27 <= tail.count, tail[index + 4] == 0, tail[index + 5] & 4 != 0,
                  tail[index + 14..<index + 18] == serial else { continue }
            let body = index + 27 + Int(tail[index + 26])
            guard body <= tail.count, tail[index + 27..<body].reduce(body, { $0 + Int($1) }) == tail.count else { continue }
            lastPage = index
            break
        }
        guard let start = lastPage else { throw corrupt }
        let granule = tail[start + 6..<start + 14].reversed().reduce(Int64(0)) { ($0 << 8) | Int64($1) }
        guard granule > skip else { throw corrupt }
        let info = MediaTechnicalInfo(container: "Ogg", codec: codec, sampleRate: rate, channels: channels,
                                      durationSeconds: Double(granule - skip) / rate, fileSizeBytes: Int64(size))
        let comments = try VorbisComment.decode(Data(tags.dropFirst(prefix)))
        var md = MediaMetadata(vendor: comments.vendor, tags: [])
        for (key, value) in comments.entries {
            if key == "METADATA_BLOCK_PICTURE" {
                if !summaryOnly, let bytes = Data(base64Encoded: value),
                   let picture = try? FlacPicture.decode(bytes), picture.mimeType != "-->", !picture.data.isEmpty,
                   md.coverArt == nil || picture.pictureType == 3 {
                    md.coverArt = picture.data
                    md.coverMimeType = picture.mimeType
                }
            } else {
                md.tags.append(.init(key: key, value: value))
            }
        }
        return (md, TechnicalInfoService.finalize(info))
    }
}
