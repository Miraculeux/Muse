import AVFAudio
import XCTest
@testable import Muse

final class ParametricEQTests: XCTestCase {
    func testHeadroomIncludesNarrowPeakBeyondVisibleCurve() {
        let eq = HeadphoneEQ(preamp: -3, bands: [.init(kind: .peak, frequency: 23_000, gain: 9, q: 20)])
        let plotted = eq.responseDecibels(at: [10, 100, 1000, 10_000, 20_000], sampleRate: 48_000)
        XCTAssertLessThan(plotted.max()!, 0)
        XCTAssertEqual(eq.estimatedPeakDecibels(plotted: plotted, sampleRate: 48_000), 6, accuracy: 0.001)
    }

    @MainActor func testBoundRendererDoesNotAdoptAnotherOutputsAudition() throws {
        let suite = UUID().uuidString, prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        let dir = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent(suite)
        defer { prefs.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: dir) }
        let devices = ["A", "B"].map { MuseDevice(id: 0, uid: $0, name: $0, detail: "", rates: []) }
        let model = MuseModel(preferences: prefs, directory: dir, activate: false, deviceProvider: { devices })
        model.chooseDevice("A")
        let saved = HeadphonePreset(name: "A", eq: .flat)
        try model.editEQPresets { try $0.save(saved); try $0.select(saved.id, on: "A") }
        var preview = saved.eq
        preview.preamp = -5
        model.applyHeadphoneEQ(preview)
        XCTAssertEqual(model.headphoneEQ(forOutput: "A"), preview)
        model.chooseDevice("B")
        model.applyHeadphoneEQ(preview)
        XCTAssertEqual(model.headphoneEQ(forOutput: "A"), saved.eq)
        XCTAssertEqual(model.headphoneEQ(forOutput: "B"), preview)
        XCTAssertNil(model.headphoneEQ(forOutput: nil))
    }

    func testInterleavedImpulseTailAndDiscontinuity() throws {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000,
                                                channels: 2, interleaved: true))
        let n = 513, buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(n)))
        buffer.frameLength = UInt32(n)
        let data = try XCTUnwrap(buffer.floatChannelData)[0]
        let eq = PCMEqualizer()
        eq.configure(HeadphoneEQ(preamp: 0, bands: [.init(kind: .peak, frequency: 100, gain: 6, q: 2)]),
                     rate: format.sampleRate, channels: 2)
        func clear() { data.update(repeating: 0, count: 2*n) }
        clear()
        data[2*(n-1)] = 1
        XCTAssertTrue(eq.process(buffer.mutableAudioBufferList, frames: n))
        clear()
        XCTAssertTrue(eq.process(buffer.mutableAudioBufferList, frames: n))
        XCTAssertNotEqual(data[0], 0)
        XCTAssertNotEqual(data[2*256], 0)
        XCTAssertTrue((0..<n).allSatisfy { data[2*$0+1] == 0 })
        clear()
        eq.process(buffer.mutableAudioBufferList, frames: n, reset: true)
        XCTAssertTrue((0..<(2*n)).allSatisfy { data[$0] == 0 })
        eq.configure(.flat, rate: format.sampleRate, channels: 2)
        data[1] = -0.0
        XCTAssertFalse(eq.process(buffer.mutableAudioBufferList, frames: n))
        XCTAssertEqual(data[1].bitPattern, (-0.0 as Float).bitPattern)
    }

    func testRenderMatchesCombinedCurveAcrossQuantaAndChannels() throws {
        let rate = 96_000.0
        let eq = HeadphoneEQ(preamp: -4, bands: [
            EQBand(kind: .lowShelf, frequency: 180, gain: 7, q: 0.707),
            EQBand(kind: .peak, frequency: 1500, gain: -5, q: 2),
            EQBand(kind: .highShelf, frequency: 7000, gain: 5, q: 0.707),
            EQBand(kind: .peak, frequency: 1500, gain: 20, q: 0.5, enabled: false)])
        let frequencies = [40.0, 1500, 19000]
        let curve = eq.responseDecibels(at: frequencies, sampleRate: rate)
        for (actual, expected) in zip(curve, [3.0, -9.0, 1.0]) { XCTAssertEqual(actual, expected, accuracy: 0.25) }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2))
        for (hz, expected) in zip(frequencies, curve) {
            let processor = PCMEqualizer()
            processor.configure(eq, rate: rate, channels: 2)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 241))
            let planes = try XCTUnwrap(buffer.floatChannelData)
            var input = 0.0, output = 0.0, offset = 0
            while offset < Int(rate) {
                let n = min(241, Int(rate) - offset)
                buffer.frameLength = UInt32(n)
                for i in 0..<n {
                    let s = sin(2 * .pi * hz * Double(offset + i)/rate) * 0.125
                    planes[0][i] = Float(s); planes[1][i] = 0
                    if offset + i >= 48_000 { input += s*s }
                }
                processor.process(buffer.mutableAudioBufferList, frames: n)
                for i in 0..<n where offset + i >= 48_000 {
                    let s = Double(planes[0][i]); output += s*s
                    XCTAssertEqual(planes[1][i], 0)
                }
                offset += n
            }
            XCTAssertEqual(10 * log10(output/input), expected, accuracy: 0.01)
        }
    }

    func testStreamRenderAppliesAndBypassesEQWithoutRestartingOrChangingGain() throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let engine = AVAudioEngine(), node = AVAudioPlayerNode()
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 1024)
        engine.attach(node)
        let stage = try PCMOutputGain(engine: engine, node: node, format: format)
        stage.set(volume: 0.25, gain: 2)
        let eq = HeadphoneEQ(preamp: -6.020599913, bands: [
            EQBand(kind: .peak, frequency: 24_000, gain: 8, q: 1)])
        let input = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096))
        input.frameLength = input.frameCapacity
        for c in 0..<2 { input.floatChannelData![c].initialize(repeating: 0.25, count: 4096) }
        node.scheduleBuffer(input)
        try engine.start(); try node.playAudio()
        defer { node.stop(); engine.stop() }
        let output = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1024))
        for (value, expected): (HeadphoneEQ?, Float) in [(nil, 0.125), (eq, 0.0625), (.flat, 0.125), (nil, 0.125)] {
            stage.setEQ(value)
            XCTAssertEqual(try engine.renderOffline(1024, to: output), .success)
            for c in 0..<2 { XCTAssertEqual(output.floatChannelData![c][1023], expected, accuracy: 0.00001) }
        }

    }

    func testStreamFilterTailSurvivesSilentUpstreamQuantumButNotASeek() throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let engine = AVAudioEngine(), node = AVAudioPlayerNode()
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 256)
        engine.attach(node)
        let stage = try PCMOutputGain(engine: engine, node: node, format: format)
        let eq = HeadphoneEQ(preamp: 0, bands: [.init(kind: .peak, frequency: 100, gain: 6, q: 2)])
        stage.setEQ(eq)
        let input = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 256))
        input.frameLength = input.frameCapacity
        for c in 0..<2 { input.floatChannelData![c].update(repeating: 0, count: 256) }
        input.floatChannelData![0][255] = 0.25
        node.scheduleBuffer(input)
        try engine.start(); try node.playAudio()
        defer { node.stop(); engine.stop() }
        let output = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 256))
        XCTAssertEqual(try engine.renderOffline(256, to: output), .success)
        stage.setEQ(eq) // Refreshing an unchanged preset must not clear history.
        XCTAssertEqual(try engine.renderOffline(256, to: output), .success)
        XCTAssertGreaterThan(abs(output.floatChannelData![0][0]), 0.0001)
        XCTAssertEqual(output.floatChannelData![1][0], 0)
        stage.resetEQ()
        XCTAssertEqual(try engine.renderOffline(256, to: output), .success)
        XCTAssertTrue((0..<256).allSatisfy { output.floatChannelData![0][$0] == 0 })
    }
}
