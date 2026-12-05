import XCTest
import AVFoundation
import ImageIO
@testable import Muse

final class LibraryTests: XCTestCase {
    func testVolumeSliderQuantizationPreservesStepsAndClampsRange() {
        XCTAssertEqual(MuseVolumeScale.sliderValue(-20.6, in: -60...0, step: 1), -21)
        XCTAssertEqual(MuseVolumeScale.sliderValue(-20.4, in: -60...0, step: 1), -20)
        XCTAssertEqual(MuseVolumeScale.sliderValue(-21.6, in: -60...0, step: 1), -22)
        XCTAssertEqual(MuseVolumeScale.sliderValue(-61, in: -60...0, step: 1), -60)
        XCTAssertEqual(MuseVolumeScale.sliderValue(1, in: -60...0, step: 1), 0)
        XCTAssertEqual(MuseVolumeScale.sliderValue(19.1, in: 0...100, step: 2.5), 20)
        XCTAssertEqual(MuseVolumeScale.sliderValue(4.9, in: -7...5, step: 2.5), 5)
        XCTAssertEqual(MuseVolumeScale.sliderValue(100, in: 0...100, step: 30), 100)
    }

    @MainActor func testDecibelVolumeStepsAreSymmetricAndPreserveMuteAndPreferences() throws {
        let suite = UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        preferences.set(0.7, forKey: "volume")
        let model = MuseModel(preferences: preferences, activate: false)
        defer { model.shutdown() }
        XCTAssertEqual(model.volume, 0.7, "Existing linear gain preferences must not change on upgrade")
        for start in [-50.0, -20, -6] {
            for step in [1.0, 0.1] {
                model.setVolumeDecibels(start)
                let before = model.volume
                model.setVolumeDecibels(model.volumeDecibels + step)
                XCTAssertEqual(20 * log10(model.volume / before), step, accuracy: 1e-10)
                model.setVolumeDecibels(model.volumeDecibels - step)
                XCTAssertEqual(model.volume, before, accuracy: 1e-10)
            }
        }
        model.setVolumeDecibels(-20.1)
        let beforeMute = model.volume
        model.toggleMute()
        XCTAssertEqual(model.volume, 0)
        XCTAssertEqual(model.volumeDecibels, -.infinity)
        model.toggleMute()
        XCTAssertEqual(model.volume, beforeMute)
        let restored = MuseModel(preferences: preferences, activate: false)
        XCTAssertEqual(restored.volumeDecibels, -20.1, accuracy: 1e-10)
        model.setVolumeDecibels(6)
        XCTAssertEqual(model.volume, 1, "Software volume must not amplify above unity")
        model.setVolumeDecibels(-100)
        XCTAssertEqual(model.volumeDecibels, -60, accuracy: 1e-10)
        let previous = model.volume
        model.setVolumeDecibels(.nan)
        XCTAssertEqual(model.volume, previous)
        XCTAssertNotNil(model.notice)
    }

    private func metadataDirectory() throws -> URL {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let directory = root.appendingPathComponent(".metadata-test-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return directory
    }

    func testMetadataFLACInsertionAndLargePaddingKeepStreamInfoFirst() throws {
        let url = try metadataDirectory().appendingPathComponent("track.flac")
        let audio = Data([0xFF, 0xF8, 1, 2, 3])
        let original = Data("fLaC".utf8) + Data([0x80, 0, 0, 34]) + Data(count: 34) + audio
        try original.write(to: url)
        var file = try FlacFile.read(url)
        file.setVorbisComment(VorbisComment(vendor: "Muse", entries: [("TITLE", "Title")]))
        file.setFrontCover(FlacPicture(pictureType: 3, mimeType: "image/png", description: "",
                                       width: 1, height: 1, depth: 24, colors: 0, data: Data([1])))
        try file.write()
        let written = try FlacFile.read(url)
        XCTAssertEqual(written.blocks.first?.type, FlacBlockType.streamInfo)
        XCTAssertEqual(written.vorbisComment.entries.first?.value, "Title")
        XCTAssertEqual(try Data(contentsOf: url).suffix(audio.count), audio)
        let padded = try file.encodeMetadataArea(targetSize: 0x1_000100)
        let parsed = try FlacFile.parse(Data("fLaC".utf8) + padded + audio, url: url)
        XCTAssertEqual(parsed.audioOffset, padded.count + 4)
        XCTAssertGreaterThan(parsed.blocks.filter { $0.type == FlacBlockType.padding }.count, 1)
        file.setVorbisComment(VorbisComment(vendor: "Muse", entries: [("TITLE", String(repeating: "x", count: 0x1_000000))]))
        let before = try Data(contentsOf: url)
        XCTAssertThrowsError(try file.write())
        XCTAssertEqual(try Data(contentsOf: url), before)
        XCTAssertThrowsError(try VorbisComment.decode(Data([0, 0, 0, 0, 255, 255, 255, 255])))
        try MetadataService().write(MediaMetadata(), to: url)
        XCTAssertNil(try FlacFile.read(url).firstPicture)
    }

    func testMetadataID3CustomTextRoundTripsAndTruncatedTagIsNotOverwritten() throws {
        let url = try metadataDirectory().appendingPathComponent("track.mp3")
        let audio = Data(repeating: 0x55, count: 20)
        try audio.write(to: url)
        try ID3v2File.write(url: url, entries: [("MOOD", "Calm"), ("REPLAYGAIN_TRACK_GAIN", "-3.1 dB")], cover: nil)
        let decoded = try ID3v2File.read(url).decoded()
        XCTAssertEqual(decoded.entries.map(\.key), ["MOOD", "REPLAYGAIN_TRACK_GAIN"])
        XCTAssertEqual(decoded.entries.map(\.value), ["Calm", "-3.1 dB"])
        XCTAssertEqual(try Data(contentsOf: url).suffix(audio.count), audio)
        let frames = [ID3Frame(id: "TIT2", data: ID3Frame.encodeText("Title")),
                      ID3Frame(id: "TRCK", data: ID3Frame.encodeText("2/9"))]
        var unsynchronized = ID3v2File.encodeTag(frames: frames, padding: 0)
        var payload = Data()
        for byte in unsynchronized.dropFirst(10) {
            payload.append(byte)
            if byte == 0xFF { payload.append(0) }
        }
        unsynchronized = Data(unsynchronized.prefix(10)) + payload
        unsynchronized[5] = 0x80
        for i in 0..<4 { unsynchronized[6 + i] = UInt8((payload.count >> ((3 - i) * 7)) & 0x7F) }
        try (unsynchronized + audio).write(to: url)
        for summary in [false, true] {
            let tags = try ID3v2File.read(url, summaryOnly: summary).decoded().entries
            XCTAssertEqual(tags.map(\.value), ["Title", "2", "9"])
        }
        var v4Payload = Data()
        for byte in frames[0].data {
            v4Payload.append(byte)
            if byte == 0xFF { v4Payload.append(0) }
        }
        let v4Frame = Data("TIT2".utf8) + Data([0, 0, 0, UInt8(v4Payload.count), 0, 2]) + v4Payload
        let v4 = Data([0x49, 0x44, 0x33, 4, 0, 0, 0, 0, 0, UInt8(v4Frame.count)]) + v4Frame
        try (v4 + audio).write(to: url)
        for summary in [false, true] {
            XCTAssertEqual(try ID3v2File.read(url, summaryOnly: summary).decoded().entries.first?.value, "Title")
        }
        let front = ID3Frame.encodeAPIC(data: Data([1]), mime: "image/png")
        var back = ID3Frame.encodeAPIC(data: Data([2]), mime: "image/png")
        back[11] = 4
        let pictures = ID3v2File(url: url, frames: [ID3Frame(id: "APIC", data: front), ID3Frame(id: "APIC", data: back)], body: audio)
        XCTAssertEqual(pictures.decoded().cover?.data, Data([1]))
        let truncated = Data([0x49, 0x44, 0x33, 3, 0, 0, 0x7F, 0x7F, 0x7F, 0x7F]) + audio
        try truncated.write(to: url)
        XCTAssertThrowsError(try ID3v2File.write(url: url, entries: [("TITLE", "New")], cover: nil))
        XCTAssertEqual(try Data(contentsOf: url), truncated)
    }

    func testMetadataMalformedContainerWritesLeaveOriginalUntouched() throws {
        let dir = try metadataDirectory()
        let aiff = Data("FORM".utf8) + Data([0, 0, 0, 14]) + Data("AIFFSSND".utf8)
            + Data([0, 0, 0, 100, 1, 2])
        let dff = Data("FRM8".utf8) + Data(repeating: 0, count: 8) + Data("DSD DSD ".utf8)
            + Data(repeating: 0xFF, count: 8) + Data([1, 2])
        let avi = Data("RIFF".utf8) + Data([14, 0, 0, 0]) + Data("AVI LIST".utf8)
            + Data([100, 0, 0, 0, 1, 2])
        for (ext, bytes) in [("aiff", aiff), ("dff", dff), ("avi", avi)] {
            let url = dir.appendingPathComponent("track.\(ext)")
            try bytes.write(to: url)
            XCTAssertThrowsError(try MetadataService().write(MediaMetadata(), to: url))
            XCTAssertEqual(try Data(contentsOf: url), bytes)
        }
        var dsf = Data("DSD ".utf8) + Data([28]) + Data(count: 7)
        dsf += Data([96]) + Data(count: 7) + Data([40]) + Data(count: 7)
        dsf += Data("fmt ".utf8) + Data([52]) + Data(count: 47)
        dsf += Data("data".utf8) + Data([16]) + Data(count: 7) + Data([1, 2, 3, 4])
        let url = dir.appendingPathComponent("track.dsf")
        try dsf.write(to: url)
        XCTAssertThrowsError(try DSFFile.write(url: url, entries: [("TITLE", "New")], cover: nil))
        XCTAssertEqual(try Data(contentsOf: url), dsf)
        dsf.replaceSubrange(20..<28, with: Data(count: 8))
        try dsf.write(to: url)
        try DSFFile.write(url: url, entries: [("TITLE", "New")], cover: nil)
        XCTAssertEqual(try DSFFile.read(url).decoded().entries.first?.value, "New")
        XCTAssertEqual(try Data(contentsOf: url)[92..<96], Data([1, 2, 3, 4]))
    }

    func testMetadataMP4ExtendedHeadersAndSplitMediaOffsets() throws {
        func be(_ value: UInt64, _ count: Int) -> Data {
            Data((0..<count).reversed().map { UInt8(truncatingIfNeeded: value >> (8 * $0)) })
        }
        func atom(_ type: String, _ payload: Data, extended: Bool = false) -> Data {
            if extended { return be(1, 4) + Data(type.utf8) + be(UInt64(payload.count + 16), 8) + payload }
            return be(UInt64(payload.count + 8), 4) + Data(type.utf8) + payload
        }
        func moov(_ offsets: [UInt64], wide: Bool = false) -> Data {
            let table = atom(wide ? "co64" : "stco", Data(count: 4) + be(UInt64(offsets.count), 4)
                             + offsets.reduce(Data()) { $0 + be($1, wide ? 8 : 4) })
            let track = atom("trak", atom("mdia", atom("minf", atom("stbl", table, extended: true))))
            let meta = atom("meta", Data(count: 4) + atom("ilst", Data()), extended: true)
            return atom("moov", track + atom("udta", meta, extended: true), extended: true)
        }
        let url = try metadataDirectory().appendingPathComponent("track.m4a")
        let first = atom("mdat", Data([11, 12, 13]))
        let second = atom("mdat", Data([21, 22, 23]))
        for wide in [false, true] {
            let oldMoov = moov([8, UInt64(first.count + moov([0, 0], wide: wide).count + 8)], wide: wide)
            try (first + oldMoov + second).write(to: url)
            try MP4File.write(url: url, entries: [("TITLE", "New title")], cover: nil)
            let data = try Data(contentsOf: url)
            XCTAssertEqual(try MP4File.read(url).decoded().entries.first?.value, "New title")
            let table = try XCTUnwrap(data.range(of: Data((wide ? "co64" : "stco").utf8))).lowerBound + 12
            let width = wide ? 8 : 4
            func offset(_ start: Int) -> Int { data[start..<start+width].reduce(0) { ($0 << 8) | Int($1) } }
            XCTAssertEqual(offset(table), 8)
            XCTAssertEqual(data[offset(table)], 11)
            XCTAssertEqual(data[offset(table + width)], 21)
        }
        for unsupported in [moov([UInt64(UInt32.max)]) + second,
                            atom("moov", atom("mvex", Data())) + second] {
            try unsupported.write(to: url)
            XCTAssertThrowsError(try MP4File.write(url: url, entries: [("TITLE", "New title")], cover: nil))
            XCTAssertEqual(try Data(contentsOf: url), unsupported)
        }
        let malformed = atom("moov", Data()) + be(1, 4) + Data("mdat".utf8) + be(UInt64.max, 8)
        try malformed.write(to: url)
        XCTAssertThrowsError(try MP4File.write(url: url, entries: [], cover: nil))
        XCTAssertEqual(try Data(contentsOf: url), malformed)
    }

    func testMetadataMatroskaTailTagsPreserveCueOffsetsAndFontAttachments() throws {
        func element(_ id: [UInt8], _ body: Data) -> Data {
            precondition(body.count < 127)
            return Data(id) + Data([0x80 | UInt8(body.count)]) + body
        }
        let header = element([0x1A, 0x45, 0xDF, 0xA3], Data())
        let seek = element([0x11, 0x4D, 0x9B, 0x74],
                           element([0x4D, 0xBB], element([0x53, 0xAB], Data([0x12, 0x54, 0xC3, 0x67]))
                                   + element([0x53, 0xAC], Data(repeating: 0xFF, count: 8))))
        let cluster = element([0x1F, 0x43, 0xB6, 0x75], Data([0xE7, 0x81, 0]))
        let cues = element([0x1C, 0x53, 0xBB, 0x6B], Data([0xBB, 0x80]))
        let font = element([0x61, 0xA7],
                           element([0x46, 0x60], Data("font/ttf".utf8)) + element([0x46, 0x5C], Data("FONT".utf8)))
        let attachments = element([0x19, 0x41, 0xA4, 0x69], font)
        let original = header + element([0x18, 0x53, 0x80, 0x67], seek + cluster + cues + attachments)
        let url = try metadataDirectory().appendingPathComponent("track.mka")
        try original.write(to: url)
        XCTAssertNil(try MatroskaFile.read(url).cover)
        let clusterOffset = try XCTUnwrap(original.range(of: cluster)).lowerBound
        let cuesOffset = try XCTUnwrap(original.range(of: cues)).lowerBound
        for title in ["First", "Second"] {
            try MatroskaFile.write(url: url, entries: [("TITLE", title)], cover: (Data([1, 2, 3]), "image/png"))
            let data = try Data(contentsOf: url)
            XCTAssertEqual(data.range(of: cluster)?.lowerBound, clusterOffset)
            XCTAssertEqual(data.range(of: cues)?.lowerBound, cuesOffset)
            XCTAssertNotNil(data.range(of: font))
            XCTAssertEqual(try MatroskaFile.read(url).entries.first?.value, title)
            XCTAssertEqual(try MatroskaFile.read(url, summaryOnly: true).entries.first?.value, title)
            XCTAssertEqual(try MatroskaFile.read(url).cover?.data, Data([1, 2, 3]))
        }
        let live = header + Data([0x18, 0x53, 0x80, 0x67, 0xFF, 0x1F, 0x43, 0xB6, 0x75, 0xFF, 0])
        try live.write(to: url)
        XCTAssertThrowsError(try MatroskaFile.write(url: url, entries: [("TITLE", "New")], cover: nil))
        XCTAssertEqual(try Data(contentsOf: url), live)
    }

    func testMetadataImageWritePreservesAllFrames() throws {
        let url = try metadataDirectory().appendingPathComponent("animation.gif")
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, "com.compuserve.gif" as CFString, 2, nil))
        let context = try XCTUnwrap(CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8,
                                              bytesPerRow: 8, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        for color in [CGColor(red: 1, green: 0, blue: 0, alpha: 1), CGColor(red: 0, green: 0, blue: 1, alpha: 1)] {
            context.setFillColor(color)
            context.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
            CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        }
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        try ImageFile.write(url: url, entries: [])
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        XCTAssertEqual(CGImageSourceGetCount(source), 2)
        let tiff = url.deletingPathExtension().appendingPathExtension("tiff")
        let tiffDestination = try XCTUnwrap(CGImageDestinationCreateWithURL(tiff as CFURL, "public.tiff" as CFString, 1, nil))
        CGImageDestinationAddImage(tiffDestination, try XCTUnwrap(context.makeImage()), [
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFArtist: "Doe, Jane"],
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifISOSpeedRatings: [100]]
        ] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(tiffDestination))
        let entries = try ImageFile.read(tiff).entries
        try ImageFile.write(url: tiff, entries: entries)
        let saved = try ImageFile.read(tiff)
        XCTAssertEqual(saved.entries.first { $0.key == "TIFF:Artist" }?.value, "Doe, Jane")
        XCTAssertEqual(saved.entries.first { $0.key == "EXIF:ISOSpeedRatings" }?.value, "100")
        try ImageFile.write(url: tiff, entries: [])
        XCTAssertNil(try ImageFile.read(tiff).entries.first { $0.key == "TIFF:Artist" })
    }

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

    @MainActor func testScrubbingUnknownDurationResumesBeforeTransportRuns() throws {
        let suite = UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        prefs.set("test-scrub-output", forKey: "outputUID")
        let device = MuseDevice(id: 0, uid: "test-scrub-output", name: "Test Output", detail: "", rates: [])
        let model = MuseModel(preferences: prefs, activate: false, deviceProvider: { [device] })
        defer { model.shutdown() }
        let track = Song(url: URL(fileURLWithPath: "/missing/unknown.flac"), title: "Unknown", artist: "",
                         album: "", albumArtist: "", disc: 1, number: 1, duration: 0,
                         rate: 44100, channels: 2, cover: nil, sacd: nil)
        model.play([track], from: track)
        let scrub = model.beginScrub()
        model.finishScrub(scrub, at: 5)
        XCTAssertTrue(model.playing)
        XCTAssertEqual(model.position, 5)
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
