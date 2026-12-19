import XCTest
@testable import Muse

final class DecoderTests: XCTestCase {
    func testOggScanUsesCodecHeaderAndRejectsInvalidChannelMapping() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try XCTUnwrap(Bundle(for: DecoderTests.self).url(forResource: "tone", withExtension: "opus"))
        var data = try Data(contentsOf: source)
        let url = root.appendingPathComponent("track.OGA")
        try data.write(to: url)
        let result = try await MusicLibrary.scan(roots: [root], old: [:], directory: root.appendingPathComponent("cache")) { _ in }
        XCTAssertTrue(result.problems.isEmpty)
        XCTAssertEqual(result.visible.values.first?.songs.first?.title, "MuseOpus")
        XCTAssertEqual(result.visible.values.first?.songs.first?.museFileType, "OGG (Opus)")
        let header = try XCTUnwrap(data.range(of: Data("OpusHead".utf8)))
        data[header.upperBound + 1] = 3 // Mapping family zero allows only mono or stereo.
        try data.write(to: url)
        XCTAssertThrowsError(try OggAudio.read(url))
    }

    func testOggCodecMigratesOldCacheAndReachesPeerCatalog() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try XCTUnwrap(Bundle(for: DecoderTests.self).url(forResource: "tone", withExtension: "opus"))
        try FileManager.default.copyItem(at: source, to: root.appendingPathComponent("track.ogg"))
        let directory = root.appendingPathComponent("cache")
        let first = try await MusicLibrary.scan(roots: [root], old: [:], directory: directory) { _ in }
        var old = try XCTUnwrap(first.cache.values.first?.songs.first)
        old.oggCodec = nil
        XCTAssertEqual(old.museFileType, "OGG")
        let legacy = first.cache.mapValues {
            MusicLibrary.Entry(modified: $0.modified, bytes: $0.bytes, songs: [old], rootPaths: $0.rootPaths)
        }
        let migrated = try await MusicLibrary.scan(roots: [root], old: legacy, directory: directory) { _ in }
        let song = try XCTUnwrap(migrated.visible.values.first?.songs.first)
        XCTAssertEqual(song.museFileType, "OGG (Opus)")
        XCTAssertEqual(song.addedAt, old.addedAt)

        let data = try PropertyListEncoder().encode(LANAudio.makeCatalog([song]).0)
        let catalog = try PropertyListDecoder().decode([LANTrack].self, from: data)
        let peer = try XCTUnwrap(RemoteLibrary.Index(catalog, peer: "test").albums.first?.songs.first)
        XCTAssertEqual(peer.url.pathExtension, "ogg")
        XCTAssertEqual(peer.museFileType, "OGG (Opus)")
    }

    func testOggRejectsTruncatedFinalPage() throws {
        let source = try XCTUnwrap(Bundle(for: DecoderTests.self).url(forResource: "tone", withExtension: "ogg"))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).ogg")
        try Data(contentsOf: source).dropLast().write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertThrowsError(try OggAudio.read(url))
    }

    func testOggLibraryAndBundledPlayback() async throws {
        let decoder = try XCTUnwrap(Bundle.main.url(forAuxiliaryExecutable: "muse-decoder"))
        for (ext, codec, rate) in [("ogg", "Vorbis", 44100), ("opus", "Opus", 48000)] {
            let url = try XCTUnwrap(Bundle(for: DecoderTests.self).url(forResource: "tone", withExtension: ext))
            let songs = try await MusicLibrary.read(url: url, directory: FileManager.default.temporaryDirectory)
            let song = try XCTUnwrap(songs.first)
            XCTAssertTrue(song.isOgg)
            XCTAssertEqual(song.museFileType, "OGG (\(codec))")
            XCTAssertTrue(song.museFormat.hasPrefix("OGG (\(codec)) · "))
            XCTAssertEqual(song.title, "Muse" + codec)
            XCTAssertEqual(song.rate, Double(rate))
            XCTAssertEqual(song.channels, 2)
            XCTAssertEqual(song.duration, 1, accuracy: 0.002)
            let head = try await PCMHead.decode(url, rate: rate, executable: decoder)
            XCTAssertEqual(Double(head.data.count / 8) / Double(rate), song.duration, accuracy: 0.005)
            XCTAssertTrue(head.data.contains { $0 != 0 })
        }
    }

    func testRetaggingThroughSymlinkKeepsLinkAndCopiesEntireAudioBody() throws {
        let fm = FileManager.default
        let cache = try fm.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let dir = cache.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: dir) }
        let track = dir.appendingPathComponent("track.mp3"), alias = dir.appendingPathComponent("alias.mp3")
        let body = Data(repeating: 0x55, count: 4096)
        try body.write(to: track)
        try fm.createSymbolicLink(atPath: alias.path, withDestinationPath: track.lastPathComponent)
        try ID3v2File.write(url: alias, entries: [("TITLE", "Renamed")], cover: nil)
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: alias.path), "track.mp3")
        let parsed = try ID3v2File.parse(Data(contentsOf: track), url: track)
        XCTAssertEqual(parsed.decoded().entries.first?.value, "Renamed")
        XCTAssertEqual(parsed.body, body)
    }

    func testMP4ReadsUTF16TitleAndReportsLostPayload() throws {
        func atom(_ type: String, _ payload: Data) -> Data {
            withUnsafeBytes(of: UInt32(payload.count + 8).bigEndian) { Data($0) }
                + type.data(using: .isoLatin1)! + payload
        }
        let value = try XCTUnwrap("夜曲".data(using: .utf16BigEndian))
        let payload = atom("data", Data([0, 0, 0, 2, 0, 0, 0, 0]) + value)
        let title = atom("©nam", payload)
        let bytes = atom("moov", atom("udta", atom("meta", Data(count: 4) + atom("ilst", title))))
        let dir = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask,
                                               appropriateFor: nil, create: true)
        let url = dir.appendingPathComponent("\(UUID()).m4a")
        try bytes.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = try MP4File.read(url)
        XCTAssertEqual(try file.decoded(summaryOnly: true).entries.first?.value, "夜曲")
        try Data(bytes.dropLast()).write(to: url)
        XCTAssertThrowsError(try file.decoded())
    }

    func testMissingImageDoesNotReadAsEmptyMetadata() async throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("\(UUID()).png")
        do { _ = try await MetadataService().readSummary(url); XCTFail("Missing image returned a summary") }
        catch {}
        do { _ = try await MetadataService().readAll(url); XCTFail("Missing image returned technical info") }
        catch {}
    }

    func testDSTCompressedDFFUsesFrameCountForDuration() async throws {
        func chunk(_ tag: String, _ payload: Data) -> Data {
            Data(tag.utf8) + withUnsafeBytes(of: UInt64(payload.count).bigEndian) { Data($0) }
                + payload + Data(count: payload.count % 2)
        }
        let sound = Data("SND ".utf8) + chunk("FS  ", Data([0, 0x2b, 0x11, 0]))
            + chunk("CHNL", Data([0, 6]) + Data("SLFTSRGTC   LFE LS  RS  ".utf8))
            + chunk("CMPR", Data("DST ".utf8) + Data([3]) + Data("DST".utf8))
        let frame = Data([0xfc, 0, 0, 0, 0x20]) + Data(count: 159)
        let dst = chunk("FRTE", Data([0, 0, 0, 1, 0, 75])) + chunk("DSTF", frame)
        let file = chunk("FRM8", Data("DSD ".utf8) + chunk("FVER", Data([1, 5, 0, 0]))
                         + chunk("PROP", sound) + chunk("DST ", dst))
        let dir = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask,
                                               appropriateFor: nil, create: true)
        let url = dir.appendingPathComponent("\(UUID()).dff")
        try file.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let (_, info) = try await MetadataService().readAll(url)
        XCTAssertEqual(info.codec, "DST")
        XCTAssertEqual(info.durationSeconds, 1.0 / 75)
        XCTAssertEqual(try XCTUnwrap(info.bitrate), Double(file.count) * 8 * 75, accuracy: 0.001)
    }

    func testDeepDSD512SeeksHaveBoundedLatencyAndInputIO() throws {
        let decoder = try XCTUnwrap(Bundle.main.url(forAuxiliaryExecutable: "muse-decoder"))
        let rate = 44100 * 512, blocks = (rate * 120 + 32767) / 32768
        var header = Data()
        func le<T: FixedWidthInteger>(_ n: T) { withUnsafeBytes(of: n.littleEndian) { header.append(contentsOf: $0) } }
        header.append(Data("DSD ".utf8)); le(UInt64(28)); le(UInt64(92 + blocks * 8192)); le(UInt64(0))
        header.append(Data("fmt ".utf8)); le(UInt64(52))
        for n: UInt32 in [1, 0, 2, 2, UInt32(rate), 1] { le(n) }
        le(UInt64(blocks * 32768)); le(UInt32(4096)); le(UInt32(0))
        header.append(Data("data".utf8)); le(UInt64(12 + blocks * 8192))
        func be<T: FixedWidthInteger>(_ number: T) -> Data {
            withUnsafeBytes(of: number.bigEndian) { Data($0) }
        }
        func chunk(_ tag: String, _ value: Data) -> Data {
            Data(tag.utf8) + be(UInt64(value.count)) + value + Data(repeating: 0, count: value.count % 2)
        }
        let properties = chunk("PROP", Data("SND ".utf8) + chunk("FS  ", be(UInt32(rate)))
                               + chunk("CHNL", be(UInt16(2)) + Data("SLFTSRGT".utf8))
                               + chunk("CMPR", Data("DSD ".utf8) + Data([0])))
        let body = Data("DSD ".utf8) + chunk("FVER", be(UInt32(0x01050000))) + properties
            + Data("DSD ".utf8) + be(UInt64(blocks * 8192))
        let dff = Data("FRM8".utf8) + be(UInt64(body.count + blocks * 8192)) + body
        for (ext, header) in [("dsf", header), ("dff", dff)] {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).\(ext)")
            defer { try? FileManager.default.removeItem(at: url) }
            try header.write(to: url)
            let file = try FileHandle(forWritingTo: url)
            try file.truncate(atOffset: UInt64(header.count + blocks * 8192))
            try file.close()
            let log = url.appendingPathExtension("log")
            defer { try? FileManager.default.removeItem(at: log) }
            for offset in [0.0, 60.0, 110.0] {
                try Data().write(to: log)
                let diagnostic = try FileHandle(forWritingTo: log)
                defer { try? diagnostic.close() }
                let process = Process(), pipe = Pipe()
                var args = PCMHead.arguments(url, rate: 88200, start: offset)
                args[try XCTUnwrap(args.firstIndex(of: "-loglevel")) + 1] = "debug"
                args.removeLast(); args += ["-t", "0.05", "pipe:1"]
                process.executableURL = decoder; process.arguments = args
                process.standardOutput = pipe; process.standardError = diagnostic
                let start = ContinuousClock.now
                try process.run()
                let output = pipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                let elapsed = start.duration(to: .now)
                let lines = try String(contentsOf: log, encoding: .utf8).split(separator: "\n")
                let stats = try XCTUnwrap(lines.last { $0.contains(" bytes read,") }).components(separatedBy: "Statistics: ")
                let bytes = try XCTUnwrap(Int(try XCTUnwrap(stats.last?.split(separator: " ").first)))
                print("\(ext) DSD512 seek to \(offset)s: \(elapsed), \(bytes) input bytes")
                XCTAssertEqual(process.terminationStatus, 0)
                XCTAssertEqual(output.count, 4410 * 8)
                XCTAssertLessThan(elapsed, .seconds(2))
                XCTAssertLessThan(bytes, 16 * 1024 * 1024, "Seeking must not scan the preceding audio")
            }
        }
    }

    func testPrerolledDSDSeekMatchesLinearDecode() throws {
        let decoder = try XCTUnwrap(Bundle.main.url(forAuxiliaryExecutable: "muse-decoder"))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let sampleRate = 44100 * 64, blocks = 520
        var payload = Data(count: blocks * 8192)
        var random: UInt64 = 123
        for i in payload.indices {
            random = random &* 6364136223846793005 &+ 1
            payload[i] = UInt8(truncatingIfNeeded: random >> 32)
        }
        func number<T: FixedWidthInteger>(_ n: T, little: Bool = false) -> Data {
            var value = little ? n.littleEndian : n.bigEndian
            return withUnsafeBytes(of: &value) { Data($0) }
        }
        var dsf = Data("DSD ".utf8) + number(UInt64(28), little: true)
        dsf += number(UInt64(92 + payload.count), little: true) + number(UInt64(0))
        dsf += Data("fmt ".utf8) + number(UInt64(52), little: true)
        for n: UInt32 in [1, 0, 2, 2, UInt32(sampleRate), 8] { dsf += number(n, little: true) }
        dsf += number(UInt64(blocks * 32768), little: true) + number(UInt32(4096), little: true) + number(UInt32(0))
        dsf += Data("data".utf8) + number(UInt64(payload.count + 12), little: true) + payload
        func chunk(_ id: String, _ data: Data) -> Data {
            Data(id.utf8) + number(UInt64(data.count)) + data + Data(repeating: 0, count: data.count % 2)
        }
        let props = chunk("PROP", Data("SND ".utf8) + chunk("FS  ", number(UInt32(sampleRate)))
                          + chunk("CHNL", number(UInt16(2)) + Data("SLFTSRGT".utf8))
                          + chunk("CMPR", Data("DSD ".utf8) + Data([0])))
        let dff = chunk("FRM8", Data("DSD ".utf8) + chunk("FVER", number(UInt32(0x01050000))) + props + chunk("DSD ", payload))
        for (ext, data) in [("dsf", dsf), ("dff", dff)] {
            let url = directory.appendingPathComponent("seek.\(ext)")
            try data.write(to: url)
            for rate in [44100, 48000, 88200, 96000, 176400, 192000] {
                for start in [0.125, 2.375123, 3.999999, 5.125] {
                    func decode(fast: Bool) throws -> Data {
                        var args = fast ? PCMHead.arguments(url, rate: rate, start: start) :
                            ["-nostdin", "-loglevel", "error", "-i", url.path, "-ss", "\(start)",
                             "-af", "aformat=sample_fmts=flt:sample_rates=\(rate):channel_layouts=stereo",
                             "-ac", "2", "-ar", "\(rate)", "-f", "f32le", "pipe:1"]
                        args.removeLast()
                        args += ["-t", "0.1", "pipe:1"]
                        let p = Process(), pipe = Pipe()
                        p.executableURL = decoder; p.arguments = args; p.standardOutput = pipe
                        try p.run()
                        let result = pipe.fileHandleForReading.readDataToEndOfFile()
                        p.waitUntilExit()
                        XCTAssertEqual(p.terminationStatus, 0)
                        return result
                    }
                    let expected = try decode(fast: false), actual = try decode(fast: true)
                    XCTAssertFalse(expected.isEmpty)
                    XCTAssertEqual(actual, expected, "\(ext), \(rate) Hz, seek \(start)")
                }
            }
        }
    }

    @MainActor
    func testLocalPCMStartsBeforeNextDecoderBlockOrEOF() async throws {
        guard let device = AudioOutputs.list().first(where: { $0.uid == AudioOutputs.defaultUID() }) else {
            throw XCTSkip("Requires a working default audio output")
        }
        let decoder = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        let ready = decoder.appendingPathExtension("ready")
        defer {
            try? FileManager.default.removeItem(at: decoder)
            try? FileManager.default.removeItem(at: ready)
        }
        // Emit only 1024 silent stereo frames and keep stdout open.
        try Data("#!/bin/sh\n/bin/dd if=/dev/zero bs=8192 count=1 2>/dev/null || exit 1\n: > \"$0.ready\"\nexec /bin/sleep 8\n".utf8).write(to: decoder)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: decoder.path)
        let stream = try PCMStream(url: decoder, device: device, start: 0, volume: 0, decoderURL: decoder) { message in
            XCTFail("Unexpected completion: \(message ?? "EOF")")
        }
        defer { stream.stop() }
        let launchDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !FileManager.default.fileExists(atPath: ready.path), ContinuousClock.now < launchDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: ready.path), "Fake decoder did not emit its first block")
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !stream.node.isPlaying, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(stream.node.isPlaying, "Do not wait for five seconds of decoded samples or EOF")
    }

    static func writeDSD64(to url: URL, blocks: Int) throws {
        var dsf = Data()
        func le<T: FixedWidthInteger>(_ n: T) { withUnsafeBytes(of: n.littleEndian) { dsf.append(contentsOf: $0) } }
        dsf.append(Data("DSD ".utf8)); le(UInt64(28)); le(UInt64(92 + blocks * 8192)); le(UInt64(0))
        dsf.append(Data("fmt ".utf8)); le(UInt64(52)); le(UInt32(1)); le(UInt32(0)); le(UInt32(2)); le(UInt32(2))
        le(UInt32(2822400)); le(UInt32(1)); le(UInt64(blocks * 32768)); le(UInt32(4096)); le(UInt32(0))
        dsf.append(Data("data".utf8)); le(UInt64(12 + blocks * 8192))
        for i in 0..<blocks { dsf.append(Data(repeating: UInt8(truncatingIfNeeded: i), count: 8192)) }
        try dsf.write(to: url)
    }

    func testCachedHeadChecksCurrentFileEvenForPrefetchedLibraryURL() throws {
        let directory = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("track.dsf")
        try Data([1]).write(to: file)
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
        let scanned = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys).first)
        let modified = try XCTUnwrap(scanned.resourceValues(forKeys: Set(keys)).contentModificationDate)
        let head = PCMHead(url: scanned, rate: 48000, data: Data(), modified: modified, size: 1)
        XCTAssertTrue(head.matches(scanned, rate: 48000))
        try Data([2, 3]).write(to: file, options: .atomic)
        XCTAssertFalse(head.matches(scanned, rate: 48000))
    }

    func testPredecodedDSDHeadJoinsLiveTailWithoutDroppingOrRepeatingSamples() async throws {
        let decoder = try XCTUnwrap(Bundle.main.url(forAuxiliaryExecutable: "muse-decoder"))
        let rate = 48000
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).dsf")
        defer { try? FileManager.default.removeItem(at: url) }
        try Self.writeDSD64(to: url, blocks: 460) // Just over five seconds of stereo DSD64.
        func output(skip: Int) throws -> Data {
            let p = Process(), pipe = Pipe()
            p.executableURL = decoder; p.arguments = PCMHead.arguments(url, rate: rate, skipFrames: skip)
            p.standardOutput = pipe; try p.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit(); XCTAssertEqual(p.terminationStatus, 0)
            return data
        }
        let head = try await PCMHead.decode(url, rate: rate, executable: decoder)
        XCTAssertEqual(head.data.count, 5 * rate * 8)
        XCTAssertFalse(head.matches(url, rate: 44100))
        let tail = try output(skip: head.data.count / 8)
        XCTAssertFalse(tail.isEmpty)
        XCTAssertTrue(try (head.data + tail) == output(skip: 0))
    }

    // Generate a 1-bit pulse-density representation of a 1 kHz sine, with independent
    // DSF channel blocks. Verify the signal rather than merely checking decoder exit status.
    func testBundledDecoderDSD64Through512() throws {
        for multiplier in [64,128,256,512] {
            let rate = 44100 * multiplier, blocks = 1 + rate / (32768 * 12)
            let count = blocks * 32768
            var data = Data()
            func le<T: FixedWidthInteger>(_ n: T) { withUnsafeBytes(of: n.littleEndian) { data.append(contentsOf: $0) } }
            func tag(_ s: String) { data.append(Data(s.utf8)) }
            tag("DSD "); le(UInt64(28)); le(UInt64(92 + blocks * 8192)); le(UInt64(0))
            tag("fmt "); le(UInt64(52)); le(UInt32(1)); le(UInt32(0)); le(UInt32(2)); le(UInt32(2))
            le(UInt32(rate)); le(UInt32(1)); le(UInt64(count)); le(UInt32(4096)); le(UInt32(0))
            tag("data"); le(UInt64(12 + blocks * 8192))
            var residual = 0.0
            for block in 0..<blocks {
                var plane = Data(repeating: 0, count: 4096)
                for bit in 0..<32768 {
                    let t = Double(block * 32768 + bit) / Double(rate)
                    residual += 0.25 * sin(2 * Double.pi * 1000 * t)
                    let high = residual >= 0
                    residual -= high ? 1 : -1
                    if high { plane[bit / 8] |= 1 << (bit % 8) }
                }
                data.append(plane); data.append(plane)
            }
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).dsf")
            defer { try? FileManager.default.removeItem(at: url) }
            try data.write(to: url)
            let decoder = try XCTUnwrap(Bundle.main.url(forAuxiliaryExecutable: "muse-decoder"))
            let p = Process(), pipe = Pipe()
            p.executableURL = decoder; p.arguments = ["-nostdin", "-loglevel", "error", "-i",url.path,
                "-ss","0","-map","0:a:0","-vn","-ac","2","-ar","48000","-f","f32le","pipe:1"]
            p.standardOutput = pipe; try p.run()
            let raw = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit(); XCTAssertEqual(p.terminationStatus, 0)
            let frames = raw.count / 8
            XCTAssertEqual(Double(frames), Double(count) * 48000 / Double(rate), accuracy: 3)
            guard frames > 1000 else { XCTFail("No audio for DSD\(multiplier)"); continue }
            var power = 0.0, difference = 0.0, crossings = 0, prev: Float = 0
            raw.withUnsafeBytes { bytes in
                for i in 200..<frames-100 {
                    let left = bytes.loadUnaligned(fromByteOffset: i*8, as: Float.self)
                    let right = bytes.loadUnaligned(fromByteOffset: i*8+4, as: Float.self)
                    power += Double(left*left); difference += Double(abs(left-right))
                    if left > 0 && prev <= 0 { crossings += 1 }; prev = left
                }
            }
            XCTAssertGreaterThan(power / Double(frames), 0.01)
            XCTAssertEqual(difference, 0, accuracy: 0.001)
            XCTAssertEqual(Double(crossings)*48000/Double(frames-300), 1000, accuracy: 25)
        }
    }
}
