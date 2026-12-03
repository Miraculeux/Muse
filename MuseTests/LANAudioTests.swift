import AVFoundation
import XCTest
@testable import Muse

final class LANAudioTests: XCTestCase {
    func testPCMChunksPreserveChannelsAndFinalPartialBuffer() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".caf")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2))
        let b = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 9001))
        b.frameLength = 9001
        let planes = try XCTUnwrap(b.floatChannelData)
        for i in 0..<9001 { planes[0][i] = Float(i)/10000; planes[1][i] = -Float(i)/10000 }
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: b)
        let reader = try LANReader(url)
        for (start, count) in [(0, 8192), (8192, 809)] {
            let wire = try PropertyListEncoder().encode(reader.next())
            guard case let .samples(id, frames, data) = try PropertyListDecoder().decode(LANMessage.self, from: wire) else {
                return XCTFail("Expected PCM")
            }
            XCTAssertEqual(id, reader.id)
            XCTAssertEqual(frames, count)
            var expected = Data()
            for c in 0..<2 { expected.append(contentsOf: UnsafeRawBufferPointer(start: planes[c]+start, count: count*4)) }
            XCTAssertEqual(data, expected)
        }
        guard case .end(reader.id) = try reader.next() else { return XCTFail("Missing end of stream") }
    }

    @MainActor
    func testTwoBonjourPeersPushAndPull() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MUSE_LAN_INTEGRATION"] == "1",
                          "Requires Local Network permission and a working output device")
        let fm = FileManager.default, key = UUID().uuidString
        let dir = fm.temporaryDirectory.appendingPathComponent(key)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: dir) }
        let url = dir.appendingPathComponent("Silent.flac")
        let fmt = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2))
        let buf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 44100))
        buf.frameLength = 44100
        let channels = try XCTUnwrap(buf.floatChannelData)
        for c in 0..<2 { channels[c].initialize(repeating: 0, count: 44100) }
        try AVAudioFile(forWriting: url, settings: [AVFormatIDKey: kAudioFormatFLAC, AVSampleRateKey: 44100,
                                                     AVNumberOfChannelsKey: 2, AVEncoderBitDepthHintKey: 16]).write(from: buf)
        let prefs = try XCTUnwrap(UserDefaults(suiteName: key))
        defer { prefs.removePersistentDomain(forName: key) }
        prefs.set([dir.path], forKey: "roots")
        let model = MuseModel(preferences: prefs, directory: dir, activate: false)
        model.rescan()
        let a = LANAudio(displayName: "A-\(key)"), b = LANAudio(displayName: "B-\(key)")
        defer { a.disable(); b.disable(); model.shutdown() }
        func until(_ stage: String, _ condition: () -> Bool) async throws {
            let end = Date().addingTimeInterval(12)
            while !condition() {
                if let error = a.error ?? b.error { throw MuseError.message("\(stage): \(error)") }
                guard Date() < end else { throw MuseError.message("Timeout: \(stage)") }
                try await Task.sleep(for: .milliseconds(50))
            }
        }
        try await until("scan") { !model.tracks.isEmpty }
        a.start(model); b.start(model)
        try await until("Bonjour discovery") { a.peers.contains { $0.displayName == "B-\(key)" } }
        a.invite(try XCTUnwrap(a.peers.first { $0.displayName == "B-\(key)" }))
        try await until("invitation") { b.pending != nil }
        XCTAssertTrue(b.remoteTracks.isEmpty)
        b.accept(true)
        try await until("authorized catalogs") { !a.remoteTracks.isEmpty && !b.remoteTracks.isEmpty }
        a.push(try XCTUnwrap(model.tracks.first))
        try await until("push reception") { !b.title.isEmpty }
        try await until("push playback drained") { a.title.isEmpty && b.title.isEmpty }
        a.pull(try XCTUnwrap(a.remoteTracks.first))
        try await until("pull reception") { !a.title.isEmpty }
        try await until("pull playback drained") { a.title.isEmpty && b.title.isEmpty }
        XCTAssertNil(a.error); XCTAssertNil(b.error)
    }
}
