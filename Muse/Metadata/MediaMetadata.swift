import Foundation

enum ReplayGainMode: String, CaseIterable { case off, track, album }

struct ReplayGain: Codable, Hashable {
    var trackDB, albumDB, trackPeak, albumPeak: Double?
    private static let validDB = -120.0...24.0

    init(metadata: MediaMetadata) {
        func number(_ key: String, peak: Bool = false) -> Double? {
            for tag in metadata.tags where tag.key.caseInsensitiveCompare("REPLAYGAIN_" + key) == .orderedSame {
                var text = tag.value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !peak, text.lowercased().hasSuffix("db") {
                    text = text.dropLast(2).trimmingCharacters(in: .whitespacesAndNewlines)
                }
                if let value = Double(text), value.isFinite, peak ? value > 0 : Self.validDB.contains(value) {
                    return value
                }
            }
            return nil
        }
        trackDB = number("TRACK_GAIN"); albumDB = number("ALBUM_GAIN")
        trackPeak = number("TRACK_PEAK", peak: true); albumPeak = number("ALBUM_PEAK", peak: true)
    }

    func multiplier(_ mode: ReplayGainMode) -> Float {
        guard mode != .off else { return 1 }
        let album = mode == .album && albumDB.map(Self.validDB.contains) == true
        guard let db = album ? albumDB : trackDB, Self.validDB.contains(db) else { return 1 }
        let linear = pow(10, db / 20)
        if let peak = album ? albumPeak : trackPeak, peak.isFinite, peak > 0 {
            return Float(min(linear, 1 / peak))
        }
        return Float(linear)
    }
}

/// Metadata representation that's editor-friendly: ordered list of tag entries,
/// plus optional cover art. Mirrors Vorbis comments naturally; AV-based formats
/// are mapped to a small set of standard keys.
struct MediaMetadata: Equatable {
    struct Tag: Identifiable, Equatable {
        let id = UUID()
        var key: String
        var value: String
    }

    var vendor: String?
    var tags: [Tag] = []
    var coverArt: Data?
    var coverMimeType: String?

    /// Convenience accessors for common keys (case-insensitive).
    func first(_ key: String) -> String? {
        tags.first { $0.key.caseInsensitiveCompare(key) == .orderedSame }?.value
    }

    var title: String? { first("TITLE") }
    var originalSampleRate: Int? {
        guard let raw = first("ORIGINALSAMPLERATE"),
              let hz = Int(raw.trimmingCharacters(in: .whitespacesAndNewlines)), hz > 0 else { return nil }
        return hz
    }
    var hasMQATag: Bool {
        tags.contains { tag in
            switch tag.key.uppercased() {
            case "MQA":
                return ["1", "YES", "TRUE", "MQA", "MQA STUDIO"].contains(tag.value.trimmingCharacters(in: .whitespacesAndNewlines).uppercased())
            case "ENCODER", "MQAENCODER":
                let value = tag.value.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                let name = value.prefix(while: \.isLetter)
                return name == "MQAENCODE" || name == "MQAENCODER" || value == "MQA"
            default: return false
            }
        }
    }
    var artist: String? { first("ARTIST") }
    var album: String? { first("ALBUM") }
    var trackNumber: String? { first("TRACKNUMBER") }
    var discNumber: String? { first("DISCNUMBER") }

    /// "03 / 12" style. Handles a `TRACKNUMBER` value that itself contains a slash
    /// (e.g. "3/12") as well as a separate `TRACKTOTAL`.
    var trackDisplay: String? {
        formattedNumber(value: first("TRACKNUMBER"), total: first("TRACKTOTAL"))
    }

    var discDisplay: String? {
        formattedNumber(value: first("DISCNUMBER"), total: first("DISCTOTAL"))
    }

    private func formattedNumber(value: String?, total: String?) -> String? {
        guard let raw = value?.trimmingCharacters(in: .whitespaces), !raw.isEmpty else { return nil }
        if raw.contains("/") {
            let parts = raw.split(separator: "/").map { $0.trimmingCharacters(in: .whitespaces) }
            if parts.count == 2 { return "\(parts[0]) / \(parts[1])" }
            return raw
        }
        if let t = total?.trimmingCharacters(in: .whitespaces), !t.isEmpty {
            return "\(raw) / \(t)"
        }
        return raw
    }
}

/// Standard Vorbis comment keys we surface in the UI.
enum StandardTagKey: String, CaseIterable {
    case title       = "TITLE"
    case artist      = "ARTIST"
    case albumArtist = "ALBUMARTIST"
    case album       = "ALBUM"
    case date        = "DATE"
    case genre       = "GENRE"
    case trackNumber = "TRACKNUMBER"
    case trackTotal  = "TRACKTOTAL"
    case discNumber  = "DISCNUMBER"
    case discTotal   = "DISCTOTAL"
    case composer    = "COMPOSER"
    case comment     = "COMMENT"
}
