import XCTest
import AVFoundation
@testable import Muse

final class LANAdaptationTests: XCTestCase {
    private let full = LANCapabilities.mac(dopRates: [2822400, 5644800], adaptive: true, allowDSDConversion: true)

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
