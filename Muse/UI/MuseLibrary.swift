import AppKit
import ImageIO
import SwiftUI

extension Song {
    var museTitle: String { title.isEmpty ? url.deletingPathExtension().lastPathComponent : title }
    var museArtist: String { artist.isEmpty ? L10n.text("library.unknownArtist") : artist }
    var museAlbum: String { album.isEmpty ? L10n.text("library.unknownAlbum") : album }
    var museAlbumArtist: String { albumArtist.isEmpty ? museArtist : albumArtist }
    var museFormat: String {
        var fields = [url.pathExtension.uppercased()]
        if rate.isFinite && rate > 0 {
            fields.append("\((rate / 1000).formatted(.number.precision(.fractionLength(0...3)))) kHz")
        }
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

func museReveal(_ songs: [Song]) {
    NSWorkspace.shared.activateFileViewerSelecting(Array(Set(songs.map(\.url))))
}

struct MuseAlbum: Identifiable, Equatable {
    let id: String
    let songs: [Song]
    let title: String
    let artist: String
    let cover: URL?
    let areas: [String]

    init(id: String, songs: [Song]) {
        self.id = id
        self.songs = songs.sorted {
            if $0.disc != $1.disc { return $0.disc < $1.disc }
            if $0.number != $1.number { return $0.number < $1.number }
            let order = $0.museTitle.localizedStandardCompare($1.museTitle)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
        title = self.songs.first?.museAlbum ?? L10n.text("library.unknownAlbum")
        artist = self.songs.first?.museAlbumArtist ?? L10n.text("library.unknownArtist")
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

private actor MuseThumbnails {
    static let shared = MuseThumbnails()
    private let cache = NSCache<NSURL, NSImage>()

    init() { cache.totalCostLimit = 64 * 1024 * 1024 }

    func image(_ url: URL) -> NSImage? {
        if let hit = cache.object(forKey: url as NSURL) { return hit }
        guard !Task.isCancelled, url.isFileURL,
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 480
              ] as CFDictionary) else { return nil }
        let image = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        cache.setObject(image, forKey: url as NSURL, cost: cg.bytesPerRow * cg.height)
        return image
    }
}

struct MuseCover: View {
    let url: URL?
    var radius: CGFloat = 9
    @State private var image: NSImage?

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
            .task(id: url) {
                image = nil
                guard let url else { return }
                let result = await MuseThumbnails.shared.image(url)
                if !Task.isCancelled { image = result }
            }
    }
}
