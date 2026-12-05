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
    // nil denotes a pre-bit-depth cache entry; zero means no depth was reported.
    var flacBits: Int?
    var bitDepth: Int { isDSD ? 1 : flacBits ?? 0 }

    var area: String? { sacd?.area }
    var id: String {
        guard let sacd else { return url.absoluteString }
        return "\(url.absoluteString)#\(sacd.area)/\(sacd.number)"
    }
    var albumID: String {
        if sacd != nil { return url.absoluteString }
        return albumDirectory.absoluteString + "\u{1f}" + album.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
    var albumDirectory: URL {
        let parent = url.deletingLastPathComponent()
        return sacd == nil && Self.folderDisc(parent) != nil ? parent.deletingLastPathComponent() : parent
    }
    var albumDisc: Int { disc > 0 ? disc : Self.folderDisc(url.deletingLastPathComponent()) ?? 0 }

    private static func folderDisc(_ directory: URL) -> Int? {
        let name = directory.lastPathComponent.lowercased()
        guard let prefix = ["cd", "disc", "disk"].first(where: { name.hasPrefix($0) }) else { return nil }
        let digits = name.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
        guard !digits.isEmpty, digits.allSatisfy(\.isNumber), let number = Int(digits), number > 0 else { return nil }
        return number
    }
    var isDSD: Bool { ["dsf", "dff", "iso"].contains(url.pathExtension.lowercased()) }
}

enum MuseError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case let .message(s) = self { return s }; return nil }
}

enum MusicLibrary {
    actor CacheWriter {
        func save(_ index: Index, to url: URL) throws {
            try Task.checkCancellation()
            let data = try JSONEncoder().encode(index)
            try Task.checkCancellation()
            try data.write(to: url, options: .atomic)
        }
    }
    static let cacheWriter = CacheWriter()

    static var folder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Muse", isDirectory: true)
    }
    struct Entry: Codable {
        let modified: Date
        let bytes: Int
        let songs: [Song]
        var rootPaths: Set<String>?
    }
    typealias Index = [String: Entry]
    struct ScanProblem {
        let url: URL
        let message: String
    }
    struct ScanResult {
        let visible: Index
        let cache: Index
        let problems: [ScanProblem]
    }

    struct ScanBatch {
        let filesScanned: Int
        let songs: [Song]
    }

    static func scan(roots: [URL], old: Index, directory: URL,
                     progress: @escaping @Sendable (ScanBatch) async -> Void) async throws -> ScanResult {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        var index: Index = [:], offline: Index = [:], problems: [ScanProblem] = []
        var pending: [Song] = []
        var lastDelivery: ContinuousClock.Instant?
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        for root in roots {
            try Task.checkCancellation()
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: root.path, isDirectory: &isDirectory), isDirectory.boolValue,
                  fm.isReadableFile(atPath: root.path) else {
                problems.append(ScanProblem(url: root, message: L10n.text("scan.offline", "\(root.lastPathComponent)")))
                let prefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
                // Older caches predate explicit root membership.
                offline.merge(old.filter { $0.value.rootPaths?.contains(root.path) ?? $0.key.hasPrefix(prefix) }) { existing, _ in existing }
                continue
            }
            guard let walker = fm.enumerator(at: root, includingPropertiesForKeys: keys,
                options: [.skipsHiddenFiles, .skipsPackageDescendants], errorHandler: { url, error in
                    problems.append(ScanProblem(url: url, message: L10n.text("common.errorPair", "\(url.lastPathComponent)", "\(error.localizedDescription)"))); return true
                }) else {
                    problems.append(ScanProblem(url: root, message: L10n.text("scan.readFailed", "\(root.path)")))
                    offline.merge(old.filter { $0.value.rootPaths?.contains(root.path) ?? $0.key.hasPrefix(root.path + "/") }) { existing, _ in existing }
                    continue
                }
            while let file = walker.nextObject() as? URL {
                try Task.checkCancellation()
                let ext = file.pathExtension.lowercased()
                guard ["flac", "mp3", "dsf", "dff", "iso"].contains(ext) else { continue }
                if index[file.path] != nil {
                    index[file.path]?.rootPaths?.insert(root.path)
                    continue
                }
                do {
                    let v = try file.resourceValues(forKeys: Set(keys))
                    guard v.isRegularFile == true, let date = v.contentModificationDate, let size = v.fileSize else { continue }
                    let entry: Entry
                    if var cached = old[file.path], cached.modified == date, cached.bytes == size,
                       ext != "flac" || cached.songs.allSatisfy({ $0.flacBits != nil }) {
                        cached.rootPaths = [root.path]
                        entry = cached
                    } else {
                        let songs = try await read(url: file, directory: directory)
                        entry = Entry(modified: date, bytes: size, songs: songs, rootPaths: [root.path])
                    }
                    index[file.path] = entry
                    pending.append(contentsOf: entry.songs)
                    if lastDelivery.map({ $0.duration(to: .now) >= .milliseconds(350) }) ?? true {
                        await progress(ScanBatch(filesScanned: index.count, songs: pending))
                        pending.removeAll(keepingCapacity: true)
                        lastDelivery = .now
                    }
                } catch is CancellationError { throw CancellationError() }
                catch { problems.append(ScanProblem(url: file, message: L10n.text("common.errorPair", "\(file.lastPathComponent)", "\(error.localizedDescription)"))) }
            }
        }
        try Task.checkCancellation()
        if !pending.isEmpty { await progress(ScanBatch(filesScanned: index.count, songs: pending)) }
        return ScanResult(visible: index, cache: index.merging(offline) { online, _ in online }, problems: problems)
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
                     channels: info.channels ?? 0, cover: cover, sacd: nil,
                     flacBits: url.pathExtension.lowercased() == "flac" ? info.bitsPerSample ?? 0 : nil)]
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
