import XCTest
import AVFoundation
@testable import Muse

final class LibraryTests: XCTestCase {
    func testLibraryIndexAndAsyncCachePreserveAlbumsAndFolders() async throws {
        let root = URL(fileURLWithPath: "/Music")
        let tracks = (0..<30).map { i in
            Song(url: root.appendingPathComponent("Album \(i / 10)/\(i).flac"),
                 title: "Track \(i)", artist: "Artist", album: "Album \(i / 10)", albumArtist: "Artist",
                 disc: 1, number: i % 10, duration: 1, rate: 44100, channels: 2, cover: nil, sacd: nil)
        }
        let index = try await MuseLibraryIndex.build(tracks: Array(tracks.reversed()), roots: [root], sort: .directory)
        XCTAssertEqual(index.albums.map(\.title), ["Album 0", "Album 1", "Album 2"])
        XCTAssertEqual(index.albums.flatMap(\.songs), tracks)
        XCTAssertEqual(index.artists.first?.albumIDs.count, 3)
        XCTAssertEqual(index.folders.first?.children?.count, 3)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let cache = ["fixture": MusicLibrary.Entry(modified: Date(), bytes: 0, songs: tracks, rootPaths: [root.path])]
        let writer = MusicLibrary.CacheWriter()
        try await writer.save(cache, to: url)
        let persisted = try JSONDecoder().decode(MusicLibrary.Index.self, from: Data(contentsOf: url))
        XCTAssertEqual(persisted["fixture"]?.songs, tracks)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await writer.save([:], to: url)
        }
        do { try await cancelled.value; XCTFail("Cancelled scan overwrote the cache") }
        catch is CancellationError {}
        XCTAssertEqual(try JSONDecoder().decode(MusicLibrary.Index.self, from: Data(contentsOf: url))["fixture"]?.songs, tracks)
    }

    @MainActor func testLargeLibraryIndexAndPersistenceKeepMainActorResponsive() async throws {
        let root = URL(fileURLWithPath: "/Music")
        let tracks = (0..<50_000).map { i in
            Song(url: root.appendingPathComponent("Album \(i / 10)/\(i).flac"),
                 title: "Track \(i)", artist: "Artist", album: "Album \(i / 10)", albumArtist: "Artist",
                 disc: 1, number: i % 10, duration: 1, rate: 44100, channels: 2, cover: nil, sacd: nil)
        }
        let cache = Dictionary(uniqueKeysWithValues: tracks.map {
            ($0.id, MusicLibrary.Entry(modified: Date(), bytes: 0, songs: [$0], rootPaths: [root.path]))
        })
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        var longest = Duration.zero, ticks = 0
        let heartbeat = Task {
            var previous = ContinuousClock.now
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(10)) } catch { return }
                let now = ContinuousClock.now
                longest = max(longest, previous.duration(to: now)); ticks += 1; previous = now
            }
        }
        defer { heartbeat.cancel() }
        let index = try await MuseLibraryIndex.build(tracks: tracks, roots: [root], sort: .title)
        try await MusicLibrary.cacheWriter.save(cache, to: url)
        let noMatches = try await index.search.albums(index.albums, artists: index.artists, query: "unmatched",
                                                     artist: nil, includeParticipation: false)
        let rows = try await index.search.tracks(in: root, query: "")
        let sorted = try await MuseLibraryWork.sorted(rows, using: [KeyPathComparator(\Song.museTitle, order: .reverse)])
        XCTAssertEqual(index.albums.count, 5000)
        XCTAssertTrue(noMatches.isEmpty)
        XCTAssertEqual(sorted.count, tracks.count)
        XCTAssertEqual(sorted.first?.title, "Track 49999")
        XCTAssertGreaterThan(ticks, 0)
        print("50,000-song index/cache/search/folder/sort: longest main-actor heartbeat gap \(longest)")
        XCTAssertLessThan(longest, .milliseconds(200))
    }

    func testBackgroundSearchPreservesTokensArtistsFoldersAndCancellation() async throws {
        let first = Song(url: URL(fileURLWithPath: "/Music/CD1/01.flac"), title: "Café Song",
                         artist: "Guest", album: "Summer", albumArtist: "Owner", disc: 1, number: 1,
                         duration: 1, rate: 44100, channels: 2, cover: nil, sacd: nil)
        let second = Song(url: URL(fileURLWithPath: "/MusicOther/02.flac"), title: "Another",
                          artist: "Other", album: "Winter", albumArtist: "Other", disc: 1, number: 2,
                          duration: 1, rate: 44100, channels: 2, cover: nil, sacd: nil)
        let songs = [first, second]
        let index = try await MuseLibraryIndex.build(tracks: songs, roots: [], sort: .title)
        for query in ["cafe owner", "  SUMMER  guest ", "01.flac", "Other", "missing"] {
            let actual = try await index.search.albums(index.albums, artists: index.artists, query: query,
                                                       artist: nil, includeParticipation: false)
            XCTAssertEqual(actual, index.albums.filter { $0.songs.contains { $0.museMatches(query) } })
        }
        let credited = try await index.search.albums(index.albums, artists: index.artists, query: "",
                                                     artist: "Guest", includeParticipation: false)
        let participated = try await index.search.albums(index.albums, artists: index.artists, query: "",
                                                         artist: "Guest", includeParticipation: true)
        XCTAssertTrue(credited.isEmpty)
        XCTAssertEqual(participated.flatMap(\.songs), [first])
        let folder = try await index.search.tracks(in: URL(fileURLWithPath: "/Music"), query: "cafe")
        XCTAssertEqual(folder, [first])
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await index.search.tracks(in: URL(fileURLWithPath: "/Music"), query: "")
        }
        do { _ = try await cancelled.value; XCTFail("Cancelled query published results") }
        catch is CancellationError {}
    }

    @MainActor func testAlbumArrowNavigationAcrossPartialRows() {
        typealias Wall = MuseCoverWall<MuseArtist>
        XCTAssertEqual(Wall.destination(from: nil, key: .downArrow, columns: 4, count: 10), 0)
        XCTAssertEqual(Wall.destination(from: 3, key: .rightArrow, columns: 4, count: 10), 4)
        XCTAssertEqual(Wall.destination(from: 4, key: .leftArrow, columns: 4, count: 10), 3)
        XCTAssertEqual(Wall.destination(from: 6, key: .downArrow, columns: 4, count: 10), 9)
        XCTAssertEqual(Wall.destination(from: 9, key: .downArrow, columns: 4, count: 10), 9)
        XCTAssertEqual(Wall.destination(from: 9, key: .upArrow, columns: 3, count: 10), 6)
    }

    @MainActor func testMuteRestoresVolumeAcrossRelaunchAndHonorsSliderChanges() {
        let suite = UUID().uuidString
        let prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite) }
        let model = MuseModel(preferences: prefs, activate: false)
        model.volume = 0.35
        model.toggleMute()
        XCTAssertEqual(model.volume, 0)
        let restored = MuseModel(preferences: prefs, activate: false)
        restored.toggleMute()
        XCTAssertEqual(restored.volume, 0.35)
        restored.volume = 0.18
        restored.toggleMute()
        restored.toggleMute()
        XCTAssertEqual(restored.volume, 0.18)
    }

    func song(_ n: Int) -> Song {
        Song(url: URL(fileURLWithPath: "/test/\(n).flac"), title: "\(n)", artist: "artist",
             album: "album", albumArtist: "artist", disc: 1, number: n,
             duration: 10, rate: 44100, channels: 2, cover: nil, sacd: nil)
    }

    func testPlaybackActivityBalancesLifetimesWithoutKeepingDisplayAwake() {
        var starts = 0, ends = 0
        var activity: PlaybackActivity? = PlaybackActivity(begin: { options in
            XCTAssertTrue(options.contains(.idleSystemSleepDisabled))
            XCTAssertFalse(options.contains(.idleDisplaySleepDisabled))
            starts += 1
            return NSObject()
        }, end: { _ in ends += 1 })
        activity?.setActive(false)
        XCTAssertEqual(starts, 0); XCTAssertEqual(ends, 0)
        activity?.setActive(true); activity?.setActive(true)
        XCTAssertEqual(starts, 1); XCTAssertEqual(ends, 0)
        activity?.setActive(false); activity?.setActive(false)
        XCTAssertEqual(starts, 1); XCTAssertEqual(ends, 1)
        activity?.setActive(true)
        XCTAssertEqual(starts, 2)
        activity = nil
        XCTAssertEqual(ends, 2)
    }

    @MainActor func testPlaybackSleepProtectionReleasesWhenOutputIsUnavailable() throws {
        let suite = UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        prefs.set("missing-output-\(suite)", forKey: "outputUID")
        var starts = 0, ends = 0
        let activity = PlaybackActivity(begin: { _ in starts += 1; return NSObject() }, end: { _ in ends += 1 })
        let model = MuseModel(preferences: prefs, activate: false, playbackActivity: activity)
        defer { model.shutdown() }
        XCTAssertEqual(starts, 0)
        model.play([song(1)], from: song(1))
        XCTAssertFalse(model.playing)
        XCTAssertEqual(model.notice, L10n.text("output.unavailable"))
        XCTAssertEqual(starts, 1); XCTAssertEqual(ends, 1)
        model.shutdown()
        XCTAssertEqual(ends, 1)
    }

    @MainActor func testRepeatModesHandleCompletionAndManualSkip() {
        let model = MuseModel(preferences: UserDefaults(suiteName: UUID().uuidString)!, activate: false)
        defer { model.shutdown() }
        let songs = (1...4).map(song)
        model.play(songs, from: songs[1])
        model.setPlaybackMode(.repeatOne)
        model.trackFinished()
        XCTAssertEqual(model.current, songs[1])
        XCTAssertEqual(model.upcoming, Array(songs.suffix(2)))
        model.next()
        XCTAssertEqual(model.current, songs[2])
        model.removeQueued(at: [0])
        model.setPlaybackMode(.repeatAll)
        model.trackFinished()
        XCTAssertEqual(model.current, songs[0])
        XCTAssertEqual(model.upcoming, [songs[1], songs[2]])
    }

    @MainActor func testShufflePlaysWholeListOnceStartingInMiddle() {
        let prefs = UserDefaults(suiteName: UUID().uuidString)!
        let model = MuseModel(preferences: prefs, activate: false)
        defer { model.shutdown() }
        let songs = (1...8).map(song)
        model.play(songs + [songs[1]], from: songs[3])
        model.setPlaybackMode(.shuffle)
        model.enqueue([songs[3], songs[7]], next: false)
        XCTAssertEqual(model.current, songs[3])
        XCTAssertEqual(MuseModel(preferences: prefs, activate: false).playbackMode, .shuffle)
        let round = [songs[3]] + model.upcoming
        XCTAssertEqual(round.count, songs.count)
        XCTAssertEqual(Set(round), Set(songs))
        for expected in round {
            XCTAssertEqual(model.current, expected)
            model.trackFinished()
        }
        XCTAssertNil(model.current)
        XCTAssertFalse(model.playing)
    }

    @MainActor func testMediaKeysRespectPausedStateAndQueueOrder() {
        let model = MuseModel(preferences: UserDefaults(suiteName: UUID().uuidString)!, activate: false)
        defer { model.shutdown() }
        XCTAssertEqual(MediaKeyAction.toggle.perform(on: model), .noSuchContent)
        let songs = (1...3).map(song)
        model.enqueue(songs, next: false)
        XCTAssertEqual(MediaKeyAction.pause.perform(on: model), .success)
        XCTAssertNil(model.current)
        XCTAssertEqual(MediaKeyAction.play.perform(on: model), .success)
        XCTAssertEqual(model.current, songs[0])
        XCTAssertEqual(MediaKeyAction.next.perform(on: model), .success)
        XCTAssertEqual(model.current, songs[1])
        XCTAssertEqual(MediaKeyAction.previous.perform(on: model), .success)
        XCTAssertEqual(model.current, songs[0])
        XCTAssertEqual(MediaKeyAction.pause.perform(on: model), .success)
        XCTAssertEqual(MediaKeyAction.pause.perform(on: model), .success)
        XCTAssertFalse(model.playing)
        XCTAssertEqual(model.upcoming, Array(songs.dropFirst()))
    }

    @MainActor func testQueueSnapshotAndNonInterruptingEdits() {
        let prefs = UserDefaults(suiteName: UUID().uuidString)!
        let model = MuseModel(preferences: prefs, activate: false)
        let songs = (1...5).map(song)
        model.play(songs, from: songs[2]); model.shutdown()
        XCTAssertEqual(model.current, songs[2])
        XCTAssertEqual(model.upcoming, Array(songs.suffix(2)))
        model.enqueue([songs[0]], next: true); model.enqueue([songs[1]], next: false)
        model.moveQueued(from: [0], to: 4)
        XCTAssertEqual(model.upcoming.map(\.number), [4,5,2,1])
        model.removeQueued(at: [0,2])
        XCTAssertEqual(model.upcoming.map(\.number), [5,1])
        XCTAssertEqual(model.current, songs[2])
    }

    @MainActor func testScrubbingPreservesTrackAndQueueAndIgnoresStaleRelease() {
        let model = MuseModel(preferences: UserDefaults(suiteName: UUID().uuidString)!, activate: false)
        defer { model.shutdown() }
        let songs = (1...3).map(song)
        model.play(songs, from: songs[0])
        let midpoint = model.beginScrub()
        model.finishScrub(midpoint, at: 5)
        XCTAssertEqual(model.current, songs[0]); XCTAssertEqual(model.position, 5)
        XCTAssertEqual(model.upcoming, Array(songs.dropFirst()))
        model.finishScrub(model.beginScrub(), at: 10)
        XCTAssertFalse(model.playing); XCTAssertEqual(model.current, songs[0]); XCTAssertEqual(model.position, 10)
        model.finishScrub(model.beginScrub(), at: 2)
        XCTAssertFalse(model.playing); XCTAssertEqual(model.position, 2)
        let stale = model.beginScrub()
        model.next()
        model.finishScrub(stale, at: 8)
        XCTAssertEqual(model.current, songs[1]); XCTAssertEqual(model.position, 0)
    }

    @MainActor func testLiveSharedPCMSeeksKeepQueuedTrack() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let url: URL
        if let path = ProcessInfo.processInfo.environment["MUSE_SEEK_TEST_FILE"] {
            url = URL(fileURLWithPath: path)
        } else {
            url = tmp.appendingPathComponent("seek.flac")
            let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2))
            let file = try AVAudioFile(forWriting: url, settings: [
                AVFormatIDKey: kAudioFormatFLAC, AVSampleRateKey: format.sampleRate,
                AVNumberOfChannelsKey: 2, AVEncoderBitDepthHintKey: 24
            ])
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44100))
            buffer.frameLength = 44100
            for _ in 0..<12 { try file.write(from: buffer) }
        }
        let file = try AVAudioFile(forReading: url)
        let duration = Double(file.length) / file.processingFormat.sampleRate
        let first = Song(url: url, title: "Seek", artist: "", album: "", albumArtist: "", disc: 1, number: 1,
                         duration: duration / 2, rate: file.processingFormat.sampleRate, channels: 2, cover: nil, sacd: nil)
        let next = song(2), prefs = UserDefaults(suiteName: UUID().uuidString)!
        prefs.set(0.0, forKey: "volume"); prefs.set(false, forKey: "preferExclusivePCM"); prefs.set(false, forKey: "matchUSBRate")
        var playbackActivities = 0
        let activity = PlaybackActivity(begin: { _ in playbackActivities += 1; return NSObject() },
                                        end: { _ in playbackActivities -= 1 })
        let model = MuseModel(preferences: prefs, directory: tmp, playbackActivity: activity)
        defer { model.shutdown() }
        guard model.effectiveDevice != nil else { throw XCTSkip("No PCM output available") }
        let gate = DispatchSemaphore(value: 0)
        let restoring = expectation(description: "Previous exclusive output is restoring")
        ExclusiveAudioControl.queue.async {
            restoring.fulfill()
            XCTAssertEqual(gate.wait(timeout: .now() + 3), .success)
        }
        defer { gate.signal() }
        await fulfillment(of: [restoring], timeout: 1)
        model.play([first, next], from: first)
        XCTAssertEqual(playbackActivities, 1)
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(model.signal, L10n.text("status.preparing"))
        XCTAssertEqual(model.position, 0)
        model.toggle()
        XCTAssertFalse(model.playing)
        XCTAssertEqual(playbackActivities, 0)
        gate.signal()
        await ExclusiveAudioControl.drain()
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertFalse(model.playing)
        XCTAssertEqual(model.position, 0)
        model.toggle()
        XCTAssertEqual(playbackActivities, 1)
        func waitForPlayback(after seconds: Double) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while model.position <= seconds + 0.1, model.current == first, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(50))
            }
            XCTAssertGreaterThan(model.position, seconds + 0.1)
            XCTAssertLessThan(model.position, seconds + 3)
            XCTAssertEqual(model.current, first)
            XCTAssertEqual(model.upcoming, [next])
        }
        try await waitForPlayback(after: 0)
        XCTAssertEqual(model.playbackClock.duration, duration, accuracy: 0.01)
        for fraction in [0.5, 0.8, 0.25] {
            let target = duration * fraction
            let started = ContinuousClock.now
            model.finishScrub(model.beginScrub(), at: target)
            try await waitForPlayback(after: target)
            let latency = started.duration(to: .now)
            print("Seek to \(Int(target))s: playback clock advanced after \(latency)")
            XCTAssertLessThan(latency, .seconds(1.5))
            XCTAssertEqual(playbackActivities, 1)
        }
        model.removeQueued(at: IndexSet(integer: 0))
        model.trackFinished()
        XCTAssertFalse(model.playing)
        XCTAssertEqual(playbackActivities, 0)
        model.play([first], from: first)
        XCTAssertEqual(playbackActivities, 1)
        model.shutdown()
        XCTAssertEqual(playbackActivities, 0)
    }

    func testAlbumWallSortUsesAlbumDirectoryAndAlbumArtist() {
        func album(_ title: String, _ path: String, _ credit: String) -> MuseAlbum {
            let song = Song(url: URL(fileURLWithPath: "/Music/\(path)/1.flac"), title: "Track", artist: "Performer",
                            album: title, albumArtist: credit, disc: 1, number: 1, duration: 10, rate: 44100,
                            channels: 2, cover: nil, sacd: nil)
            return MuseAlbum(id: song.albumID, songs: [song])
        }
        let albums = [album("B", "Set 1/CD3", "Z"), album("A", "Set 10/CD1", "Y"), album("C", "Set 2/CD2", "X")]
        XCTAssertEqual(albums.sorted(by: MuseAlbumSort.title.precedes).map(\.title), ["A", "B", "C"])
        XCTAssertEqual(albums.sorted(by: MuseAlbumSort.directory.precedes).map(\.title), ["B", "C", "A"])
        XCTAssertEqual(albums.sorted(by: MuseAlbumSort.artist.precedes).map(\.title), ["C", "A", "B"])
    }

    func testArtistWallMatchesExactAlbumCreditRatherThanOtherMetadata() {
        func album(_ title: String, _ credit: String) -> MuseAlbum {
            let song = Song(url: URL(fileURLWithPath: "/\(title)/1.flac"), title: "Alexis Cole", artist: "Performer",
                            album: title, albumArtist: credit, disc: 1, number: 1, duration: 10, rate: 44100,
                            channels: 2, cover: nil, sacd: nil)
            return MuseAlbum(id: song.albumID, songs: [song])
        }

        let albums = [album("A", "Alexis Cole"), album("B", " alexis cole "), album("C", "Alexis Cole Trio"),
                      album("Alexis Cole", "Other")]
        XCTAssertEqual(albums.filter { $0.matchesArtist("Alexis Cole") }.map(\.title), ["A", "B"])
    }

    func testArtistDirectoryIncludesGuestsAndUsesFirstAlbumCover() {
        func track(_ album: String, _ artist: String, _ credit: String) -> Song {
            Song(url: URL(fileURLWithPath: "/\(album)/\(artist).flac"), title: "Track", artist: artist,
                 album: album, albumArtist: credit, disc: 1, number: 1, duration: 10, rate: 44100,
                 channels: 2, cover: URL(fileURLWithPath: "/\(album)/cover.jpg"), sacd: nil)
        }
        let solo = MuseAlbum(id: "solo", songs: [track("Z", "Guest", "Guest")])
        let compilation = MuseAlbum(id: "comp", songs: [track("A", " guest ", "Band"), track("A", "Other", "Band")])
        let artists = MuseArtist.list(from: [solo, compilation])
        XCTAssertEqual(artists.map(\.id), ["band", "guest", "other"])
        XCTAssertEqual(artists[1].albumIDs, ["solo", "comp"])
        XCTAssertEqual(artists[1].cover, compilation.cover)
        XCTAssertEqual(artists[0].albumIDs, ["comp"])
    }

    func testCompilationGroupsPerformersAndDiscsButSeparatesEditions() {
        func track(_ path: String, _ performer: String, album: String = "Classics") -> Song {
            Song(url: URL(fileURLWithPath: path), title: performer, artist: performer, album: album,
                 albumArtist: performer, disc: 0, number: 1, duration: 10, rate: 44100, channels: 2, cover: nil, sacd: nil)
        }
        let a = track("/Music/Edition/CD1/A.flac", "A"), b = track("/Music/Edition/Disc 2/B.flac", "B")
        let c = track("/Music/Edition/C.flac", "C")
        XCTAssertEqual(a.albumID, b.albumID)
        XCTAssertEqual(a.albumID, c.albumID)
        XCTAssertNotEqual(a.albumID, track("/Music/Other/CD1/A.flac", "A").albumID)
        XCTAssertNotEqual(a.albumID, track("/Music/Edition/CD1/D.flac", "A", album: "Encore").albumID)
        let album = MuseAlbum(id: a.albumID, songs: [b, a])
        XCTAssertEqual(album.songs.map(\.artist), ["A", "B"])
        XCTAssertEqual(album.artist, L10n.text("library.variousArtists"))
    }

    func testScanReusesMetadataAndDeduplicatesOverlappingRoots() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let library = tmp.appendingPathComponent("Album"), cache = tmp.appendingPathComponent("Cache")
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        let url = library.appendingPathComponent("01.flac")
        var flac = Data("fLaC".utf8)
        flac.append(contentsOf: [0x80,0,0,34])
        var header = Data(repeating: 0, count: 34)
        // STREAMINFO: 44.1 kHz, stereo, 16 bits, one second.
        let fields = (UInt64(44100) << 44) | (1 << 41) | (15 << 36) | 44100
        withUnsafeBytes(of: fields.bigEndian) { header.replaceSubrange(10..<18, with: $0) }
        flac.append(header); try flac.write(to: url)
        let first = try await MusicLibrary.scan(roots: [tmp,library], old: [:], directory: cache) { _ in }
        XCTAssertTrue(first.problems.isEmpty)
        XCTAssertEqual(first.visible.count, 1)
        let s = try XCTUnwrap(first.visible.values.first?.songs.first)
        XCTAssertEqual(s.url.resolvingSymlinksInPath().path, url.resolvingSymlinksInPath().path)
        XCTAssertEqual(s.rate, 44100); XCTAssertEqual(s.duration, 1)
        XCTAssertEqual(s.bitDepth, 16)
        XCTAssertEqual(s.album, "Album")
        let second = try await MusicLibrary.scan(roots: [library], old: first.cache, directory: cache) { _ in }
        XCTAssertEqual(second.visible.values.first?.songs, [s])
        var legacySong = s
        legacySong.flacBits = nil
        let legacy = first.cache.mapValues { MusicLibrary.Entry(modified: $0.modified, bytes: $0.bytes, songs: [legacySong], rootPaths: $0.rootPaths) }
        let upgraded = try await MusicLibrary.scan(roots: [library], old: legacy, directory: cache) { _ in }
        XCTAssertEqual(upgraded.visible.values.first?.songs.first?.bitDepth, 16)
    }

    func testOfflineRootHiddenUntilReconnected() async throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: tmp) }
        let external = tmp.appendingPathComponent("Music"), local = tmp.appendingPathComponent("MusicLocal")
        let cache = tmp.appendingPathComponent("Cache"), detached = tmp.appendingPathComponent("Detached")
        let fixture = try XCTUnwrap(Bundle(for: LibraryTests.self).url(forResource: "tone", withExtension: "flac"))
        for root in [external, local] {
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
            try fm.copyItem(at: fixture, to: root.appendingPathComponent("tone.flac"))
        }
        func scan(_ old: MusicLibrary.Index) async throws -> MusicLibrary.ScanResult {
            try await MusicLibrary.scan(roots: [external, local], old: old, directory: cache) { _ in }
        }
        let first = try await scan([:])
        XCTAssertEqual(first.visible.count, 2)
        try fm.moveItem(at: external, to: detached)
        let offline = try await scan(first.cache)
        XCTAssertEqual(offline.visible.keys.sorted(), first.visible.keys.filter { $0.contains("/MusicLocal/") })
        XCTAssertEqual(offline.cache.count, 2)
        XCTAssertEqual(offline.problems.count, 1)
        XCTAssertEqual(offline.problems.first?.url, external)
        try fm.moveItem(at: detached, to: external)
        try fm.removeItem(at: local.appendingPathComponent("tone.flac"))
        let restored = try await scan(offline.cache)
        XCTAssertEqual(restored.visible.keys.sorted(), first.visible.keys.filter { $0.contains("/Music/") })
        XCTAssertEqual(restored.cache.count, 1)
        XCTAssertTrue(restored.problems.isEmpty)
    }

    func testScanNoticesKeepDistinctFileTargets() async throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: tmp) }
        let roots = ["A", "B"].map { tmp.appendingPathComponent($0) }
        let name = "坏 #1 & 2%20.dsf"
        for root in roots {
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
            try Data("invalid".utf8).write(to: root.appendingPathComponent(name))
        }
        let scan = try await MusicLibrary.scan(roots: roots, old: [:], directory: tmp) { _ in }
        XCTAssertEqual(scan.problems.map { $0.url.resolvingSymlinksInPath().path },
                       roots.map { $0.appendingPathComponent(name).resolvingSymlinksInPath().path })
    }

    @MainActor func testModelPublishesPlayableTracksBeforeScanFinishes() throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: tmp) }
        let root = tmp.appendingPathComponent("Music")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let fixture = try XCTUnwrap(Bundle(for: LibraryTests.self).url(forResource: "tone", withExtension: "flac"))
        for n in 1...4 { try fm.copyItem(at: fixture, to: root.appendingPathComponent("\(n).flac")) }
        let prefs = UserDefaults(suiteName: UUID().uuidString)!
        prefs.set([root.path], forKey: "roots")
        let model = MuseModel(preferences: prefs, directory: tmp, activate: false)
        let partial = expectation(description: "First track visible while scan is active")
        let complete = expectation(description: "All four distinct tracks visible")
        let first = model.$tracks.first { !$0.isEmpty }.sink { rows in
            XCTAssertNotNil(model.busy)
            XCTAssertEqual(rows.map(\.title), ["Signal A"])
            partial.fulfill()
        }
        let all = model.$tracks.first { Set($0.map(\.id)).count == 4 }.sink { _ in complete.fulfill() }
        defer { first.cancel(); all.cancel(); model.shutdown() }
        model.rescan()
        wait(for: [partial, complete], timeout: 10, enforceOrder: true)
    }

    func testRealFLACAndMP3NativeDecodeAndTags() async throws {
        let bundle = Bundle(for: LibraryTests.self)
        for (ext, title) in [("flac","Signal A"), ("mp3","Signal B")] {
            let url = try XCTUnwrap(bundle.url(forResource: "tone", withExtension: ext))
            let songs = try await MusicLibrary.read(url: url, directory: FileManager.default.temporaryDirectory)
            let song = try XCTUnwrap(songs.first)
            XCTAssertEqual(song.title, title); XCTAssertEqual(song.album, "Muse Test")
            XCTAssertEqual(song.artist, "Muse"); XCTAssertEqual(song.rate, 44100)
            let asset = AVURLAsset(url: url)
            let playable = try await asset.load(.isPlayable)
            XCTAssertTrue(playable)
            let audio = try AVAudioFile(forReading: url)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: 4096))
            try audio.read(into: buffer)
            let samples = try XCTUnwrap(buffer.floatChannelData?[0])
            XCTAssertGreaterThan((0..<Int(buffer.frameLength)).map { abs(samples[$0]) }.max() ?? 0, 0.01)
        }
    }
}
