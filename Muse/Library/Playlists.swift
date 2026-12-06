import Foundation
import Combine

struct NamedPlaylist: Identifiable, Codable, Equatable {
    var id = UUID()
    var name: String
    var tracks: [String]
}

@MainActor
final class MusePlaylists: ObservableObject {
    struct Library: Codable, Equatable {
        var favorites: [String] = []
        var lists: [NamedPlaylist] = []
    }

    @Published private(set) var library = Library()
    @Published var error: String?
    private let file: URL
    private var loadError: String?

    init(directory: URL = MusicLibrary.folder) {
        file = directory.appendingPathComponent("playlists-v1.json")
        do {
            library = try JSONDecoder().decode(Library.self, from: Data(contentsOf: file))
        } catch let problem as NSError where problem.domain == NSCocoaErrorDomain && problem.code == NSFileReadNoSuchFileError {
            // First launch has no playlists.
        } catch {
            loadError = error.localizedDescription
            self.error = loadError
        }
    }

    private func persist(_ change: (inout Library) throws -> Void) throws {
        if let loadError { throw MuseError.message(loadError) }
        var next = library
        try change(&next)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(next).write(to: file, options: .atomic)
        library = next
    }

    func save(_ list: NamedPlaylist) throws {
        try persist { library in
            if let i = library.lists.firstIndex(where: { $0.id == list.id }) { library.lists[i].name = list.name }
            else { library.lists.append(list) }
        }
    }

    func update(_ change: (inout Library) throws -> Void) {
        do {
            try persist(change)
        } catch { self.error = error.localizedDescription }
    }

    func edit(_ id: UUID, _ change: (inout NamedPlaylist) -> Void) {
        update { library in
            guard let i = library.lists.firstIndex(where: { $0.id == id }) else {
                throw MuseError.message(L10n.text("lists.missing"))
            }
            change(&library.lists[i])
        }
    }

    func toggleFavorites(_ songs: [Song]) {
        let ids = songs.map(\.id)
        update { library in
            var existing = Set(library.favorites)
            if ids.allSatisfy(existing.contains) {
                let removed = Set(ids)
                library.favorites.removeAll(where: removed.contains)
            } else {
                library.favorites += ids.filter { existing.insert($0).inserted }
            }
        }
    }
}

enum MuseM3U {
    // A comment, ignored by other players, identifies a track inside a multi-track ISO.
    private static let areaPrefix = "#EXTMUSE-SACD:"

    static func read(_ file: URL, songs: [Song]) throws -> NamedPlaylist {
        var text = try String(contentsOf: file, encoding: .utf8)
        if text.first == "\u{feff}" { text.removeFirst() }
        let byPath = Dictionary(grouping: songs, by: { $0.url.standardizedFileURL.path })
        var physicalPaths: [String: [Song]]?
        var ids: [String] = [], area: String?
        for (index, raw) in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).enumerated() {
            let line = String(raw)
            guard !line.isEmpty else { continue }
            if line.hasPrefix(areaPrefix) {
                guard area == nil else { throw MuseError.message(L10n.text("lists.incomplete")) }
                area = String(line.dropFirst(areaPrefix.count)); continue
            }
            guard !line.hasPrefix("#") else { continue }
            let url: URL
            if line.lowercased().hasPrefix("file:") || (line.contains("://") && URLComponents(string: line)?.scheme != nil) {
                guard let parsed = URL(string: line), parsed.isFileURL,
                      parsed.host.map({ $0.isEmpty || $0.lowercased() == "localhost" }) ?? true,
                      parsed.path.hasPrefix("/"), parsed.query == nil, parsed.fragment == nil else {
                    throw MuseError.message(L10n.text("lists.badEntry", "\(index + 1)", line))
                }
                url = parsed
            } else {
                url = URL(fileURLWithPath: line, relativeTo: file.deletingLastPathComponent())
            }
            let key = url.standardizedFileURL.path
            var matching = byPath[key]
            if matching == nil {
                let physical = url.resolvingSymlinksInPath().standardizedFileURL.path
                matching = byPath[physical]
                if matching == nil, FileManager.default.fileExists(atPath: physical) {
                    if physicalPaths == nil {
                        physicalPaths = Dictionary(grouping: songs, by: { $0.url.resolvingSymlinksInPath().standardizedFileURL.path })
                    }
                    matching = physicalPaths?[physical]
                }
            }
            let song = matching?.first { song in
                if let track = song.sacd { return area == "\(track.area)/\(track.number)" }
                return area == nil
            }
            guard let song else { throw MuseError.message(L10n.text("lists.badEntry", "\(index + 1)", line)) }
            ids.append(song.id); area = nil
        }
        guard area == nil else { throw MuseError.message(L10n.text("lists.incomplete")) }
        return NamedPlaylist(name: file.deletingPathExtension().lastPathComponent, tracks: ids)
    }

    static func write(_ ids: [String], to file: URL, songs: [Song]) throws {
        let indexed = Dictionary(songs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let directory = file.deletingLastPathComponent().standardizedFileURL.pathComponents
        var lines = ["#EXTM3U"]
        for id in ids {
            guard let song = indexed[id], song.url.isFileURL else {
                throw MuseError.message(L10n.text("lists.unavailable", id))
            }
            if let track = song.sacd { lines.append(areaPrefix + "\(track.area)/\(track.number)") }
            let components = song.url.standardizedFileURL.pathComponents
            let path = components.starts(with: directory)
                ? "./" + components.dropFirst(directory.count).joined(separator: "/") : song.url.path
            lines.append(path.rangeOfCharacter(from: .newlines) == nil ? path : song.url.absoluteString)
        }
        try (lines.joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)
    }
}
