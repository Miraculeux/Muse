import XCTest
import AVFAudio
import CoreAudio
@testable import Muse

final class PCMExclusiveLeaseTests: XCTestCase {
    func testExclusiveSpeakerIgnoresTemporaryDefaultUntilReleased() throws {
        let speaker = MuseDevice(id: 1, uid: "speaker", name: "", detail: "", rates: [])
        let display = MuseDevice(id: 2, uid: "display", name: "", detail: "", rates: [])
        var owner: pid_t = -1
        let lease = try PCMExclusiveLease(source: .speaker, owner: { owner }, setOwner: { owner = $0 })
        func route(_ devices: [MuseDevice]) -> MuseDevice? {
            lease.resolveDefault(in: devices, device: speaker, defaultUID: display.uid)
        }
        XCTAssertEqual(route([speaker, display]), speaker)
        XCTAssertNil(route([display]))
        let replacement = MuseDevice(id: 3, uid: speaker.uid, name: "", detail: "", rates: [])
        XCTAssertNil(route([replacement, display]))
        lease.release()
        XCTAssertEqual(route([speaker, display]), display)
    }

    func testLostSpeakerLeaseAndUSBFollowAvailableDefault() throws {
        let output = MuseDevice(id: 1, uid: "output", name: "", detail: "", rates: [])
        let display = MuseDevice(id: 2, uid: "display", name: "", detail: "", rates: [])
        let devices = [output, display]
        var owner: pid_t = -1
        let speaker = try PCMExclusiveLease(source: .speaker, owner: { owner }, setOwner: { owner = $0 })
        owner = -1
        XCTAssertEqual(speaker.resolveDefault(in: devices, device: output, defaultUID: display.uid), display)
        speaker.release()
        let usb = try PCMExclusiveLease(owner: { owner }, setOwner: { owner = $0 })
        XCTAssertEqual(usb.resolveDefault(in: devices, device: output, defaultUID: display.uid), display)
        XCTAssertEqual(usb.resolveDefault(in: devices, device: output, defaultUID: nil), output)
    }

    func testManagedJackFoldsSoftwareGainIntoDeviceCurve() throws {
        func combined(_ gain: Double) throws -> Float {
            try PCMExclusiveLease.combinedLevel(0.25, gain: gain, dbRange: AudioValueRange(mMinimum: -60, mMaximum: 0),
                                                toScalar: { pow(($0 + 60) / 60, 2) })
        }
        XCTAssertEqual(try combined(0.1), 1 / 36, accuracy: 0.00001)
        XCTAssertEqual(try combined(0.001), 0)
        XCTAssertEqual(try combined(0), 0)
        XCTAssertEqual(try combined(1), 0.25)
        XCTAssertThrowsError(try PCMExclusiveLease.combinedLevel(0.5, gain: 0.1, dbRange: nil, toScalar: { $0 }))
    }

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
        prefs.set(0.0, forKey: "volume"); prefs.set(false, forKey: "matchUSBRate")
        let speaker = AudioOutputs.list().first { $0.uid == AudioOutputs.defaultUID() && HAL.builtInOutput($0.id) == .speaker }
        if let speaker { prefs.set(speaker.uid, forKey: "outputUID") }
        else { prefs.set(false, forKey: "preferExclusivePCM") }
        var starts = 0
        let model = MuseModel(preferences: prefs, directory: dir, playbackActivity: PlaybackActivity(
            begin: { _ in starts += 1; return NSObject() }, end: { _ in }))
        defer { model.shutdown() }
        guard model.effectiveDevice != nil else { throw XCTSkip("No PCM output available") }
        let volumeUp = 0x0a00, volumeUpReleased = 0x0b00, mute = 0x070a00
        var keys = VolumeKeyRouter()
        XCTAssertFalse(keys.handle(volumeUp, on: model))
        model.play(songs, at: 0)
        func wait(_ condition: () -> Bool) async throws {
            let limit = ContinuousClock.now.advanced(by: .seconds(4))
            while !condition(), ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(condition())
        }
        try await wait { model.position > 0.03 }
        XCTAssertFalse(model.outputIsExclusive)
        if let speaker {
            XCTAssertEqual(AudioOutputs.defaultUID(), speaker.uid)
            XCTAssertEqual(HAL.value(speaker.id, kAudioDevicePropertyHogMode, zero: pid_t(-1)), -1)
        }
        XCTAssertFalse(keys.handle(volumeUp | 1, on: model))
        XCTAssertFalse(keys.handle(volumeUpReleased, on: model))
        XCTAssertFalse(keys.handle(volumeUp, on: model))
        XCTAssertFalse(keys.handle(volumeUp | 1, on: model))
        XCTAssertFalse(keys.handle(volumeUpReleased, on: model))
        XCTAssertEqual(model.volume, 0)
        XCTAssertFalse(keys.handle(0x100a00, on: model)) // Play/pause belongs to MPRemoteCommandCenter.
        XCTAssertFalse(keys.handle(mute, on: model))
        XCTAssertFalse(keys.handle(mute | 1, on: model))
        XCTAssertEqual(model.volume, 0)
        model.replayGainMode = .album
        model.removeQueued(at: [model.history.count + 1])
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
        XCTAssertFalse(keys.handle(mute | 1, on: model))
        XCTAssertFalse(keys.handle(0x070b00, on: model))
        XCTAssertFalse(keys.handle(volumeUp, on: model))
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

    @MainActor func testSpeakerSharingIsIndependentOfHeadphoneAndUSBExclusivePreference() throws {
        let suite = UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        prefs.set(true, forKey: "preferExclusivePCM")
        prefs.set(true, forKey: "manageSpeakerVolume")
        let model = MuseModel(preferences: prefs, activate: false)
        XCTAssertFalse(model.prefersExclusivePCM(builtIn: .speaker, usb: false))
        XCTAssertTrue(model.prefersExclusivePCM(builtIn: .headphones, usb: false))
        XCTAssertTrue(model.prefersExclusivePCM(builtIn: nil, usb: true))
        model.setPreferExclusiveSpeakers(true)
        model.setPreferExclusiveUSB(false)
        let restored = MuseModel(preferences: prefs, activate: false)
        XCTAssertTrue(restored.prefersExclusivePCM(builtIn: .speaker, usb: false))
        XCTAssertTrue(restored.prefersExclusivePCM(builtIn: .headphones, usb: false))
        XCTAssertFalse(restored.prefersExclusivePCM(builtIn: nil, usb: true))
    }

    @MainActor func testLegacySharedPreferenceSurvivesSeparateJackAndUSBChanges() throws {
        let suite = UUID().uuidString, prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        prefs.set(false, forKey: "preferExclusivePCM")
        let model = MuseModel(preferences: prefs, activate: false)
        XCTAssertFalse(model.preferExclusiveHeadphones)
        XCTAssertFalse(model.preferExclusiveUSB)
        model.setPreferExclusiveHeadphones(true)
        let restored = MuseModel(preferences: prefs, activate: false)
        XCTAssertTrue(restored.preferExclusiveHeadphones)
        XCTAssertFalse(restored.preferExclusiveUSB)
        XCTAssertFalse(restored.preferExclusiveSpeakers)
    }

    @MainActor func testVolumeKeysRequireActualExclusivePlayback() throws {
        let suite = UUID().uuidString, prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let dac = MuseDevice(id: 2, uid: "test-dac", name: "", detail: "", rates: [])
        prefs.set(dac.uid, forKey: "outputUID")
        prefs.set(0.0, forKey: "volume")
        let model = MuseModel(preferences: prefs, activate: false, deviceProvider: { [dac] })
        defer { model.shutdown() }
        let song = Song(url: URL(string: "muse-peer://library/test.wav")!, title: "", artist: "", album: "", albumArtist: "",
                        disc: 1, number: 1, duration: 10, rate: 44100, channels: 2, cover: nil, sacd: nil, sourcePeer: "peer")
        var keys = VolumeKeyRouter()
        model.play([song], at: 0)
        XCTAssertTrue(model.playing)
        XCTAssertFalse(keys.handle(0x0a00, on: model))
        var owner = getpid() + 1
        func acquire() {
            model.prepareNetworkPCM(deviceID: dac.id, isUSB: true) {
                try PCMExclusiveLease(owner: { owner }, setOwner: { owner = $0 })
            }
            model.remoteReady("LAN PCM", dop: false)
        }
        acquire()
        XCTAssertFalse(model.outputIsExclusive)
        for event in [0x0a00, 0x0a01, 0x0b00, 0x010a00, 0x010b00, 0x070a00, 0x070b00] {
            XCTAssertFalse(keys.handle(event, on: model))
        }
        XCTAssertEqual(model.volume, 0)
        owner = -1
        acquire()
        XCTAssertFalse(keys.handle(0x0a01, on: model))
        XCTAssertFalse(keys.handle(0x0b00, on: model))
        XCTAssertTrue(keys.handle(0x0a00, on: model))
        XCTAssertEqual(model.volumeDecibels, -60, accuracy: 0.001)
        XCTAssertTrue(keys.handle(0x0a01, on: model))
        XCTAssertEqual(model.volumeDecibels, -59, accuracy: 0.001)
        model.releaseNetworkPCM()
        acquire()
        XCTAssertTrue(keys.handle(0x0a01, on: model))
        XCTAssertEqual(model.volumeDecibels, -59, accuracy: 0.001, "A held key must not adjust a new lease")
        XCTAssertTrue(keys.handle(0x0b00, on: model))
        XCTAssertTrue(keys.handle(0x0a00, on: model))
        XCTAssertEqual(model.volumeDecibels, -58, accuracy: 0.001)
        XCTAssertTrue(keys.handle(0x070a00, on: model))
        XCTAssertTrue(keys.handle(0x070a01, on: model))
        XCTAssertEqual(model.volume, 0)
        owner = getpid() + 1
        XCTAssertTrue(keys.handle(0x0a01, on: model))
        XCTAssertTrue(keys.handle(0x0b00, on: model))
        XCTAssertTrue(keys.handle(0x070b00, on: model))
        XCTAssertFalse(keys.handle(0x0a00, on: model))
        XCTAssertFalse(keys.handle(0x070a00, on: model))
        XCTAssertEqual(model.volume, 0)
    }

    @MainActor func testManagedNetworkPCMReportsOnlyConfirmedUSBExclusiveOwnership() throws {
        let suite = UUID().uuidString, prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let dac = MuseDevice(id: 2, uid: "test-dac", name: "", detail: "", rates: [])
        var devices = [dac]
        prefs.set(dac.uid, forKey: "outputUID")
        let model = MuseModel(preferences: prefs, activate: false, deviceProvider: { devices })
        model.refreshDevices()
        var pid: pid_t = -1, writes: [pid_t] = []
        func acquire() throws -> PCMExclusiveLease {
            try PCMExclusiveLease(owner: { pid }, setOwner: { pid = $0; writes.append($0) })
        }
        model.prepareNetworkPCM(deviceID: 1, isUSB: false, acquire: acquire)
        model.setPreferExclusiveUSB(false)
        model.prepareNetworkPCM(deviceID: 2, isUSB: true, acquire: acquire)
        XCTAssertTrue(writes.isEmpty)
        model.setPreferExclusiveUSB(true)
        model.setPreferExclusiveHeadphones(false)
        model.prepareNetworkPCM(deviceID: 2, isUSB: true, acquire: acquire)
        XCTAssertNoThrow(try model.validateNetworkPCM(outputDevice: nil, allowStartup: true))
        XCTAssertThrowsError(try model.validateNetworkPCM(outputDevice: 1, allowStartup: true))
        XCTAssertThrowsError(try model.validateNetworkPCM(outputDevice: nil))
        pid = getpid() + 1
        XCTAssertThrowsError(try model.validateNetworkPCM(outputDevice: nil, allowStartup: true))
        pid = getpid()
        model.remoteReady("LAN PCM", dop: false)
        XCTAssertThrowsError(try model.validateNetworkPCM(outputDevice: nil, allowStartup: true))
        XCTAssertTrue(model.outputIsExclusive)
        XCTAssertFalse(model.hardwareVolume)
        XCTAssertNoThrow(try model.validateNetworkPCM(outputDevice: 2))
        XCTAssertThrowsError(try model.validateNetworkPCM(outputDevice: 1))
        XCTAssertThrowsError(try model.validateNetworkPCM(outputDevice: nil))
        devices = []
        model.refreshDevices()
        XCTAssertThrowsError(try model.validateNetworkPCM(outputDevice: 2))
        model.releaseNetworkPCM()
        XCTAssertEqual(writes, [getpid(), -1])
        XCTAssertFalse(model.outputIsExclusive)
        pid = getpid() + 1
        model.prepareNetworkPCM(deviceID: 2, isUSB: true, acquire: acquire)
        model.remoteReady("LAN PCM", dop: false)
        XCTAssertFalse(model.outputIsExclusive)
        XCTAssertNotEqual(model.accessNote, .key("status.shared"))
        XCTAssertEqual(writes, [getpid(), -1])
    }

    @MainActor func testReleaseAfterNetworkLeaseLossPreservesFailureAndOtherOwner() throws {
        let suite = UUID().uuidString, prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let model = MuseModel(preferences: prefs, activate: false)
        var owner: pid_t = -1
        model.prepareNetworkPCM(deviceID: 2, isUSB: true) {
            try PCMExclusiveLease(owner: { owner }, setOwner: { owner = $0 })
        }
        owner = getpid() + 1
        XCTAssertThrowsError(try model.validateNetworkPCM(outputDevice: 2))
        model.pauseAndReleaseOutput()
        XCTAssertEqual(model.signal, L10n.text("status.failed"))
        XCTAssertEqual(model.notice, L10n.text("exclusive.lost"))
        XCTAssertFalse(model.outputIsExclusive)
        XCTAssertEqual(owner, getpid() + 1)
        XCTAssertNoThrow(try model.validateNetworkPCM(outputDevice: nil))
    }

    func testOwnsAndReleasesExactlyOnce() throws {
        var pid: pid_t = -1
        var writes = [pid_t]()
        let lease = try PCMExclusiveLease(owner: { pid }, setOwner: { pid = $0; writes.append($0) })
        XCTAssertTrue(lease.held)
        lease.release(); lease.release()
        XCTAssertEqual(writes, [getpid(), -1])
    }

    @MainActor func testExclusiveQueueAdvanceDoesNotConsultSharedRoute() throws {
        let suite = UUID().uuidString, prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let dac = MuseDevice(id: 0, uid: "test-dac", name: "DAC", detail: "", rates: [])
        prefs.set(dac.uid, forKey: "outputUID")
        var probes = 0
        let model = MuseModel(preferences: prefs, activate: false, deviceProvider: { [dac] },
                              readSharedRoute: { _ in
            probes += 1
            throw MuseError.message("unexpected shared-output query")
        })
        defer { model.shutdown() }
        let song = Song(url: URL(string: "muse-peer://library/test.dsf")!, title: "Test", artist: "", album: "", albumArtist: "",
                        disc: 1, number: 1, duration: 1, rate: 2822400, channels: 2, cover: nil, sacd: nil, sourcePeer: "peer")
        model.play([song, song], at: 0)
        model.remoteReady("DoP", dop: true)
        model.trackFinished()
        XCTAssertEqual(probes, 0)
        XCTAssertEqual(model.effectiveDevice, dac)
        XCTAssertTrue(model.playing)
    }

    @MainActor func testSharedRouteProbeSkipsHeldAndLostPCMLease() throws {
        var owner: pid_t = -1
        let lease = try PCMExclusiveLease(owner: { owner }, setOwner: { owner = $0 })
        var probes = 0
        func probe() -> MuseModel.SharedRoute? { probes += 1; return .airPlay("airplay") }
        XCTAssertTrue(lease.held)
        XCTAssertNil(MuseModel.sharedOutputRoute(lease: lease, integerOutput: false, probe: probe))
        owner = -1
        XCTAssertFalse(lease.held)
        XCTAssertNil(MuseModel.sharedOutputRoute(lease: lease, integerOutput: false, probe: probe))
        XCTAssertEqual(probes, 0)
        XCTAssertEqual(MuseModel.sharedOutputRoute(lease: nil, integerOutput: false, probe: probe), .airPlay("airplay"))
        XCTAssertEqual(probes, 1)
    }

    @MainActor func testReleaseAndResumeOnBuiltInSpeakers() async throws {
        guard ProcessInfo.processInfo.environment["MUSE_TEST_SPEAKER_LEASE"] == "1" else {
            throw XCTSkip("Set MUSE_TEST_SPEAKER_LEASE=1 to briefly acquire the built-in speakers")
        }
        try await checkBuiltInLease(.speaker)
    }

    @MainActor func testReleaseAndResumeOnHeadphoneJack() async throws {
        guard ProcessInfo.processInfo.environment["MUSE_TEST_HEADPHONE_LEASE"] == "1" else {
            throw XCTSkip("Set MUSE_TEST_HEADPHONE_LEASE=1 with wired headphones connected")
        }
        try await checkBuiltInLease(.headphones)
    }

    @MainActor func testScrubCannotResumeOnDifferentOutputAfterReleasingJack() throws {
        let outputs = AudioOutputs.list()
        guard let jack = outputs.first(where: { HAL.builtInOutput($0.id) == .headphones }),
              let other = outputs.first(where: { $0.uid != jack.uid }) else {
            throw XCTSkip("Requires a headphone jack and another visible output")
        }
        let suite = UUID().uuidString, prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        prefs.set(jack.uid, forKey: "outputUID")
        let model = MuseModel(preferences: prefs, activate: false)
        defer { model.shutdown() }
        let song = Song(url: URL(fileURLWithPath: "/not-opened.dsf"), title: "", artist: "", album: "", albumArtist: "",
                        disc: 1, number: 1, duration: 10, rate: 2822400, channels: 2, cover: nil, sacd: nil)
        // Stay on the main actor: release during preparation, before any audio hardware is opened.
        model.play([song], at: 0)
        let scrub = model.beginScrub()
        model.chooseDevice(other.uid)
        model.finishScrub(scrub, at: 3)
        XCTAssertFalse(model.playing)
        XCTAssertEqual(model.current, song)
        XCTAssertEqual(model.signalDetail, L10n.text("status.chooseOutput"))
    }

    @MainActor func testPreparingJackDoesNotCaptureSystemKeysDuringRouteSwitch() throws {
        let devices = AudioOutputs.list()
        guard let jack = devices.first(where: { HAL.builtInOutput($0.id) == .headphones }),
              let speaker = devices.first(where: { HAL.builtInOutput($0.id) == .speaker }) else {
            throw XCTSkip("Requires a visible jack and speakers")
        }
        let suite = UUID().uuidString, prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        prefs.set(jack.uid, forKey: "outputUID")
        prefs.set(true, forKey: "manageHeadphoneVolume")
        let model = MuseModel(preferences: prefs, activate: false)
        defer { model.shutdown() }
        let song = Song(url: URL(fileURLWithPath: "/not-opened.wav"), title: "", artist: "", album: "", albumArtist: "",
                        disc: 1, number: 1, duration: 10, rate: 44100, channels: 2, cover: nil, sacd: nil)
        var keys = VolumeKeyRouter()
        let original = model.volume
        model.play([song], at: 0)
        XCTAssertFalse(keys.handle(0x0a00, on: model))
        XCTAssertEqual(model.volume, original)
        model.chooseDevice(speaker.uid)
        XCTAssertFalse(keys.handle(0x0a01, on: model))
        XCTAssertEqual(model.volume, original)
        XCTAssertFalse(keys.handle(0x0b00, on: model))
        XCTAssertFalse(keys.handle(0x0a00, on: model))
        XCTAssertEqual(model.volume, original)
    }

    @MainActor private func checkBuiltInLease(_ kind: HAL.BuiltInOutput) async throws {
        let device = try XCTUnwrap(AudioOutputs.list().first { HAL.builtInOutput($0.id) == kind })
        guard HAL.value(device.id, kAudioDevicePropertyHogMode, zero: pid_t(-1)) == -1,
              HAL.value(device.id, kAudioDevicePropertyDeviceIsRunningSomewhere, zero: UInt32(0)) == 0 else {
            throw XCTSkip("Output is in use")
        }
        let suite = UUID().uuidString
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        prefs.set(0.0, forKey: "volume")
        prefs.set(kind == .speaker, forKey: "preferExclusiveSpeakers")
        prefs.set(true, forKey: "manageSpeakerVolume")
        prefs.set(true, forKey: "manageHeadphoneVolume")
        if AudioOutputs.defaultUID() != device.uid { prefs.set(device.uid, forKey: "outputUID") }
        func deviceVolume() -> Float? {
            HAL.value(device.id, kAudioDevicePropertyVolumeScalar, scope: kAudioObjectPropertyScopeOutput, zero: Float(0))
        }
        func deviceMute() -> UInt32? {
            HAL.value(device.id, kAudioDevicePropertyMute, scope: kAudioObjectPropertyScopeOutput, zero: UInt32(0))
        }
        let originalVolume = try XCTUnwrap(deviceVolume()), originalMute = try XCTUnwrap(deviceMute())
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2))
        let url = dir.appendingPathComponent("silence.wav")
        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44100))
            buffer.frameLength = buffer.frameCapacity
            for _ in 0..<8 { try file.write(from: buffer) }
        }
        let song = Song(url: url, title: "Test", artist: "", album: "", albumArtist: "", disc: 1,
                        number: 1, duration: 8, rate: 44100, channels: 2, cover: nil, sacd: nil)
        let nextURL = dir.appendingPathComponent("next.wav")
        try FileManager.default.linkItem(at: url, to: nextURL)
        let nextSong = Song(url: nextURL, title: "Next", artist: "", album: "", albumArtist: "", disc: 1,
                            number: 2, duration: 8, rate: 44100, channels: 2, cover: nil, sacd: nil)
        let model = MuseModel(preferences: prefs, directory: dir)
        defer { model.shutdown() }
        func owner() -> pid_t? { HAL.value(device.id, kAudioDevicePropertyHogMode, zero: pid_t(-1)) }
        func expectPlayback(after position: Double) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(12))
            while model.position <= position, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertGreaterThan(model.position, position, model.signalDetail)
        }
        let coldStart = ContinuousClock.now
        model.play([song, nextSong], at: 0)
        try await expectPlayback(after: 0.1)
        if kind == .headphones {
            var keys = VolumeKeyRouter()
            XCTAssertTrue(keys.handle(0x0a00, on: model))
            XCTAssertTrue(keys.handle(0x0b00, on: model))
            XCTAssertEqual(model.volume, 0)
        }
        let latency = coldStart.duration(to: .now)
        print("Built-in \(kind) cold start to advancing clock: \(latency)")
        XCTAssertLessThan(latency, .seconds(2), model.signalDetail)
        XCTAssertEqual(owner(), getpid(), model.signalDetail)
        XCTAssertTrue(model.outputIsExclusive)
        XCTAssertEqual(model.volume, 0)
        if kind == .headphones {
            XCTAssertEqual(try XCTUnwrap(deviceVolume()), 0.0001, accuracy: 0.00001)
            XCTAssertFalse(model.outputMuted)
            XCTAssertEqual(model.jackVolume, .software(-30))
            XCTAssertEqual(model.volume, 0)
            model.toggleMute()
            XCTAssertEqual(deviceMute(), 1)
            model.toggleMute()
            XCTAssertEqual(model.headphoneDeviceLevel, 0.0001)
            XCTAssertEqual(model.jackVolume, .software(-30))
        } else {
            XCTAssertEqual(deviceVolume(), 1)
            XCTAssertEqual(deviceMute(), 0)
            XCTAssertNil(model.headphoneDeviceLevel)
        }
        model.next()
        XCTAssertEqual(model.current, nextSong)
        XCTAssertEqual(owner(), getpid())
        XCTAssertTrue(model.acceptsVolumeKeys)
        // Reverse the skip before the first replacement transport has been constructed.
        model.previous()
        XCTAssertEqual(model.current, song)
        XCTAssertEqual(owner(), getpid())
        try await expectPlayback(after: 0.1)
        model.next()
        try await expectPlayback(after: 0.1)
        XCTAssertEqual(owner(), getpid())
        model.previous()
        try await expectPlayback(after: 0.1)
        XCTAssertEqual(owner(), getpid())
        for _ in 0..<2 {
            model.pauseAndReleaseOutput()
            XCTAssertFalse(model.playing)
            XCTAssertEqual(owner(), -1)
            XCTAssertFalse(model.outputIsExclusive)
            XCTAssertEqual(deviceVolume(), originalVolume)
            XCTAssertEqual(deviceMute(), originalMute)
            XCTAssertEqual(model.current, song)
            XCTAssertEqual(model.upcoming, [nextSong])
            let paused = model.position
            model.toggle()
            XCTAssertEqual(model.position, paused)
            try await expectPlayback(after: paused)
            if kind == .headphones {
                XCTAssertEqual(model.jackVolume, .software(-30))
                XCTAssertEqual(deviceMute(), 0)
            }
            switch model.accessNote {
            case .format("status.exclusive", _): XCTAssertEqual(owner(), getpid())
            case .format("status.sharedReason", _), .format("status.exclusiveFailed", _):
                XCTAssertNotEqual(owner(), getpid())
            default: XCTFail("Resume did not request exclusive access: \(model.signalDetail)")
            }
        }
        if kind == .headphones { model.toggleMute() }
        model.seek(7.5)
        let transition = ContinuousClock.now.advanced(by: .seconds(3))
        while model.current == song, ContinuousClock.now < transition { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(model.current, nextSong, model.signalDetail)
        XCTAssertEqual(model.playCounts[song.id], 1)
        XCTAssertEqual(owner(), getpid())
        let dsf = dir.appendingPathComponent("converted.dsf")
        try DecoderTests.writeDSD64(to: dsf, blocks: 160)
        let dsd = Song(url: dsf, title: "Converted", artist: "", album: "", albumArtist: "", disc: 1,
                       number: 1, duration: 1.86, rate: 2822400, channels: 2, cover: nil, sacd: nil)
        model.play([dsd], at: 0)
        if kind == .headphones {
            XCTAssertEqual(owner(), getpid(), "Keep the PCM lease while opening the DSD decoder")
            XCTAssertTrue(model.acceptsVolumeKeys)
        }
        try await expectPlayback(after: 0.1)
        XCTAssertEqual(model.current, dsd)
        XCTAssertEqual(owner(), getpid(), model.signalDetail)
        let end = ContinuousClock.now.advanced(by: .seconds(4))
        while model.playing, ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertNil(model.current, model.signalDetail)
        XCTAssertEqual(owner(), -1)
        if kind == .headphones {
            model.play([song], at: 0)
            try await expectPlayback(after: 0.1)
            XCTAssertEqual(model.headphoneDeviceLevel, 0)
            // A rejected edit must end the session and restore the pre-session device state.
            model.setJackVolume(.hardware(.nan))
            XCTAssertFalse(model.playing)
            XCTAssertEqual(owner(), -1)
            XCTAssertEqual(deviceVolume(), originalVolume)
            XCTAssertEqual(deviceMute(), originalMute)
            XCTAssertEqual(prefs.object(forKey: "jackCombinedLevel.\(device.uid)") as? Double, 0)
            prefs.set("invalid", forKey: "jackCombinedLevel.\(device.uid)")
            model.play([song], at: 0)
            let deadline = ContinuousClock.now.advanced(by: .seconds(2))
            while model.playing, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertFalse(model.playing, "Do not switch to shared gain when the requested jack level cannot be applied")
            XCTAssertEqual(owner(), -1)
            XCTAssertThrowsError(try PCMExclusiveLease(device: device, manageHeadphoneVolume: true,
                                                       expectingHeadphoneJack: false)) { error in
                XCTAssertTrue(error is PCMExclusiveLease.RouteError)
            }
            XCTAssertEqual(owner(), -1)
            XCTAssertEqual(deviceVolume(), originalVolume)
            XCTAssertEqual(deviceMute(), originalMute)
        }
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
