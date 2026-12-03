import XCTest
@testable import Muse

final class DecoderTests: XCTestCase {
    @MainActor
    func testLocalPCMStartsBeforeNextDecoderBlockOrEOF() async throws {
        guard let device = AudioOutputs.list().first(where: { $0.uid == AudioOutputs.defaultUID() }) else {
            throw XCTSkip("Requires a working default audio output")
        }
        let decoder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: decoder) }
        // Emit only 1024 silent stereo frames and keep stdout open.
        try Data("#!/bin/sh\n/bin/dd if=/dev/zero bs=8192 count=1 2>/dev/null\nexec /bin/sleep 8\n".utf8).write(to: decoder)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: decoder.path)
        let stream = try PCMStream(url: decoder, device: device, start: 0, volume: 0, decoderURL: decoder) { message in
            XCTFail("Unexpected completion: \(message ?? "EOF")")
        }
        defer { stream.stop() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !stream.node.isPlaying, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(stream.node.isPlaying, "Do not wait for five seconds of decoded samples or EOF")
    }

    func testPredecodedDSDHeadJoinsLiveTailWithoutDroppingOrRepeatingSamples() async throws {
        let decoder = try XCTUnwrap(Bundle.main.url(forAuxiliaryExecutable: "muse-decoder"))
        let rate = 48000, blocks = 460 // Just over five seconds of stereo DSD64.
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).dsf")
        defer { try? FileManager.default.removeItem(at: url) }
        var dsf = Data()
        func le<T: FixedWidthInteger>(_ n: T) { withUnsafeBytes(of: n.littleEndian) { dsf.append(contentsOf: $0) } }
        dsf.append(Data("DSD ".utf8)); le(UInt64(28)); le(UInt64(92 + blocks * 8192)); le(UInt64(0))
        dsf.append(Data("fmt ".utf8)); le(UInt64(52)); le(UInt32(1)); le(UInt32(0)); le(UInt32(2)); le(UInt32(2))
        le(UInt32(2822400)); le(UInt32(1)); le(UInt64(blocks * 32768)); le(UInt32(4096)); le(UInt32(0))
        dsf.append(Data("data".utf8)); le(UInt64(12 + blocks * 8192))
        for i in 0..<blocks { dsf.append(Data(repeating: UInt8(truncatingIfNeeded: i), count: 8192)) }
        try dsf.write(to: url)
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
