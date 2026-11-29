import XCTest
import AVFoundation
@testable import Muse

final class LibraryTests: XCTestCase {
    func song(_ n: Int) -> Song {
        Song(url: URL(fileURLWithPath: "/test/\(n).flac"), title: "\(n)", artist: "artist",
             album: "album", albumArtist: "artist", disc: 1, number: n,
             duration: 10, rate: 44100, channels: 2, cover: nil, sacd: nil)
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
        let (first, warnings) = try await MusicLibrary.scan(roots: [tmp,library], old: [:], directory: cache) { _ in }
        XCTAssertTrue(warnings.isEmpty)
        XCTAssertEqual(first.count, 1)
        let s = try XCTUnwrap(first.values.first?.songs.first)
        XCTAssertEqual(s.url.resolvingSymlinksInPath().path, url.resolvingSymlinksInPath().path)
        XCTAssertEqual(s.rate, 44100); XCTAssertEqual(s.duration, 1)
        XCTAssertEqual(s.album, "Album")
        let (second, _) = try await MusicLibrary.scan(roots: [library], old: first, directory: cache) { _ in }
        XCTAssertEqual(second.values.first?.songs, [s])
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
