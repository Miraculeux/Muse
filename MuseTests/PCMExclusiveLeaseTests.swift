import XCTest
import AVFAudio
@testable import Muse

final class PCMExclusiveLeaseTests: XCTestCase {
    func testStreamGainRendersBoostPeakCapAndMute() throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2))
        let tags = ReplayGain(metadata: MediaMetadata(tags: [
            .init(key: "REPLAYGAIN_TRACK_GAIN", value: "+12 dB"), .init(key: "REPLAYGAIN_TRACK_PEAK", value: "0.5")]))
        for (volume, expected) in [(1.0, 0.5), (0.25, 0.125), (0, 0)] {
            let engine = AVAudioEngine(), node = AVAudioPlayerNode()
            try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 1024)
            engine.attach(node)
            let stage = try PCMOutputGain(engine: engine, node: node, format: format)
            stage.set(volume: volume, gain: tags.multiplier(.track))
            let input = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1024))
            input.frameLength = input.frameCapacity
            for c in 0..<2 { input.floatChannelData![c].initialize(repeating: 0.25, count: 1024) }
            node.scheduleBuffer(input)
            try engine.start(); try node.playAudio()
            defer { node.stop(); engine.stop() }
            let output = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1024))
            XCTAssertEqual(try engine.renderOffline(1024, to: output), .success)
            for c in 0..<2 { XCTAssertEqual(output.floatChannelData![c][1023], Float(expected), accuracy: 0.00001) }
        }
    }

    @MainActor func testPCMToFLACRendersAdjacentFramesAfterSeek() throws {
        let dir = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2))
        func fixture(_ name: String, _ count: Int, _ sign: Float, format: AVAudioFormat) throws -> URL {
            let url = dir.appendingPathComponent(name)
            var settings = format.settings
            if url.pathExtension == "flac" {
                settings = [AVFormatIDKey: kAudioFormatFLAC, AVSampleRateKey: format.sampleRate,
                            AVNumberOfChannelsKey: format.channelCount, AVEncoderBitDepthHintKey: 24]
            }

            let file = try AVAudioFile(forWriting: url, settings: settings)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(count)))
            buffer.frameLength = UInt32(count)
            for c in 0..<Int(format.channelCount) {
                for i in 0..<count { buffer.floatChannelData![c][i] = sign * Float(1 + (i + c) % 37) / 64 }
            }
            try file.write(from: buffer)
            return url
        }
        let samples = 85_013 // Beyond the gain scheduler's read-ahead window.
        let a = try fixture("first.wav", 4_099, 1, format: format)
        let b = try fixture("second.flac", samples, -1, format: format)
        for (volume, firstGain, secondGain, eq): (Double, Float, Float, HeadphoneEQ?) in [
            (1, 1, 1, nil), (0.5, 2, 0.25, nil),
            (0.5, 2, 0.25, HeadphoneEQ(preamp: -6.020599913, bands: HeadphoneEQ.flat.bands))] {
            try checkRender(a, b, samples, format, volume: volume, firstGain: firstGain, secondGain: secondGain,
                            eq: eq, fixture: fixture)
        }
    }

    @MainActor func testInvalidTaggedLookaheadDoesNotFailPlayingFile() throws {
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/tone.flac")
        let damaged = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("\(UUID()).flac")
        defer { try? FileManager.default.removeItem(at: damaged) }
        try Data(contentsOf: source).dropLast(4000).write(to: damaged)
        let format = try AVAudioFile(forReading: source).processingFormat
        XCTAssertEqual(try AVAudioFile(forReading: damaged).processingFormat, format)
        let engine = AVAudioEngine()
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 256)
        let player = try ExclusiveFilePlayer(url: source, engine: engine, start: 0, volume: 1) { _ in }
        defer { player.stop() }
        XCTAssertFalse(player.append(damaged, gain: 0.5))
        XCTAssertNil(player.failure)
        XCTAssertTrue(player.append(source), "A rejected speculative file must not poison subsequent queue edits")
        try player.play()
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 256))
        XCTAssertEqual(try engine.renderOffline(256, to: buffer), .success)
    }

    @MainActor private func checkRender(_ a: URL, _ b: URL, _ samples: Int, _ format: AVAudioFormat,
                                        volume: Double, firstGain: Float, secondGain: Float, eq: HeadphoneEQ?,
                                        fixture: (String, Int, Float, AVAudioFormat) throws -> URL) throws {
        let engine = AVAudioEngine()
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 256)
        let player = try ExclusiveFilePlayer(url: a, engine: engine, start: 0, volume: volume, gain: firstGain) { _ in }
        player.setEQ(eq)
        defer { player.stop() }
        for (rate, channels) in [(48_000.0, UInt32(2)), (44_100.0, UInt32(1))] {
            let other = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: channels))
            XCTAssertFalse(try player.append(fixture("other-\(channels).wav", 300, 1, other)))
        }
        XCTAssertTrue(player.append(a))
        try player.play()
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 256))
        XCTAssertEqual(try engine.renderOffline(256, to: buffer), .success)
        player.pauseForSeek()
        let start = 15 // Truncating Double(start) / 44100 * 44100 would select frame 14.
        try player.seek(Double(start) / format.sampleRate)
        XCTAssertFalse(player.node.isPlaying)
        XCTAssertTrue(player.append(b, gain: secondGain))
        XCTAssertTrue(player.append(a))
        try player.node.playAudio()
        var rendered = 0
        let boundary = 4_099 - start
        let nextBoundary = boundary + samples
        while rendered < nextBoundary + 4_099 {
            let n = min(256, nextBoundary + 4_099 - rendered)
            XCTAssertEqual(try engine.renderOffline(UInt32(n), to: buffer), .success)
            XCTAssertEqual(Int(buffer.frameLength), n)
            for c in 0..<2 {
                for j in 0..<n {
                    let t = rendered + j
                    let i = t < boundary ? t + start : (t < nextBoundary ? t - boundary : t - nextBoundary)
                    let level: Float = t < boundary ? firstGain : (t < nextBoundary ? -secondGain : 1)
                    let expected = Float(1 + (i + c) % 37) * level * Float(volume) * (eq == nil ? 1 : 0.5) / 64
                    guard abs(buffer.floatChannelData![c][j] - expected) < 0.000001 else {
                        return XCTFail("Mismatch at frame \(t), channel \(c): \(buffer.floatChannelData![c][j]) != \(expected)")
                    }
                }
            }
            rendered += n
        }
    }

    @MainActor func testSharedFileHandoffHonorsEditedHeadAndKeepsTransportActive() async throws {
        let dir = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44_100))
        buffer.frameLength = 44_100
        let songs = try (1...3).map { index in
            let url = dir.appendingPathComponent("\(index).wav")
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            try file.write(from: buffer)
            return Song(url: url, title: "\(index)", artist: "", album: "", albumArtist: "", disc: 1,
                        number: index, duration: 1, rate: 44_100, channels: 2, cover: nil, sacd: nil,
                        replayGain: ReplayGain(metadata: MediaMetadata(tags: [
                            .init(key: "REPLAYGAIN_TRACK_GAIN", value: "-\(index) dB")])))
        }
        let suite = UUID().uuidString, prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        prefs.set(0.0, forKey: "volume"); prefs.set(false, forKey: "matchUSBRate"); prefs.set(false, forKey: "preferExclusivePCM")
        var starts = 0
        let model = MuseModel(preferences: prefs, directory: dir, playbackActivity: PlaybackActivity(
            begin: { _ in starts += 1; return NSObject() }, end: { _ in }))
        defer { model.shutdown() }
        guard model.effectiveDevice != nil else { throw XCTSkip("No PCM output available") }
        model.play(songs, at: 0)
        func wait(_ condition: () -> Bool) async throws {
            let limit = ContinuousClock.now.advanced(by: .seconds(4))
            while !condition(), ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(condition())
        }
        try await wait { model.position > 0.03 }
        model.replayGainMode = .album
        model.removeQueued(at: [0])
        try await wait { model.current == songs[2] }
        XCTAssertEqual(model.playCounts, [songs[0].id: 1])
        XCTAssertEqual(starts, 1)
        XCTAssertTrue(model.upcoming.isEmpty)
        model.previous()
        XCTAssertEqual(model.current, songs[0])
        XCTAssertEqual(model.upcoming, [songs[2]])
        XCTAssertEqual(MuseModel(preferences: prefs, activate: false).playCounts, [songs[0].id: 1])
        model.toggle()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(model.playing)
        XCTAssertEqual(model.current, songs[0])
    }

    func testFreshTrackMustActuallyAdvanceAfterExclusiveStart() {
        let now = ContinuousClock.now
        var old = ExclusiveRenderStart(now: now)
        XCTAssertFalse(old.timedOut(position: 0, now: now))
        XCTAssertFalse(old.timedOut(position: 0.1, now: now.advanced(by: .milliseconds(200))))
        XCTAssertFalse(old.timedOut(position: 3, now: now.advanced(by: .seconds(3))))

        var next = ExclusiveRenderStart(now: now)
        XCTAssertFalse(next.timedOut(position: 41, now: now))
        XCTAssertFalse(next.timedOut(position: 41, now: now.advanced(by: .milliseconds(1999))))
        XCTAssertTrue(next.timedOut(position: 41, now: now.advanced(by: .seconds(2))))
    }

    @MainActor func testExclusiveDefaultsOnAndRemembersOptOut() throws {
        let suite = UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let model = MuseModel(preferences: prefs, activate: false)
        XCTAssertTrue(model.preferExclusivePCM)
        model.setPreferExclusivePCM(false)
        XCTAssertFalse(MuseModel(preferences: prefs, activate: false).preferExclusivePCM)
    }

    func testOwnsAndReleasesExactlyOnce() throws {
        var pid: pid_t = -1
        var writes = [pid_t]()
        let lease = try PCMExclusiveLease(owner: { pid }, setOwner: { pid = $0; writes.append($0) })
        XCTAssertTrue(lease.held)
        lease.release(); lease.release()
        XCTAssertEqual(writes, [getpid(), -1])
    }

    func testDoesNotStealOrReleaseAnotherLease() throws {
        for owner in [nil, getpid(), 42] as [pid_t?] {
            XCTAssertThrowsError(try PCMExclusiveLease(owner: { owner }, setOwner: { _ in XCTFail("unexpected write") }))
        }
        var pid: pid_t = -1
        let lease = try PCMExclusiveLease(owner: { pid }, setOwner: { pid = $0 })
        pid = 42
        XCTAssertFalse(lease.held)
        lease.release()
        XCTAssertEqual(pid, 42)
    }

    func testDriverMustConfirmAcquisition() {
        var writes = [pid_t]()
        XCTAssertThrowsError(try PCMExclusiveLease(owner: { -1 }, setOwner: { writes.append($0) }))
        XCTAssertEqual(writes, [getpid()])
    }
}
