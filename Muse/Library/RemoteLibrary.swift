import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

struct RemoteMetadata: Codable {
    let albumID: UUID
    let album, albumArtist, fileType: String
    let disc, number, channels, bits: Int
    let rate, duration: Double
    let coverID: UUID?
    let area: String?
    var directoryName: String?
    var transportControls: Bool?
    var replayGain: ReplayGain?
    var taggedMQA: Bool?
    var mqaOriginalRate: Int?
    var oggCodec: String?
}

enum RemoteLibrary {
    static func id(_ value: String) -> UUID {
        let b = Array(SHA256.hash(data: Data(value.utf8)).prefix(16))
        return UUID(uuid: (b[0],b[1],b[2],b[3],b[4],b[5],b[6],b[7],b[8],b[9],b[10],b[11],b[12],b[13],b[14],b[15]))
    }

    static func directory(_ peer: String) -> URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Muse/RemoteLibraries/\(id(peer).uuidString)", isDirectory: true)
    }
    // ImageIO identifies the format from the data; keep this path for older offline catalogs.
    static func art(_ id: UUID, in dir: URL) -> URL { dir.appendingPathComponent(id.uuidString + ".jpg") }

    static func thumbnail(_ url: URL) throws -> Data {
        guard let image = MuseCoverImage.load(url) else { throw CocoaError(.fileReadCorruptFile) }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { throw CocoaError(.fileWriteUnknown) }
        return data as Data
    }

    struct Index {
        let albums: [MuseAlbum]
        let artists: [MuseArtist]
        let search: MuseSearchIndex
        private let sortedByArtist: [MuseAlbum], sortedByDirectory: [MuseAlbum]
        func sorted(_ order: MuseAlbumSort) -> [MuseAlbum] {
            switch order { case .title: return albums; case .artist: return sortedByArtist; case .directory: return sortedByDirectory }
        }
        init(_ tracks: [LANTrack], peer: String) {
            let dir = RemoteLibrary.directory(peer)
            let songs = tracks.map { track -> Song in
                let m = track.metadata
                let album = m?.albumID ?? RemoteLibrary.id("legacy")
                let type = m?.fileType.lowercased() ?? ""
                let ext = MusicLibrary.supportedExtensions.contains(type) ? type : "audio"
                let url = URL(string: "muse-peer://library/\(album.uuidString)/\(track.id.uuidString).\(ext)")!
                let sacd = m?.area.map { SACDTrack(number: m?.number ?? 0, title: track.title, album: m?.album ?? "",
                                                    artist: track.artist, area: $0, duration: m?.duration ?? 0) }
                return Song(url: url, title: track.title, artist: track.artist, album: m?.album ?? "",
                            albumArtist: m?.albumArtist ?? "", disc: m?.disc ?? 0, number: m?.number ?? 0,
                            duration: m?.duration ?? 0, rate: m?.rate ?? 0, channels: m?.channels ?? 0,
                            cover: m?.coverID.map { RemoteLibrary.art($0, in: dir) }, sacd: sacd, flacBits: m?.bits,
                            replayGain: m?.replayGain, taggedMQA: m?.taggedMQA, mqaOriginalRate: m?.mqaOriginalRate,
                            oggCodec: m?.oggCodec, sourcePeer: peer)
            }
            let names = Dictionary(tracks.compactMap { track -> (UUID, String)? in
                guard let m = track.metadata, let name = m.directoryName else { return nil }
                return (m.albumID, name)
            }, uniquingKeysWith: { first, _ in first })
            albums = Dictionary(grouping: songs, by: { $0.url.deletingLastPathComponent().absoluteString })
                .map { key, songs in
                    let name = songs.first.flatMap { UUID(uuidString: $0.url.deletingLastPathComponent().lastPathComponent) }.flatMap { names[$0] }
                    return MuseAlbum(id: key, songs: songs, directoryName: name)
                }.sorted(by: MuseAlbumSort.title.precedes)
            artists = MuseArtist.list(from: albums)
            sortedByArtist = albums.sorted(by: MuseAlbumSort.artist.precedes)
            sortedByDirectory = albums.sorted(by: MuseAlbumSort.directory.precedes)
            search = MuseSearchIndex(tracks: songs, albumID: { $0.url.deletingLastPathComponent().absoluteString })
        }
    }
}
