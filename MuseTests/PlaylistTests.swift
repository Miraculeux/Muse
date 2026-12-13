import XCTest
@testable import Muse

final class PlaylistTests: XCTestCase {
    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        return url
    }
    private func song(_ url: URL, track: SACDTrack? = nil) -> Song {
        Song(url: url, title: "Title", artist: "", album: "", albumArtist: "", disc: 0, number: 0,
             duration: 10, rate: 44100, channels: 2, cover: nil, sacd: track)
    }
    func testUTF8PlaylistPreservesPathsISOTracksOrderAndRepeats() throws {
        let dir = try folder(), file = dir.appendingPathComponent("Mix.m3u8")
        let local = song(dir.appendingPathComponent("#听 100%.flac"))
        let iso = dir.appendingPathComponent("disc.iso")
        let album = [1, 2].map { song(iso, track: SACDTrack(number: $0, title: "", album: "", artist: "", area: "stereo", duration: 10)) }
        let external = song(dir.deletingLastPathComponent().appendingPathComponent("other.wav"))
        let library = [local, external] + album
        let ids = [album[1], local, external, local, album[0]].map(\.id)
        try MuseM3U.write(ids, to: file, songs: library)
        let text = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(text.contains("./#听 100%.flac\n"))
        XCTAssertTrue(text.contains(external.url.path))
        try ("\u{feff}" + text.replacingOccurrences(of: "\n", with: "\r\n")).write(to: file, atomically: true, encoding: .utf8)
        XCTAssertEqual(try MuseM3U.read(file, songs: library).tracks, ids)
        try "#EXTM3U\r\n#EXTINF:10,Title\r\n\(local.url.absoluteString)\r\nmissing.flac".write(to: file, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try MuseM3U.read(file, songs: library)) {
            XCTAssertEqual($0.localizedDescription, L10n.text("lists.badEntry", "4", "missing.flac"))
        }
    }
    @MainActor func testListsAndFavoritesPersistWithoutOverwritingCorruptData() throws {
        let dir = try folder(), store = MusePlaylists(directory: dir)
        let one = song(dir.appendingPathComponent("1.wav")), two = song(dir.appendingPathComponent("2.wav"))
        store.toggleFavorites([one])
        store.toggleFavorites([one, two])
        let list = NamedPlaylist(name: "Mix", tracks: [one.id, two.id])
        store.update { $0.lists.append(list) }
        store.edit(list.id) { $0.tracks.reverse() }
        let reopened = MusePlaylists(directory: dir)
        XCTAssertEqual(reopened.library.favorites, [one.id, two.id])
        XCTAssertEqual(reopened.library.lists.first?.tracks, [two.id, one.id])
        reopened.toggleFavorites([one])
        XCTAssertEqual(MusePlaylists(directory: dir).library.favorites, [two.id])
        let file = dir.appendingPathComponent("playlists-v1.json")
        try Data([0xff]).write(to: file)
        let corrupt = MusePlaylists(directory: dir)
        corrupt.toggleFavorites([one])
        XCTAssertNotNil(corrupt.error)
        XCTAssertThrowsError(try corrupt.save(list))
        XCTAssertTrue(corrupt.library.lists.isEmpty)
        XCTAssertEqual(try Data(contentsOf: file), Data([0xff]))
    }

    func testImportResolvesFolderAliasAndRejectsNonlocalFileURL() throws {
        let dir = try folder(), library = dir.appendingPathComponent("Music", isDirectory: true)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: false)
        let alias = dir.appendingPathComponent("Alias", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: library)
        let entry = song(library.resolvingSymlinksInPath().appendingPathComponent("one.wav"))
        try Data().write(to: entry.url)
        let file = dir.appendingPathComponent("Mix.m3u8")
        try "Alias/one.wav".write(to: file, atomically: true, encoding: .utf8)
        XCTAssertEqual(try MuseM3U.read(file, songs: [entry]).tracks, [entry.id])
        let aliasedEntry = song(alias.appendingPathComponent("one.wav"))
        try entry.url.path.write(to: file, atomically: true, encoding: .utf8)
        XCTAssertEqual(try MuseM3U.read(file, songs: [aliasedEntry]).tracks, [aliasedEntry.id])
        for line in ["file://other-machine\(entry.url.path)", entry.url.absoluteString + "#unrecognized"] {
            try line.write(to: file, atomically: true, encoding: .utf8)
            XCTAssertThrowsError(try MuseM3U.read(file, songs: [entry]))
        }
    }

    @MainActor func testPlayNextAfterSecondOccurrencePreservesOrderOnRepeat() throws {
        let suite = UUID().uuidString, prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let model = MuseModel(preferences: prefs, activate: false, deviceProvider: { [] })
        defer { model.shutdown() }
        let dir = try folder()
        let songs = ["A", "B", "A", "C"].map { song(dir.appendingPathComponent($0 + ".wav")) }
        let extra = song(dir.appendingPathComponent("Next.wav"))
        model.setPlaybackMode(.repeatAll)
        model.play(songs, at: 2)
        model.enqueue([extra], next: true)
        model.next(); model.next(); model.next()
        XCTAssertEqual(model.current, songs[0])
        XCTAssertEqual(model.upcoming, [songs[1], songs[2], extra, songs[3]])
    }

    @MainActor func testMixedQueueAndFavoritesDistinguishIdenticalTracksFromDifferentPeers() async throws {
        let dir = try folder()
        let catalog = LANAudio.makeCatalog([song(dir.appendingPathComponent("Shared.flac"))]).0
        let peers = try ["A", "B"].map { peer in
            try XCTUnwrap(RemoteLibrary.Index(catalog, peer: peer).albums.first?.songs.first)
        }
        let store = MusePlaylists(directory: dir)
        store.toggleFavorites(peers)
        XCTAssertEqual(MusePlaylists(directory: dir).library.favorites, peers.map(\.id))
        let suite = UUID().uuidString, prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        prefs.set(["A": "First", "B": "Second"], forKey: "lanTrustedDevices")
        let model = MuseModel(preferences: prefs, directory: dir, activate: false, deviceProvider: { [] })
        let local = song(dir.appendingPathComponent("Local.flac"))
        model.play([local], at: 0)
        model.enqueue([peers[1]], next: false)
        model.enqueue([peers[0]], next: true)
        XCTAssertNil(model.remotePeer)
        model.next()
        XCTAssertEqual(model.remotePeer, "A")
        model.shutdown()
        let restored = MuseModel(preferences: prefs, directory: dir, activate: false, deviceProvider: { [] })
        defer { restored.shutdown() }
        restored.rescan()
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while restored.busy != nil && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(restored.current, peers[0])
        XCTAssertEqual(restored.upcoming, [peers[1]])
        restored.next()
        XCTAssertEqual(restored.remotePeer, "B")
    }
}
