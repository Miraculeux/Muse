import AppKit
import ImageIO
import SwiftUI

extension Song {
    var museTitle: String { title.isEmpty ? url.deletingPathExtension().lastPathComponent : title }
    var museArtist: String { artist.isEmpty ? L10n.text("library.unknownArtist") : artist }
    var museAlbum: String { album.isEmpty ? L10n.text("library.unknownAlbum") : album }
    var museAlbumArtist: String { albumArtist.isEmpty ? museArtist : albumArtist }
    var museFileType: String {
        if sacd != nil { return "SACD ISO" }
        if isOgg, let oggCodec { return "OGG (\(oggCodec))" }
        return url.pathExtension.uppercased()
    }
    var museSampleRate: String? {
        guard rate.isFinite, rate > 0 else { return nil }
        return museRateLabel(rate)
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

func museRateLabel(_ hz: Double) -> String {
    "\((hz / 1000).formatted(.number.precision(.fractionLength(0...3)))) kHz"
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

@MainActor func museOpenInMediaTagger(_ folder: URL) {
    Task {
        do {
            guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "app.mediatagger.MediaTagger") else {
                let alert = NSAlert()
                alert.messageText = L10n.text("mediatagger.notInstalled")
                alert.runModal()
                return
            }
            try await NSWorkspace.shared.open([folder], withApplicationAt: app, configuration: .init())
        } catch {
            NSAlert(error: error).runModal()
        }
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
    let sourceFormats: Set<MuseSourceFormat>

    init(id: String, songs: [Song], directoryName: String? = nil) {
        self.id = id
        sourceFormats = Set(songs.compactMap(\.sourceFormat))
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

    var defaultSongs: [Song] { songs(in: areas.first ?? "") }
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

    static func scannedDirectory(_ url: URL) -> URL {
        URL(fileURLWithPath: MusicLibrary.physicalPath(url), isDirectory: true).standardizedFileURL
    }

    static func tree(roots: [URL], tracks: [Song]) -> [MuseFolder] {
        var edges = [String: Set<URL>]()
        let directories = Set(tracks.map { $0.url.deletingLastPathComponent().standardizedFileURL })
        let scanned = roots.map(scannedDirectory)
        let rootPaths = Set(scanned.map(\.pathComponents))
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
        func node(_ url: URL, scanned: URL) -> MuseFolder {
            let children = edges[scanned.path]?.sorted {
                $0.path.localizedStandardCompare($1.path) == .orderedAscending
            }.map { node(url.appendingPathComponent($0.lastPathComponent, isDirectory: true), scanned: $0) }
            return MuseFolder(id: url, children: children)
        }
        return zip(roots, scanned).map { node($0, scanned: $1) }
    }
}

struct MuseLibraryIndex {
    let albums: [MuseAlbum]
    let artists: [MuseArtist]
    let folders: [MuseFolder]
    let search: MuseSearchIndex

    static func build(tracks: [Song], roots: [URL], sort: MuseAlbumSort) async throws -> Self {
        try await MuseLibraryWork.run {
            try Self(tracks: tracks, roots: roots, sort: sort)
        }
    }

    private init(tracks: [Song], roots: [URL], sort: MuseAlbumSort) throws {
        try Task.checkCancellation()
        let groups = Dictionary(grouping: tracks, by: \.albumID)
        albums = try groups.map {
            try Task.checkCancellation()
            return MuseAlbum(id: $0.key, songs: $0.value)
        }.sorted(by: sort.precedes)
        try Task.checkCancellation()
        artists = MuseArtist.list(from: albums)
        try Task.checkCancellation()
        folders = MuseFolder.tree(roots: roots, tracks: tracks)
        search = MuseSearchIndex(tracks: tracks)
        try Task.checkCancellation()
    }
}

enum MuseLibraryWork {
    static func run<Value>(_ body: @escaping @Sendable () throws -> Value) async throws -> Value {
        let worker = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let result = try body()
            try Task.checkCancellation()
            return result
        }
        return try await withTaskCancellationHandler(operation: { try await worker.value },
                                                     onCancel: { worker.cancel() })
    }

    static func sorted(_ songs: [Song], using order: [KeyPathComparator<Song>]) async throws -> [Song] {
        try await run { order.isEmpty ? songs : songs.sorted(using: order) }
    }
}

enum MuseTrackScope: Hashable {
    case all, recent, frequent, folder(URL)

    var title: String {
        switch self {
        case .all: return L10n.text("library.allSongs")
        case .recent: return L10n.text("library.recentSongs")
        case .frequent: return L10n.text("library.frequentSongs")
        case .folder(let url): return url.lastPathComponent
        }
    }
}

struct MuseSearchIndex {
    let id = UUID()
    private struct Entry {
        let song: Song
        let album: String
        let fields: [String]
        let path: [String]

        func matches(_ tokens: [String]) -> Bool {
            tokens.allSatisfy { token in fields.contains { $0.localizedStandardContains(token) } }
        }
    }
    private let entries: [Entry]

    init(tracks: [Song], albumID: (Song) -> String = { $0.albumID }) {
        entries = tracks.map { song in
            Entry(song: song, album: albumID(song),
                  fields: [song.museTitle, song.artist, song.album, song.albumArtist, song.url.lastPathComponent, song.area ?? ""],
                  path: song.url.isFileURL ? song.url.standardizedFileURL.pathComponents : [])
        }
    }

    func albums(_ albums: [MuseAlbum], artists: [MuseArtist], query: String,
                artist: String?, includeParticipation: Bool, format: MuseSourceFormat? = nil) async throws -> [MuseAlbum] {
        try await MuseLibraryWork.run {
            let tokens = query.split(whereSeparator: \.isWhitespace).map(String.init)
            var matching = Set<String>()
            if !tokens.isEmpty {
                for entry in entries {
                    try Task.checkCancellation()
                    if !matching.contains(entry.album), entry.matches(tokens) { matching.insert(entry.album) }
                }
            }
            let participation = artist.flatMap { name in artists.first { $0.id == name.lowercased() }?.albumIDs } ?? []
            return try albums.filter { album in
                try Task.checkCancellation()
                if let format, !album.sourceFormats.contains(format) { return false }
                let credited = artist.map { includeParticipation ? participation.contains(album.id) : album.matchesArtist($0) } ?? true
                return credited && (tokens.isEmpty || matching.contains(album.id))
            }
        }
    }

    func tracks(in directory: URL, query: String) async throws -> [Song] {
        try await tracks(in: .folder(directory), query: query, counts: [:])
    }

    func tracks(in scope: MuseTrackScope, query: String, counts: [String: Int]) async throws -> [Song] {
        try await MuseLibraryWork.run {
            let path: [String]
            if case .folder(let directory) = scope { path = MuseFolder.scannedDirectory(directory).pathComponents }
            else { path = [] }
            let tokens = query.split(whereSeparator: \.isWhitespace).map(String.init)
            var result: [Song] = []
            for entry in entries {
                try Task.checkCancellation()
                guard entry.path.starts(with: path), entry.matches(tokens) else { continue }
                if scope == .frequent, counts[entry.song.id, default: 0] == 0 { continue }
                result.append(entry.song)
            }
            switch scope {
            case .recent:
                result.sort {
                    let a = $0.addedAt ?? .distantPast, b = $1.addedAt ?? .distantPast
                    return a == b ? $0.id < $1.id : a > b
                }
            case .frequent:
                result.sort {
                    let a = counts[$0.id, default: 0], b = counts[$1.id, default: 0]
                    return a == b ? $0.id < $1.id : a > b
                }
            default: break
            }
            return result
        }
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
    @Environment(\.museTheme) private var theme
    let url: URL?
    var radius: CGFloat = 9
    @State private var image: NSImage?
    @Environment(\.remoteCoverRevision) private var revision
    private struct CoverKey: Equatable { let url: URL?; let revision: Int }

    var body: some View {
        Rectangle().fill(theme.accent.opacity(0.13)).aspectRatio(1, contentMode: .fit)
            .overlay {
                if let image { Image(nsImage: image).resizable().scaledToFill() }
                else {
                    ZStack {
                        LinearGradient(colors: [theme.accent.opacity(0.28), theme.surface], startPoint: .topLeading, endPoint: .bottomTrailing)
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
