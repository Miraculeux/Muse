import Foundation
import CryptoKit
import ImageIO
import UniformTypeIdentifiers

struct Song: Identifiable, Hashable, Codable {
    let url: URL
    let title, artist, album, albumArtist: String
    let disc, number: Int
    let duration, rate: Double
    let channels: Int
    let cover: URL?
    let sacd: SACDTrack?

    var area: String? { sacd?.area }
    var id: String {
        guard let sacd else { return url.absoluteString }
        return "\(url.absoluteString)#\(sacd.area)/\(sacd.number)"
    }
    var albumID: String {
        if sacd != nil { return url.absoluteString }
        return albumArtist.lowercased() + "\u{1f}" + album.lowercased()
            + (albumArtist.isEmpty ? "\u{1f}" + url.deletingLastPathComponent().path : "")
    }
    var isDSD: Bool { ["dsf", "dff", "iso"].contains(url.pathExtension.lowercased()) }
}

enum MuseError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case let .message(s) = self { return s }; return nil }
}

enum MusicLibrary {
    static var folder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Muse", isDirectory: true)
    }
    struct Entry: Codable {
        let modified: Date
        let bytes: Int
        let songs: [Song]
    }
    typealias Index = [String: Entry]
    static func scan(roots: [URL], old: Index, directory: URL,
                     progress: @escaping @Sendable (Int) -> Void) async throws -> (Index, [String]) {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        var index: Index = [:], problems: [String] = []
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        for root in roots {
            try Task.checkCancellation()
            guard fm.isReadableFile(atPath: root.path) else {
                problems.append(L10n.text("scan.offline", "\(root.lastPathComponent)"))
                index.merge(old.filter { $0.key.hasPrefix(root.path + "/") }) { existing, _ in existing }
                continue
            }
            guard let walker = fm.enumerator(at: root, includingPropertiesForKeys: keys,
                options: [.skipsHiddenFiles, .skipsPackageDescendants], errorHandler: { url, error in
                    problems.append(L10n.text("common.errorPair", "\(url.lastPathComponent)", "\(error.localizedDescription)")); return true
                }) else { throw MuseError.message(L10n.text("scan.readFailed", "\(root.path)")) }
            while let file = walker.nextObject() as? URL {
                try Task.checkCancellation()
                let ext = file.pathExtension.lowercased()
                guard ["flac", "mp3", "dsf", "dff", "iso"].contains(ext), index[file.path] == nil else { continue }
                do {
                    let v = try file.resourceValues(forKeys: Set(keys))
                    guard v.isRegularFile == true, let date = v.contentModificationDate, let size = v.fileSize else { continue }
                    if let cached = old[file.path], cached.modified == date, cached.bytes == size {
                        index[file.path] = cached
                    } else {
                        let songs = try await read(url: file, directory: directory)
                        index[file.path] = Entry(modified: date, bytes: size, songs: songs)
                    }
                } catch is CancellationError { throw CancellationError() }
                catch { problems.append(L10n.text("common.errorPair", "\(file.lastPathComponent)", "\(error.localizedDescription)")) }
                if index.count % 25 == 0 { progress(index.count) }
            }
        }
        return (index, problems)
    }

    static func read(url: URL, directory: URL) async throws -> [Song] {
        let parent = url.deletingLastPathComponent()
        let sidecar = ["cover.jpg", "folder.jpg", "cover.png", "folder.png", "front.jpg"]
            .map { parent.appendingPathComponent($0) }.first { FileManager.default.isReadableFile(atPath: $0.path) }
        if url.pathExtension.lowercased() == "iso" {
            return try await SACD.tracks(in: url).map { track in
                Song(url: url, title: track.title, artist: track.artist,
                     album: track.album, albumArtist: track.artist, disc: 1, number: track.number,
                     duration: track.duration, rate: 2_822_400,
                     channels: track.area == "stereo" ? 2 : 0, cover: sidecar, sacd: track)
            }
        }
        let (md, info) = try await MetadataService().readAll(url)
        let cover = try md.coverArt.flatMap { try thumbnail($0, directory: directory) } ?? sidecar
        func number(_ string: String?) -> Int { Int(string?.split(separator: "/").first?.trimmingCharacters(in: .whitespaces) ?? "") ?? 0 }
        return [Song(url: url, title: md.title ?? url.deletingPathExtension().lastPathComponent,
                     artist: md.artist ?? "", album: md.album ?? parent.lastPathComponent,
                     albumArtist: md.first("ALBUMARTIST") ?? md.artist ?? "",
                     disc: number(md.discNumber), number: number(md.trackNumber),
                     duration: info.durationSeconds ?? 0, rate: info.sampleRate ?? 0,
                     channels: info.channels ?? 0, cover: cover, sacd: nil)]
    }

    private static func thumbnail(_ data: Data, directory: URL) throws -> URL? {
        let name = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() + ".jpg"
        let folder = directory.appendingPathComponent("Artwork", isDirectory: true)
        let url = folder.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: url.path) { return url }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 600
              ] as CFDictionary) else { return nil }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let result = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(result, UTType.jpeg.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        try (result as Data).write(to: url, options: .atomic)
        return url
    }
}
