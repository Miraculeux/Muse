import XCTest
import AVFoundation
@testable import Muse

final class LANAdaptationTests: XCTestCase {
    private let full = LANCapabilities.mac(dopRates: [2822400, 5644800], adaptive: true, allowDSDConversion: true)

    func testDACNegotiationWithoutBandwidthAdaptation() throws {
        var client = LANCapabilities.mac(dopRates: [], adaptive: false, allowDSDConversion: false)
        client.dacRates = [44100, 48000, 88200, 96000]
        let wire = try PropertyListEncoder().encode(client)
        let received = try PropertyListDecoder().decode(LANCapabilities.self, from: wire)
        XCTAssertEqual(try received.profiles(rate: 96000, channels: 2, dsd: false, flac: true, peer: full),
                       [.init(encoding: .flac, rate: 96000, channels: 2), .init(encoding: .pcm, rate: 96000, channels: 2)])
        for (source, target) in [(192000, 96000), (176400, 88200), (352800, 88200)] {
            let profiles = try received.profiles(rate: source, channels: 2, dsd: false, flac: true, peer: full)
            XCTAssertEqual(profiles, [.init(encoding: .pcm, rate: target, channels: 2)])
        }
        client.dacRates = [44100, 48000, 88200]
        XCTAssertEqual(try client.profiles(rate: 96000, channels: 1, dsd: false, flac: false, peer: full),
                       [.init(encoding: .pcm, rate: 48000, channels: 1)])
        client.dacRates = [44100, 96000]
        XCTAssertEqual(try client.profiles(rate: 48000, channels: 2, dsd: false, flac: false, peer: full).first?.rate, 96000)
        client.dacRates = [96000]
        XCTAssertEqual(try client.profiles(rate: 176400, channels: 2, dsd: false, flac: false, peer: full).first?.rate, 96000)
        XCTAssertEqual(try client.profiles(rate: 44100, channels: 2, dsd: false, flac: false, peer: full).first?.rate, 96000)
    }

    func testDACAdaptiveLadderKeepsDoPAndAllowsAACAsLastResort() throws {
        var client = full
        client.dacRates = [44100, 88200]
        let choices = try client.profiles(rate: 2822400, channels: 2, dsd: true, flac: false, peer: full)
        XCTAssertEqual(choices.map(\.encoding), [.dsd, .pcm, .pcm, .aac, .aac, .aac])
        XCTAssertEqual(choices.map(\.rate), [2822400, 88200, 44100, 48000, 48000, 48000])
        var playback = LANAdaptivePlayback(songID: "dac", choices: choices)
        XCTAssertTrue(playback.fallbackFromDSD())
        XCTAssertEqual(playback.profile.rate, 88200)
        let limited = LANNetworkSample(bandwidth: 3500000, mediaBitRate: nil, bufferedSeconds: 0, underruns: 1)
        XCTAssertEqual(playback.update(limited, now: 1, maximumBuffer: 15, urgent: true), .profile(choices[2]))
        let slow = LANNetworkSample(bandwidth: 500000, mediaBitRate: nil, bufferedSeconds: 0, underruns: 2)
        XCTAssertEqual(playback.update(slow, now: 2, maximumBuffer: 15, urgent: true), .profile(choices[3]))
        client.dacRates = [48000]
        let dsd = try client.profiles(rate: 11289600, channels: 2, dsd: true, flac: false, peer: full)
        XCTAssertEqual(dsd.first, .init(encoding: .pcm, rate: 48000, channels: 2))
    }

    func testLegacyServerNeverReceivesNewDACProfiles() throws {
        var old = full
        old.dacRates = nil
        var client = full
        client.dacRates = [44100]
        let profiles = try client.profiles(rate: 176400, channels: 2, dsd: false, flac: true, peer: old)
        XCTAssertEqual(profiles.first?.encoding, .flac)
        XCTAssertEqual(profiles.filter { $0.encoding == .pcm }.map(\.rate), [176400])
        client.dacRates = [96000]
        XCTAssertEqual(try client.profiles(rate: 192000, channels: 2, dsd: false, flac: true, peer: old).first?.rate, 96000)
        XCTAssertThrowsError(try client.profiles(rate: 705600, channels: 2, dsd: false, flac: false, peer: old))
        XCTAssertThrowsError(try client.profiles(rate: 768001, channels: 2, dsd: false, flac: false, peer: full))
        for invalid in [[0], [384001], [44100, 44100], Array(8000...8032)] {
            client.dacRates = invalid
            XCTAssertThrowsError(try client.validate())
        }
    }

    func testSustainableAdjacentDACRateBeatsAAC() throws {
        var client = full
        client.dacRates = [44100, 48000]
        let choices = try client.profiles(rate: 48000, channels: 2, dsd: false, flac: false, peer: full)
        var playback = LANAdaptivePlayback(songID: "adjacent", choices: choices)
        let sample = LANNetworkSample(bandwidth: 3_300_000, mediaBitRate: nil, bufferedSeconds: 0, underruns: 1)
        XCTAssertEqual(playback.update(sample, now: 1, maximumBuffer: 15, urgent: true),
                       .profile(.init(encoding: .pcm, rate: 44100, channels: 2)))
    }

    func testNoCommonDACRateAvoidsTwoPCMConversions() throws {
        var client = full
        client.dacRates = [44100]
        let limited = LANCapabilities(version: 1, receive: full.receive, send: [
            .init(encoding: .pcm, minimumRate: 48000, maximumRate: 192000, rates: [48000, 96000, 192000],
                  channels: [2], bitRates: [])
        ], adaptive: true, allowDSDConversion: false, maximumBufferSeconds: 15, dacRates: [])
        let profiles = try client.profiles(rate: 192000, channels: 2, dsd: false, flac: false, peer: limited)
        XCTAssertEqual(profiles, [.init(encoding: .pcm, rate: 192000, channels: 2)])
    }

    func testAdaptivePCMIncludesLowerHardwareRatesBeforeAAC() throws {
        var client = full
        client.dacRates = [32000, 48000]
        let choices = try client.profiles(rate: 48000, channels: 2, dsd: false, flac: false, peer: full)
        var playback = LANAdaptivePlayback(songID: "low", choices: choices)
        let sample = LANNetworkSample(bandwidth: 2_500_000, mediaBitRate: nil, bufferedSeconds: 0, underruns: 1)
        XCTAssertEqual(playback.update(sample, now: 1, maximumBuffer: 15, urgent: true),
                       .profile(.init(encoding: .pcm, rate: 32000, channels: 2)))
    }

    func testVerySlowLinkGoesStraightToLowestBitRate() throws {
        var client = full
        client.dacRates = [44100, 88200, 176400]
        let choices = try client.profiles(rate: 176400, channels: 2, dsd: false, flac: false, peer: full)
        var playback = LANAdaptivePlayback(songID: "slow", choices: choices)
        let sample = LANNetworkSample(bandwidth: 250000, mediaBitRate: nil, bufferedSeconds: 0, underruns: 1)
        XCTAssertEqual(playback.update(sample, now: 1, maximumBuffer: 15, urgent: true),
                       .profile(.init(encoding: .aac, rate: 48000, channels: 2, bitRate: 192000)))
    }

    func testNegotiatedHardwareConversionProducesExpectedFrameCount() throws {
        var client = LANCapabilities.mac(dopRates: [], adaptive: false, allowDSDConversion: false)
        for (input, output) in [(176400, 44100), (44100, 48000), (48000, 96000), (705600, 352800), (768000, 384000)] {
            // AVAudioFile's writer can silently clamp the sample rate to 192 kHz.
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).wav")
            let bytes = UInt32(input / 5 * 4)
            var wav = Data("RIFF".utf8)
            func append(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { wav.append(contentsOf: $0) } }
            append(36 + bytes)
            wav.append(Data("WAVEfmt ".utf8)); append(16)
            wav.append(contentsOf: [1, 0, 2, 0]); append(UInt32(input)); append(UInt32(input * 4))
            wav.append(contentsOf: [4, 0, 16, 0]); wav.append(Data("data".utf8)); append(bytes)
            wav.append(Data(count: Int(bytes)))
            try wav.write(to: url)
            defer { try? FileManager.default.removeItem(at: url) }
            let file = try LANReader(url).file
            XCTAssertEqual(file.fileFormat.sampleRate, Double(input))
            XCTAssertEqual(file.processingFormat.sampleRate, Double(input))
            XCTAssertEqual(file.length, Int64(input / 5))
            client.dacRates = [output]
            let choices = try client.profiles(rate: input, channels: 2, dsd: false, flac: false, peer: full)
            let request = LANStreamRequest(profile: try XCTUnwrap(choices.first), capabilities: client, bufferSeconds: 5)
            let source = try LANNegotiatedSource.open(url: url, id: UUID(), start: 0, settings: request,
                                                      isDSD: false, decoder: nil, dsdFallbackRate: nil)
            XCTAssertEqual(source.profile.rate, output)
            var frames = 0
            while case .samples(_, let count, _) = try source.reader.next() { frames += count }
            XCTAssertEqual(frames, output / 5, "\(input) → \(output)")
        }
    }

    func testContinuousDSDRequiresMutualSupportAndBoundedRawRequest() throws {
        let encoder = PropertyListEncoder(), decoder = PropertyListDecoder()
        var old = full
        old.continuousDSD = nil
        let legacy = try decoder.decode(LANCapabilities.self, from: encoder.encode(old))
        var request = LANStreamRequest(profile: .init(encoding: .dsd, rate: 2822400, channels: 2),
                                       capabilities: full, bufferSeconds: 5)
        try request.validateSuccessors(server: legacy)
        let ids = (0..<63).map { _ in UUID() }
        request.dsdSuccessors = ids
        let bytes = try encoder.encode(LANMessage.requestStream(UUID(), track: UUID(), seconds: 1, settings: request))
        guard case let .requestStream(_, _, _, decoded) = try decoder.decode(LANMessage.self, from: bytes)
        else { return XCTFail("Missing negotiated request") }
        XCTAssertEqual(decoded.dsdSuccessors, ids)
        try decoded.validateSuccessors(server: full)
        XCTAssertThrowsError(try decoded.validateSuccessors(server: legacy))
        request.dsdSuccessors?.append(UUID())
        XCTAssertThrowsError(try request.validateSuccessors(server: full))
        request.dsdSuccessors = [UUID()]
        request.profile = .init(encoding: .pcm, rate: 88200, channels: 2)
        XCTAssertThrowsError(try request.validateSuccessors(server: full))
    }

    func testContinuousDSDHeaderIsOptionalAndMustMatchRequestedPrefixAndFrameTotal() throws {
        enum Legacy: Codable { case playbackDSD(UUID, String, Int, UInt64, maxCredits: Int?, endpoint: LANAudioTCPEndpoint?) }
        let encoder = PropertyListEncoder(), decoder = PropertyListDecoder(), id = UUID()
        let old = try encoder.encode(Legacy.playbackDSD(id, "old", 2822400, 3, maxCredits: nil, endpoint: nil))
        guard case .playbackDSD(_, _, _, _, _, _, nil) = try decoder.decode(LANMessage.self, from: old)
        else { return XCTFail("Legacy headers have no continuation") }
        let ids = [UUID(), UUID(), UUID()]
        let parts = [LANDSDPart(id: ids[0], frames: 3), LANDSDPart(id: ids[1], frames: 2)]
        let wire = try encoder.encode(LANMessage.playbackDSD(id, "", 2822400, 5, parts: parts))
        guard case let .playbackDSD(_, _, _, total, _, _, decoded?) = try decoder.decode(LANMessage.self, from: wire)
        else { return XCTFail("Missing DSD parts") }
        try LANDSDPart.validate(decoded, requested: ids, total: total)
        XCTAssertThrowsError(try LANDSDPart.validate(decoded.reversed(), requested: ids, total: total))
        XCTAssertThrowsError(try LANDSDPart.validate(decoded, requested: ids, total: 6))
        XCTAssertThrowsError(try LANDSDPart.validate([parts[0], .init(id: ids[1], frames: 0)], requested: ids, total: 3))
        XCTAssertThrowsError(try LANDSDPart.validate([parts[0], .init(id: ids[1], frames: .max)], requested: ids, total: 2))
    }

    func testNegotiationRespectsDSDPermissionAndChannelCount() throws {
        let strict = LANCapabilities.mac(dopRates: [], adaptive: true, allowDSDConversion: false)
        XCTAssertThrowsError(try strict.profiles(rate: 5644800, channels: 2, dsd: true, flac: false, peer: full))
        let dopOnly = LANCapabilities.mac(dopRates: [5644800], adaptive: true, allowDSDConversion: false)
        XCTAssertEqual(try dopOnly.profiles(rate: 5644800, channels: 2, dsd: true, flac: false, peer: full),
                       [.init(encoding: .dsd, rate: 5644800, channels: 2)])
        let mono = try full.profiles(rate: 192000, channels: 1, dsd: false, flac: false, peer: full)
        XCTAssertTrue(mono.allSatisfy { $0.channels == 1 })
        XCTAssertEqual(mono.last, .init(encoding: .aac, rate: 48000, channels: 1, bitRate: 192000))
        let fixed = LANCapabilities.mac(dopRates: [], adaptive: false, allowDSDConversion: false)
        XCTAssertEqual(try fixed.profiles(rate: 192000, channels: 2, dsd: false, flac: false, peer: full).count, 1)
        let invalid = LANCapabilities(version: 1, receive: [.init(encoding: .pcm, minimumRate: 48000,
            maximumRate: 8000, rates: [], channels: [2], bitRates: [])], send: [], adaptive: true,
            allowDSDConversion: false, maximumBufferSeconds: 15)
        XCTAssertThrowsError(try invalid.validate())
        let pcmPeer = LANCapabilities(version: 1, receive: full.receive, send: full.send.filter { $0.encoding == .pcm },
            adaptive: false, allowDSDConversion: false, maximumBufferSeconds: 5)
        XCTAssertEqual(try fixed.profiles(rate: 192000, channels: 2, dsd: false, flac: true, peer: pcmPeer),
                       [.init(encoding: .pcm, rate: 192000, channels: 2)])
    }

    func testMeterExcludesFullBufferIdleTimeAndMeasuresStalls() {
        var meter = LANNetworkMeter()
        XCTAssertNil(meter.sample(now: 0, bufferedSeconds: 0, underruns: 0).bandwidth)
        meter.requests(1, now: 1)
        meter.received(bytes: 24000, frames: 48000, rate: 48000)
        meter.requests(0, now: 1.1)
        let burst = meter.sample(now: 10, bufferedSeconds: 5, underruns: 0)
        XCTAssertEqual(burst.bandwidth ?? 0, 1920000, accuracy: 0.1)
        XCTAssertEqual(burst.mediaBitRate, 192000)
        XCTAssertEqual(meter.sample(now: 20, bufferedSeconds: 5, underruns: 0).bandwidth, burst.bandwidth)
        meter.requests(1, now: 20)
        XCTAssertEqual(meter.sample(now: 21, bufferedSeconds: 0, underruns: 1).bandwidth ?? 0, 960000, accuracy: 0.1)
    }

    func testIndependentPCMTransportRemainsOptionalForOlderPeers() throws {
        let encoder = PropertyListEncoder(), decoder = PropertyListDecoder()
        let bytes = try encoder.encode(full)
        var legacy = try XCTUnwrap(PropertyListSerialization.propertyList(from: bytes, format: nil) as? [String: Any])
        legacy.removeValue(forKey: "pcmTCP")
        let old = try decoder.decode(LANCapabilities.self,
            from: PropertyListSerialization.data(fromPropertyList: legacy, format: .binary, options: 0))
        XCTAssertNil(old.pcmTCP)
        XCTAssertEqual(old.receive, full.receive)
        let request = LANStreamRequest(profile: .init(encoding: .pcm, rate: 192000, channels: 2),
                                       capabilities: old, bufferSeconds: 5)
        XCTAssertNil(try decoder.decode(LANStreamRequest.self, from: encoder.encode(request)).pcmTCP)

        enum LegacyMessage: Codable {
            case playbackPCM(UUID, String, Double, Int, maxCredits: Int? = nil)
        }
        let id = UUID()
        let oldHeader = try encoder.encode(LegacyMessage.playbackPCM(id, "PCM", 192000, 2, maxCredits: 24))
        guard case let .playbackPCM(token, _, rate, channels, credits, endpoint) = try decoder.decode(LANMessage.self, from: oldHeader) else {
            return XCTFail("Old PCM header was not understood")
        }
        XCTAssertEqual(token, id); XCTAssertEqual(rate, 192000); XCTAssertEqual(channels, 2)
        XCTAssertEqual(credits, 24); XCTAssertNil(endpoint)
        let newHeader = try encoder.encode(LANMessage.playbackPCM(id, "PCM", 192000, 2, maxCredits: 1))
        guard case let .playbackPCM(newToken, _, _, _, newCredits) = try decoder.decode(LegacyMessage.self, from: newHeader) else {
            return XCTFail("Compatibility header was not understood by the old schema")
        }
        XCTAssertEqual(newToken, id); XCTAssertEqual(newCredits, 1)
    }

    func testAdaptationGrowsBufferDowngradesRecoversAndStopsAtFloor() throws {
        let choices = try full.profiles(rate: 192000, channels: 2, dsd: false, flac: false, peer: full)
        var controller = LANAdaptivePlayback(songID: "track", choices: choices)
        let bad = LANNetworkSample(bandwidth: 400000, mediaBitRate: 12288000, bufferedSeconds: 0.2, underruns: 0)
        XCTAssertEqual(controller.update(bad, now: 1, maximumBuffer: 15), .buffer(10))
        XCTAssertEqual(controller.update(bad, now: 2, maximumBuffer: 15), .buffer(15))
        XCTAssertEqual(controller.update(bad, now: 3, maximumBuffer: 15),
                       .profile(.init(encoding: .aac, rate: 48000, channels: 2, bitRate: 256000)))
        controller.restart()
        let healthy = LANNetworkSample(bandwidth: 600000, mediaBitRate: 256000, bufferedSeconds: 10, underruns: 0)
        for time in 4...32 { XCTAssertNil(controller.update(healthy, now: Double(time), maximumBuffer: 15)) }
        XCTAssertEqual(controller.update(healthy, now: 33, maximumBuffer: 15),
                       .profile(.init(encoding: .aac, rate: 48000, channels: 2, bitRate: 320000)))
        let floor = try XCTUnwrap(choices.last)
        controller.select(floor, now: 34)
        let stalled = LANNetworkSample(bandwidth: 50000, mediaBitRate: 192000, bufferedSeconds: 0, underruns: 1)
        for time in 35...39 { XCTAssertNil(controller.update(stalled, now: Double(time), maximumBuffer: 15)) }
        XCTAssertEqual(controller.update(stalled, now: 40, maximumBuffer: 15), .insufficient)
        XCTAssertEqual(controller.profile.bitRate, 192000)
    }

    func testCompressedOriginalDoesNotDowngradeToMoreExpensivePCM() throws {
        let choices = try full.profiles(rate: 192000, channels: 2, dsd: false, flac: true, peer: full)
        var controller = LANAdaptivePlayback(songID: "flac", choices: choices)
        let sample = LANNetworkSample(bandwidth: 450000, mediaBitRate: 700000, bufferedSeconds: 0, underruns: 1)
        guard case .profile(let selected) = controller.update(sample, now: 1, maximumBuffer: 15, urgent: true) else {
            return XCTFail("Expected a lower-bandwidth profile")
        }
        XCTAssertEqual(selected.encoding, .aac)
        XCTAssertLessThan(selected.estimatedBitRate, 700000)
        let healthy = LANNetworkSample(bandwidth: 2000000, mediaBitRate: selected.estimatedBitRate, bufferedSeconds: 5, underruns: 1)
        for time in 2...30 { XCTAssertNil(controller.update(healthy, now: Double(time), maximumBuffer: 15)) }
        XCTAssertEqual(controller.update(healthy, now: 31, maximumBuffer: 15), .profile(choices[0]))
    }

    func testFailedDoPFallbackIsNotRetriedByBandwidthRecovery() throws {
        let choices = try full.profiles(rate: 5644800, channels: 2, dsd: true, flac: false, peer: full)
        var controller = LANAdaptivePlayback(songID: "dsd", choices: choices)
        let pcm = try XCTUnwrap(choices.first { $0.encoding == .pcm })
        XCTAssertTrue(controller.fallbackFromDSD())
        controller.restart()
        let healthy = LANNetworkSample(bandwidth: 100000000, mediaBitRate: pcm.estimatedBitRate,
                                       bufferedSeconds: 5, underruns: 0)
        for time in 1...120 {
            XCTAssertNil(controller.update(healthy, now: Double(time), maximumBuffer: 15))
        }
        XCTAssertEqual(controller.profile, pcm)
        XCTAssertFalse(controller.choices.contains { $0.encoding == .dsd })
    }

    func testFloorStopsAcrossRebufferCyclesButClearsAfterSustainedRecovery() throws {
        let choices = try full.profiles(rate: 5644800, channels: 2, dsd: true, flac: false, peer: full)
        var controller = LANAdaptivePlayback(songID: "dsd", choices: choices)
        let floor = try XCTUnwrap(choices.last)
        XCTAssertEqual(controller.update(.init(bandwidth: 300000, mediaBitRate: 11289600,
            bufferedSeconds: 0, underruns: 1), now: 0, maximumBuffer: 15, urgent: true), .profile(floor))
        controller.restart()
        var stopped = false
        for time in 1...24 {
            let phase = (time - 1) % 12
            let buffered = phase < 6 ? Double(phase) * 0.5 : Double(12 - phase) * 0.5
            let action = controller.update(.init(bandwidth: 96000, mediaBitRate: 192000,
                bufferedSeconds: buffered, underruns: 1 + (time - 1) / 12),
                now: Double(time), maximumBuffer: 15)
            if action == .insufficient { stopped = true; break }
        }
        XCTAssertTrue(stopped, "Rebuffering must not hide an ongoing 50% throughput deficit")
        controller.restart()
        let bad = LANNetworkSample(bandwidth: 96000, mediaBitRate: 192000, bufferedSeconds: 0, underruns: 0)
        for time in 25...28 { XCTAssertNil(controller.update(bad, now: Double(time), maximumBuffer: 15)) }
        let healthy = LANNetworkSample(bandwidth: 300000, mediaBitRate: 192000, bufferedSeconds: 3, underruns: 0)
        for time in 29...31 { XCTAssertNil(controller.update(healthy, now: Double(time), maximumBuffer: 15)) }
        for time in 32...36 { XCTAssertNil(controller.update(bad, now: Double(time), maximumBuffer: 15)) }
        XCTAssertEqual(controller.update(bad, now: 37, maximumBuffer: 15), .insufficient)
    }

    func testMidstreamDSDConversionRequiresPermissionAndMaintainsRateFloor() throws {
        let sample = LANNetworkSample(bandwidth: 400000, mediaBitRate: 11289600, bufferedSeconds: 0, underruns: 1)
        let choices = try full.profiles(rate: 5644800, channels: 2, dsd: true, flac: false, peer: full)
        XCTAssertTrue(choices.filter { $0.encoding == .pcm }.allSatisfy { $0.rate >= 48000 })
        var allowed = LANAdaptivePlayback(songID: "dsd", choices: choices)
        XCTAssertEqual(allowed.update(sample, now: 1, maximumBuffer: 15, urgent: true),
                       .profile(.init(encoding: .aac, rate: 48000, channels: 2, bitRate: 256000)))
        let strict = LANCapabilities.mac(dopRates: [5644800], adaptive: true, allowDSDConversion: false)
        var denied = LANAdaptivePlayback(songID: "dsd",
            choices: try strict.profiles(rate: 5644800, channels: 2, dsd: true, flac: false, peer: full))
        XCTAssertFalse(denied.fallbackFromDSD())
        XCTAssertEqual(denied.update(sample, now: 1, maximumBuffer: 15, urgent: true), .insufficient)
        XCTAssertEqual(denied.profile.encoding, .dsd)
    }

    func testDSDBufferCanGrowWithoutDroppingFramesOrExceedingLimit() throws {
        let source = try NetworkDSDSource(rate: 2822400, frames: 176400*30, maxCredits: LANBufferWindow.dsdCreditLimit,
                                          bufferSeconds: 5, startupSeconds: 0.5)
        let oldCapacity = source.window.capacity
        try source.append(Data(repeating: 0x69, count: 8192*4), at: 0)
        XCTAssertFalse(source.readyForOutput)
        source.growBuffer(seconds: 15)
        XCTAssertEqual(source.buffered, 8192)
        XCTAssertEqual(source.window.capacity, 15*176400 + 4*8192)
        XCTAssertGreaterThan(source.window.capacity, oldCapacity)
        var frame = 8192
        while frame + 8192 <= source.window.capacity {
            try source.append(Data(repeating: 0x69, count: 8192*4), at: UInt64(frame)); frame += 8192
        }
        XCTAssertTrue(source.readyForOutput)
        XCTAssertThrowsError(try source.append(Data(repeating: 0x69, count: 8192*4), at: UInt64(frame)))
        source.growBuffer(seconds: 5)
        XCTAssertGreaterThanOrEqual(source.window.capacity, source.buffered)
    }

    func testAACPrimingPartialTailMonoStereoAndSeek() throws {
        for channels in [1, 2] {
            for count in [37, 12345, 40003] {
                let url = try signal(rate: 48000, frames: count, channels: channels)
                defer { try? FileManager.default.removeItem(at: url) }
                for offset in [0, min(19, count-1)] {
                    let source = try LANReader(url, start: Double(offset)/48000)
                    let profile = LANStreamProfile(encoding: .aac, rate: 48000, channels: channels, bitRate: 192000)
                    let encoder = try LANTranscodedReader(source: source, inputRate: 48000, profile: profile)
                    let decoder = try LANCompressedDecoder(XCTUnwrap(encoder.compressedFormat))
                    var position = offset, absoluteError = 0.0
                    while case .aac(_, let batch) = try encoder.next() {
                        let decoded = try decoder.decode(batch)
                        XCTAssertEqual(Int(decoded.frameLength), batch.frames)
                        let planes = try XCTUnwrap(decoded.floatChannelData)
                        for channel in 0..<channels {
                            for frame in 0..<batch.frames {
                                absoluteError += abs(Double(planes[channel][frame]) - sin(Double(position+frame)*0.03 + Double(channel)*0.7)*0.6)
                            }
                        }
                        position += batch.frames
                    }
                    XCTAssertEqual(position, count)
                    if count > 1000 { XCTAssertLessThan(absoluteError / Double((count-offset)*channels), 0.03) }
                }
            }
        }
    }

    func testPCMResamplingAndAACResamplingPreserveDuration() throws {
        for (rate, count, expected) in [(192000, 49380, 12345), (44100, 44100, 48000)] {
            let url = try signal(rate: Double(rate), frames: count, channels: 2)
            defer { try? FileManager.default.removeItem(at: url) }
            for encoding in [LANEncoding.pcm, .aac] {
            let source = try LANReader(url)
            let reader = try LANTranscodedReader(source: source, inputRate: Double(rate),
                profile: .init(encoding: encoding, rate: 48000, channels: 2, bitRate: encoding == .aac ? 192000 : 0))
            var frames = 0
            let decoder = try reader.compressedFormat.map(LANCompressedDecoder.init)
            loop: while true {
                switch try reader.next() {
                case .samples(_, let count, _): frames += count
                case .aac(_, let batch): frames += Int(try XCTUnwrap(decoder).decode(batch).frameLength)
                case .end: break loop
                default: XCTFail("Unexpected packet"); break loop
                }
            }
            XCTAssertEqual(frames, expected)
            reader.cancel()
            XCTAssertThrowsError(try reader.next())
            }
        }
    }

    private func signal(rate: Double, frames: Int, channels: Int) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).caf")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: UInt32(channels)))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(frames)))
        buffer.frameLength = UInt32(frames)
        let planes = try XCTUnwrap(buffer.floatChannelData)
        for channel in 0..<channels {
            for frame in 0..<frames { planes[channel][frame] = Float(sin(Double(frame)*0.03 + Double(channel)*0.7)*0.6) }
        }
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
        return url
    }
}
