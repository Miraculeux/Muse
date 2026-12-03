import AppKit
import ImageIO
import SwiftUI

extension Song {
    var museTitle: String { title.isEmpty ? url.deletingPathExtension().lastPathComponent : title }
    var museArtist: String { artist.isEmpty ? L10n.text("library.unknownArtist") : artist }
    var museAlbum: String { album.isEmpty ? L10n.text("library.unknownAlbum") : album }
    var museAlbumArtist: String { albumArtist.isEmpty ? museArtist : albumArtist }
    var museFileType: String { sacd == nil ? url.pathExtension.uppercased() : "SACD ISO" }
    var museSampleRate: String? {
        guard rate.isFinite, rate > 0 else { return nil }
        return "\((rate / 1000).formatted(.number.precision(.fractionLength(0...3)))) kHz"
    }
    var museFormat: String {
        var fields = [museFileType]
        if let museSampleRate { fields.append(museSampleRate) }
        if channels > 0 { fields.append(L10n.text("audio.channels", "\(channels)")) }
        return fields.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    func museMatches(_ query: String) -> Bool {
        let fields = [museTitle, artist, album, albumArtist, url.lastPathComponent, area ?? ""]
        return query.split(whereSeparator: \.isWhitespace).allSatisfy { token in
            fields.contains { $0.localizedStandardContains(String(token)) }
        }
    }
}

func museTime(_ value: Double) -> String {
    guard value.isFinite, value >= 0, value < Double(Int.max) else { return "—" }
    let s = Int(value)
    if s >= 3600 { return String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) }
    return String(format: "%d:%02d", s / 60, s % 60)
}

@MainActor func museOpenInSeeker(_ url: URL) {
    var link = URLComponents()
    link.scheme = "seeker"
    link.host = "reveal"
    link.queryItems = [URLQueryItem(name: "path", value: url.path)]
    guard let target = link.url, NSWorkspace.shared.urlForApplication(toOpen: target) != nil,
          NSWorkspace.shared.open(target) else {
        let alert = NSAlert()
        alert.messageText = L10n.text("seeker.openFailed")
        alert.runModal()
        return
    }
}

enum MuseAlbumSort: String, CaseIterable {
    case title, directory, artist

    func precedes(_ lhs: MuseAlbum, _ rhs: MuseAlbum) -> Bool {
        let primary: ComparisonResult
        switch self {
        case .title: primary = .orderedSame
        case .directory: primary = lhs.directoryName.localizedStandardCompare(rhs.directoryName)
        case .artist: primary = lhs.artist.localizedStandardCompare(rhs.artist)
        }
        if primary != .orderedSame { return primary == .orderedAscending }
        let title = lhs.title.localizedStandardCompare(rhs.title)
        if title != .orderedSame { return title == .orderedAscending }
        let artist = lhs.artist.localizedStandardCompare(rhs.artist)
        return artist == .orderedSame ? lhs.id < rhs.id : artist == .orderedAscending
    }
}

struct MuseAlbum: Identifiable, Equatable {
    let id: String
    let songs: [Song]
    var title: String { songs.first?.museAlbum ?? L10n.text("library.unknownAlbum") }
    private let multipleArtists: Bool
    let creditedArtist: String?
    var artist: String { creditedArtist ?? L10n.text(multipleArtists ? "library.variousArtists" : "library.unknownArtist") }

    func matchesArtist(_ name: String) -> Bool {
        creditedArtist?.caseInsensitiveCompare(name) == .orderedSame
    }
    let cover: URL?
    let directoryName: String
    let areas: [String]

    init(id: String, songs: [Song], directoryName: String? = nil) {
        self.id = id
        self.directoryName = directoryName ?? songs.first?.albumDirectory.lastPathComponent ?? ""
        let credits = songs.map { ($0.albumArtist.isEmpty ? $0.artist : $0.albumArtist).trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        multipleArtists = Set(credits.map { $0.lowercased() }).count > 1
        creditedArtist = multipleArtists ? nil : credits.first
        self.songs = songs.sorted {
            let lhs = $0.albumDisc, rhs = $1.albumDisc
            if lhs != rhs { return lhs < rhs }
            if $0.number != $1.number { return $0.number < $1.number }
            let order = $0.museTitle.localizedStandardCompare($1.museTitle)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
        cover = self.songs.lazy.compactMap(\.cover).first
        let stereo = ["stereo", "2ch", "立体声", "双声道"]
        areas = Set(songs.map { $0.area ?? "" }).sorted { a, b in
            if stereo.contains(a.lowercased()) != stereo.contains(b.lowercased()) {
                return stereo.contains(a.lowercased())
            }
            return a.localizedStandardCompare(b) == .orderedAscending
        }
    }

    func songs(in area: String) -> [Song] {
        areas.count == 1 && areas.first == area ? songs : songs.filter { ($0.area ?? "") == area }
    }
}

struct MuseArtist: Identifiable, Equatable {
    let id: String
    let name: String
    let cover: URL?
    var albumIDs: Set<String>

    static func list(from albums: [MuseAlbum]) -> [Self] {
        var index: [String: Self] = [:]
        for album in albums.sorted(by: MuseAlbumSort.title.precedes) {
            for song in album.songs {
                for credit in [song.artist, song.albumArtist] {
                    let name = credit.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !name.isEmpty else { continue }
                    let key = name.lowercased()
                    index[key, default: Self(id: key, name: name, cover: album.cover, albumIDs: [])].albumIDs.insert(album.id)
                }
            }
        }
        return index.values.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }
}

struct MuseFolder: Identifiable {
    let id: URL
    let children: [MuseFolder]?

    static func contains(_ song: Song, in directory: URL) -> Bool {
        song.url.standardizedFileURL.pathComponents.starts(with: directory.standardizedFileURL.pathComponents)
    }

    static func tree(roots: [URL], tracks: [Song]) -> [MuseFolder] {
        var edges = [String: Set<URL>]()
        let directories = Set(tracks.map { $0.url.deletingLastPathComponent().standardizedFileURL })
        let rootPaths = Set(roots.map { $0.standardizedFileURL.pathComponents })
        for directory in directories {
            let components = directory.pathComponents
            guard let depth = rootPaths.lazy.filter({ components.starts(with: $0) }).map(\.count).min() else { continue }
            var child = directory
            for _ in depth..<components.count {
                let parent = child.deletingLastPathComponent()
                if edges[parent.path, default: []].insert(child).inserted == false { break }
                child = parent
            }
        }
        func node(_ url: URL) -> MuseFolder {
            let children = edges[url.standardizedFileURL.path]?.sorted {
                $0.path.localizedStandardCompare($1.path) == .orderedAscending
            }.map(node)
            return MuseFolder(id: url, children: children)
        }
        return roots.map(node)
    }
}

enum MuseCoverImage {
    static func load(_ url: URL) -> CGImage? {
        guard url.isFileURL, let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 480
        ] as CFDictionary)
    }
}

private actor MuseThumbnails {
    static let shared = MuseThumbnails()
    private let cache = NSCache<NSURL, NSImage>()

    init() { cache.totalCostLimit = 64 * 1024 * 1024 }

    func image(_ url: URL) -> NSImage? {
        if let hit = cache.object(forKey: url as NSURL) { return hit }
        guard !Task.isCancelled, let cg = MuseCoverImage.load(url) else { return nil }
        let image = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        cache.setObject(image, forKey: url as NSURL, cost: cg.bytesPerRow * cg.height)
        return image
    }
}

private struct RemoteCoverRevision: EnvironmentKey { static let defaultValue = 0 }
extension EnvironmentValues {
    var remoteCoverRevision: Int {
        get { self[RemoteCoverRevision.self] }
        set { self[RemoteCoverRevision.self] = newValue }
    }
}

struct MuseCover: View {
    let url: URL?
    var radius: CGFloat = 9
    @State private var image: NSImage?
    @Environment(\.remoteCoverRevision) private var revision
    private struct CoverKey: Equatable { let url: URL?; let revision: Int }

    var body: some View {
        Rectangle().fill(.teal.opacity(0.13)).aspectRatio(1, contentMode: .fit)
            .overlay {
                if let image { Image(nsImage: image).resizable().scaledToFill() }
                else {
                    ZStack {
                        LinearGradient(colors: [.teal.opacity(0.28), .indigo.opacity(0.22)], startPoint: .topLeading, endPoint: .bottomTrailing)
                        Image(systemName: "opticaldisc").resizable().scaledToFit()
                            .scaleEffect(0.42).foregroundStyle(.secondary)
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: radius))
            .accessibilityHidden(true)
            .task(id: CoverKey(url: url, revision: revision)) {
                image = nil
                guard let url else { return }
                let result = await MuseThumbnails.shared.image(url)
                if !Task.isCancelled { image = result }
            }
    }
}
