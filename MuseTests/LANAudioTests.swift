import AVFoundation
import ImageIO
import CryptoKit
import Network
import XCTest
@testable import Muse

final class LANAudioTests: XCTestCase {
    private func dsf(frames: Int, byte: UInt8) -> Data {
        let payload = ((frames + 2047) / 2048) * 8192
        var fixture = Data("DSD ".utf8)
        func le<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { fixture.append(contentsOf: $0) }
        }
        le(UInt64(28)); le(UInt64(payload + 92)); le(UInt64(0)); fixture.append(Data("fmt ".utf8)); le(UInt64(52))
        for value: UInt32 in [1,0,2,2,2822400,8] { le(value) }
        le(UInt64(frames * 16)); le(UInt32(4096)); le(UInt32(0)); fixture.append(Data("data".utf8))
        le(UInt64(payload + 12)); fixture.append(Data(repeating: byte, count: payload))
        return fixture
    }

    func testDSDConversionDecodesAtNegotiatedDACRate() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).dsf")
        try dsf(frames: 2048 * 16, byte: 0x69).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let decoder = try XCTUnwrap(PCMStream.decoder)
        var client = LANCapabilities.mac(dopRates: [], adaptive: false, allowDSDConversion: true)
        client.dacRates = [44100, 48000]
        let profiles = try client.profiles(rate: 2822400, channels: 2, dsd: true, flac: false, peer: client)
        let settings = LANStreamRequest(profile: try XCTUnwrap(profiles.first), capabilities: client, bufferSeconds: 5)
        let source = try LANNegotiatedSource.open(url: url, id: UUID(), start: 0, settings: settings, isDSD: true,
                                                  decoder: decoder, dsdFallbackRate: nil)
        XCTAssertEqual(source.profile.rate, 44100)
        var frames = 0
        while case .samples(_, let length, _) = try source.reader.next() { frames += length }
        XCTAssertEqual(frames, 8192)
    }

    func testContinuousDSDPacketsCrossTrackAfterSeek() async throws {
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent(".lan-dsd-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let first = dir.appendingPathComponent("first.dsf"), second = dir.appendingPathComponent("second.dsf")
        try dsf(frames: 4, byte: 0x11).write(to: first); try dsf(frames: 8192, byte: 0x22).write(to: second)
        let reader = try LANDSDReader(first, start: 1.5 / 176400)
        try await reader.prepare([Song(url: second, title: "", artist: "", album: "", albumArtist: "",
                                       disc: 0, number: 2, duration: 0, rate: 2822400, channels: 2, cover: nil, sacd: nil)])
        XCTAssertEqual(reader.album.trackFrames, [3, 8192])
        let receiver = try NetworkDSDSource(rate: reader.source.sampleRate, frames: reader.album.frames)
        guard case let .dsd(_, frame, data) = try reader.next() else { return XCTFail("Missing full packet") }
        try receiver.append(data, at: frame)
        XCTAssertEqual(data, Data(repeating: 0x11, count: 12) + Data(repeating: 0x22, count: (8192-3)*4))
        guard case let .dsd(_, tail, bytes) = try reader.next() else { return XCTFail("Missing final packet") }
        try receiver.append(bytes, at: tail)
        XCTAssertEqual(bytes, Data(repeating: 0x22, count: 12))
        XCTAssertTrue(receiver.complete)
        guard case .end(reader.id) = try reader.next() else { return XCTFail("Missing EOF") }
    }

    @MainActor func testNetworkDiscoveryRequiresVersionedValidIdentity() throws {
        let identity = LANPairing(key: .init()).id
        let endpoint = NWEndpoint.service(name: "test", type: LANDiscovery.service, domain: "local.", interface: nil)
        let hello = LANHello(version: 2, id: identity, name: "Studio", role: "server")
        let peer = try LANHello.discovered(hello.txt, at: endpoint)
        XCTAssertEqual(peer.id, identity)
        XCTAssertEqual(peer.displayName, "Studio")
        XCTAssertEqual(peer.role, .server)
        for invalid in [
            LANHello(version: 1, id: identity, name: "Studio", role: "server"),
            LANHello(version: 2, id: "not a key", name: "Studio", role: "server"),
            LANHello(version: 2, id: identity, name: String(repeating: "x", count: 64), role: "server"),
            LANHello(version: 2, id: identity, name: "Studio", role: "off")
        ] {
            XCTAssertThrowsError(try invalid.peer(at: endpoint))
            XCTAssertThrowsError(try LANHello.discovered(invalid.txt, at: endpoint))
        }
    }

    @MainActor func testControlCodecRejectsReplayAndOutOfOrderRecords() async throws {
        let key = SymmetricKey(size: .bits256)
        let channel = LANPairing.Channel(sendKey: key, receiveKey: key)
        let encoder = LANMessageCodec(), decoder = LANMessageCodec()
        func encode(_ message: LANMessage) async throws -> Data {
            try await withCheckedThrowingContinuation { continuation in
                encoder.encode(message, channel: channel) { continuation.resume(with: $0) }
            }
        }
        func decode(_ data: Data) async throws -> LANMessage {
            try await withCheckedThrowingContinuation { continuation in
                decoder.decode(data, channel: channel) { continuation.resume(with: $0) }
            }
        }
        let first = try await encode(.stop), second = try await encode(.failure("second"))
        do { _ = try await decode(second); XCTFail("Out-of-order record accepted") } catch is MuseError {}
        guard case .stop = try await decode(first) else { return XCTFail("First record lost") }
        do { _ = try await decode(first); XCTFail("Replayed record accepted") } catch is MuseError {}
        guard case .failure("second") = try await decode(second) else { return XCTFail("Second record lost") }
    }

    @MainActor private func controlPair(
        receive: @escaping (Data, @escaping () -> Void) throws -> Void,
        failure: @escaping (Error) -> Void
    ) async throws -> (NWListener, NWConnection, LANControlConnection) {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        let listening = expectation(description: "Loopback listener")
        let accepted = expectation(description: "Loopback accepted"), ready = expectation(description: "Loopback connected")
        var server: LANControlConnection?
        listener.stateUpdateHandler = { state in
            if case .ready = state { listening.fulfill() }
            if case .failed(let error) = state { XCTFail("\(error)"); listening.fulfill() }
        }
        listener.newConnectionHandler = { connection in
            MainActor.assumeIsolated {
                let control = LANControlConnection(connection) { _, error in failure(error) }
                server = control
                control.start(ready: {}, receive: receive)
                accepted.fulfill()
            }
        }
        listener.start(queue: .main)
        await fulfillment(of: [listening], timeout: 3)
        guard let port = listener.port else { listener.cancel(); throw MuseError.message("Loopback listener unavailable") }
        let client = NWConnection(to: .hostPort(host: .ipv4(.loopback), port: port), using: .tcp)
        client.stateUpdateHandler = { state in
            if case .ready = state { ready.fulfill() }
            if case .failed(let error) = state { XCTFail("\(error)"); ready.fulfill() }
        }
        client.start(queue: .main)
        await fulfillment(of: [accepted, ready], timeout: 3)
        guard let server else { client.cancel(); listener.cancel(); throw MuseError.message("Loopback connection unavailable") }
        return (listener, client, server)
    }

    private func wire(_ data: Data) -> Data {
        var size = UInt32(data.count).bigEndian
        return withUnsafeBytes(of: &size) { Data($0) } + data
    }

    private func write(_ data: Data, to connection: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    @MainActor func testControlFramingHandlesFragmentsBackpressureAndLargeRecords() async throws {
        let first = expectation(description: "First record"), second = expectation(description: "Second record")
        let reply = expectation(description: "Framed reply")
        let small = Data("hello".utf8), large = Data(repeating: 0x69, count: 2*1024*1024)
        var received: [Data] = [], advance: (() -> Void)?
        let (listener, client, server) = try await controlPair(receive: { bytes, next in
            received.append(bytes)
            if received.count == 1 { advance = next; first.fulfill() }
            else { next(); second.fulfill() }
        }, failure: { XCTFail("\($0)") })
        defer { server.stop(); client.cancel(); listener.cancel() }
        let packet = wire(small)
        try await write(Data(packet.prefix(1)), to: client)
        try await write(Data(packet.dropFirst(1).prefix(5)), to: client)
        try await write(Data(packet.dropFirst(6)), to: client)
        await fulfillment(of: [first], timeout: 3)
        server.authorize()
        let sending = Task { try await write(wire(large), to: client) }
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(received, [small])
        advance?(); advance = nil
        try await sending.value
        await fulfillment(of: [second], timeout: 3)
        XCTAssertEqual(received, [small, large])
        let expected = wire(small)
        client.receive(minimumIncompleteLength: expected.count, maximumLength: expected.count) { bytes, _, _, error in
            XCTAssertNil(error); XCTAssertEqual(bytes, expected); reply.fulfill()
        }
        try server.send(small)
        await fulfillment(of: [reply], timeout: 3)
    }

    @MainActor func testControlRejectsInvalidLengthsBeforeReadingPayload() async throws {
        for (authenticated, length) in [(false, 0), (false, 4097), (true, LANControlConnection.maximumRecord + 1)] {
            let rejected = expectation(description: "Rejected length \(length)")
            let (listener, client, server) = try await controlPair(receive: { _, _ in XCTFail("Invalid frame delivered") },
                                                                 failure: { _ in rejected.fulfill() })
            defer { server.stop(); client.cancel(); listener.cancel() }
            if authenticated { server.authorize() }
            var size = UInt32(length).bigEndian
            try await write(withUnsafeBytes(of: &size) { Data($0) }, to: client)
            await fulfillment(of: [rejected], timeout: 3)
        }
    }

    @MainActor func testReplacingBackpressuredPCMAndAACDoesNotBlockControl() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MUSE_LAN_INTEGRATION"] == "1",
                          "Requires Local Network permission")
        let key = SymmetricKey(size: .bits256)
        let channel = LANPairing.Channel(sendKey: key, receiveKey: key)
        let (listener, controlClient, controlServer) = try await controlPair(receive: { _, next in next() },
                                                                          failure: { XCTFail("\($0)") })
        defer { controlServer.stop(); controlClient.cancel(); listener.cancel() }
        for payload in [LANAudioTCP.Payload.pcm, .aac] {
            let id = UUID()
            let sender = LANAudioTCP(id: id, payload: payload, channel: channel) { XCTFail("\($0)") }
            let receiver = LANAudioTCP(id: id, payload: payload, channel: channel) { XCTFail("\($0)") }
            defer { receiver.stop(); sender.stop() }
            let first = expectation(description: "First \(payload) packet")
            var heldRead: (() -> Void)?
            let packet: LANMessage = payload == .pcm ? .samples(id, 8192, Data(count: 65536))
                : .aac(id, .init(sizes: [4096], bytes: Data(count: 4096), skip: 0, frames: 8192))
            try sender.listen { endpoint in
                do {
                    try receiver.connect(to: endpoint) {
                        receiver.receive { message, next in
                            switch message {
                            case .samples(let token, _, _), .aac(let token, _): XCTAssertEqual(token, id)
                            default: XCTFail("Unexpected audio record")
                            }
                            heldRead = next; first.fulfill()
                        }
                        do { try sender.send(packet, done: {}) } catch { XCTFail("\(error)") }
                    }
                } catch { XCTFail("\(error)") }
            }
            await fulfillment(of: [first], timeout: 5)
            XCTAssertNotNil(heldRead)
            for _ in 0..<48 { try sender.send(packet, done: {}) }
            let reply = expectation(description: "Control bypasses old audio")
            let marker = wire(Data("next stream".utf8))
            controlClient.receive(minimumIncompleteLength: marker.count, maximumLength: marker.count) { data, _, _, error in
                XCTAssertNil(error); XCTAssertEqual(data, marker); reply.fulfill()
            }
            try controlServer.send(Data("next stream".utf8))
            await fulfillment(of: [reply], timeout: 1)
            receiver.stop(); sender.stop()
            heldRead?(); heldRead = nil

            let newID = UUID(), received = expectation(description: "Replacement audio")
            let replacement = LANAudioTCP(id: newID, payload: payload, channel: channel) { XCTFail("\($0)") }
            let destination = LANAudioTCP(id: newID, payload: payload, channel: channel) { XCTFail("\($0)") }
            defer { destination.stop(); replacement.stop() }
            try replacement.listen { endpoint in
                do {
                    try destination.connect(to: endpoint) {
                        destination.receive { message, next in
                            guard case .end(newID) = message else { return XCTFail("Old stream leaked into replacement") }
                            next(); received.fulfill()
                        }
                        do { try replacement.send(.end(newID), done: {}) } catch { XCTFail("\(error)") }
                    }
                } catch { XCTFail("\(error)") }
            }
            await fulfillment(of: [received], timeout: 3)
        }
    }

    @MainActor func testCatalogCodecPreservesOrderingWithoutBlockingMainActor() async throws {
        let catalog = (0..<50_000).map { i in
            LANTrack(id: UUID(), title: "Track \(i)", artist: "Artist",
                     metadata: RemoteMetadata(albumID: RemoteLibrary.id("Album \(i / 10)"), album: "Album \(i / 10)",
                                              albumArtist: "Artist", fileType: "flac", disc: 1, number: i % 10,
                                              channels: 2, bits: 24, rate: 44100, duration: 240,
                                              coverID: nil, area: nil, directoryName: "Album \(i / 10)", transportControls: true))
        }
        let key = SymmetricKey(size: .bits256)
        let channel = LANPairing.Channel(sendKey: key, receiveKey: key)
        let encoder = LANMessageCodec(), decoder = LANMessageCodec()
        let encoded = expectation(description: "Encoded in order"), decoded = expectation(description: "Decoded in order")
        encoded.expectedFulfillmentCount = 3; decoded.expectedFulfillmentCount = 3
        var packets: [Data] = [], cases: [String] = [], longest = Duration.zero, ticks = 0
        let heartbeat = Task {
            var previous = ContinuousClock.now
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(10)) } catch { return }
                let now = ContinuousClock.now
                longest = max(longest, previous.duration(to: now)); ticks += 1; previous = now
            }
        }
        defer { heartbeat.cancel(); encoder.cancel(); decoder.cancel() }
        for message in [LANMessage.library(catalog), .stop, .failure("after stop")] {
            encoder.encode(message, channel: channel) { result in
                do { packets.append(try result.get()) } catch { XCTFail("\(error)") }
                encoded.fulfill()
            }
        }
        await fulfillment(of: [encoded], timeout: 15)
        for packet in packets {
            decoder.decode(packet, channel: channel) { result in
                do {
                    switch try result.get() {
                    case .library(let tracks):
                        XCTAssertEqual(tracks.count, catalog.count)
                        XCTAssertEqual(tracks.first?.id, catalog.first?.id)
                        XCTAssertEqual(tracks.last?.id, catalog.last?.id)
                        cases.append("catalog")
                    case .stop: cases.append("stop")
                    case .failure(let text): cases.append(text)
                    default: XCTFail("Unexpected message")
                    }
                } catch { XCTFail("\(error)") }
                decoded.fulfill()
            }
        }
        await fulfillment(of: [decoded], timeout: 15)
        XCTAssertEqual(cases, ["catalog", "stop", "after stop"])
        XCTAssertGreaterThan(ticks, 0)
        print("50,000-track LAN codec: longest main-actor heartbeat gap \(longest)")
        XCTAssertLessThan(longest, .milliseconds(200))
        let obsolete = LANMessageCodec(), discarded = expectation(description: "Disconnected session")
        discarded.isInverted = true
        obsolete.encode(.stop, channel: channel) { _ in discarded.fulfill() }
        obsolete.cancel()
        await fulfillment(of: [discarded], timeout: 0.1)
    }

    func testDirectEndpointRejectsNonlocalNamesAndZeroPort() {
        XCTAssertNoThrow(try LANAudioTCPEndpoint(localName: "Studio-Mac-2", port: 49152).destination())
        for name in ["", "studio.example.org", "studio.local.", "::1", "-studio", "studio-"] {
            XCTAssertThrowsError(try LANAudioTCPEndpoint(localName: name, port: 49152).destination())
        }
        XCTAssertThrowsError(try LANAudioTCPEndpoint(localName: "studio", port: 0).destination())
    }

    func testNativeFLACMatchesLocalDecodeAfterSeekThroughPartialTail() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).flac")
        defer { try? FileManager.default.removeItem(at: url) }
        let rate = 192000.0, n = 37123
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2))
        let signal = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(n)))
        signal.frameLength = UInt32(n)
        let src = try XCTUnwrap(signal.floatChannelData)
        for i in 0..<n {
            src[0][i] = Float(sin(Double(i)*0.02))*0.7
            src[1][i] = Float(cos(Double(i)*0.03))*0.6
        }
        try AVAudioFile(forWriting: url, settings: [AVFormatIDKey: kAudioFormatFLAC, AVSampleRateKey: rate,
            AVNumberOfChannelsKey: 2, AVEncoderBitDepthHintKey: 24]).write(from: signal)
        let reference = try AVAudioFile(forReading: url)
        try reference.read(into: signal)
        for offset in [0, 13001] {
            let id = UUID(), reader = try LANFLACReader(url, id: id, start: Double(offset)/rate)
            let decoder = try LANCompressedDecoder(reader.format)
            var pos = offset, byteCount = 0
            while case .flac(id, let batch) = try reader.next() {
                let pcm = try decoder.decode(batch)
                let frames = Int(pcm.frameLength), planes = try XCTUnwrap(pcm.floatChannelData)
                XCTAssertLessThanOrEqual(pos+frames, n)
                for c in 0..<2 { XCTAssertEqual(memcmp(planes[c], src[c]+pos, frames*4), 0) }
                pos += frames; byteCount += batch.bytes.count
            }
            XCTAssertEqual(pos, n)
            XCTAssertLessThan(byteCount, (n-offset)*8)
            XCTAssertThrowsError(try decoder.decode(LANCompressedBatch(sizes: [32], bytes: Data(), skip: 0, frames: 1)))
        }
    }

    func testHighRatePCMStaysAheadWithDelayedCreditsAndBoundedLookahead() {
        // 192 kHz stereo; 250 ms round trip and room for one 8192-frame packet every 20 ms.
        func simulate(_ peerLimit: Int?) -> (starved: Bool, finalFrames: Int) {
            let window = LANBufferWindow(rate: 192000, maxCredits: peerLimit)
            var due: [Int] = [], buffered = 0, started = false, starved = false
            for tick in 0..<1500 {
                if tick.isMultiple(of: 2), let first = due.first, first <= tick {
                    due.removeFirst(); buffered += 8192; started = true
                }
                if started {
                    if buffered < 1920 { starved = true }
                    buffered = max(0, buffered-1920)
                }
                while window.canRequest(buffered: buffered, outstanding: due.count) { due.append(tick+25) }
                XCTAssertLessThanOrEqual(buffered + due.count*8192, window.capacity)
            }
            return (starved, buffered)
        }
        XCTAssertTrue(simulate(nil).starved)
        let updated = simulate(LANBufferWindow.pcmCreditLimit)
        XCTAssertFalse(updated.starved)
        XCTAssertGreaterThan(updated.finalFrames, 192000*4)
    }

    func testFLACWindowRefillsInBatchesWithoutIncreasingLookahead() {
        let window = LANBufferWindow(rate: 192000, maxCredits: LANBufferWindow.pcmCreditLimit)
        var outstanding = 0, buffered = 0, controls = 0
        for _ in 0..<1200 {
            let grant = window.grant(buffered: buffered, outstanding: outstanding)
            if grant > 0 { controls += 1; outstanding += grant }
            XCTAssertLessThanOrEqual(outstanding, window.creditLimit)
            XCTAssertLessThanOrEqual(buffered + outstanding*8192, window.capacity)
            XCTAssertGreaterThan(outstanding, 0)
            outstanding -= 1
            buffered += 8064
            if buffered >= 4*192000 { buffered -= 8064 }
        }
        XCTAssertLessThan(controls, 120)
        XCTAssertEqual(window.grant(buffered: window.capacity, outstanding: 0), 0)
    }

    func testPCMOnlyRebuffersAfterUnderrunAndPlaysShortTail() {
        for rate in [44100, 88200, 192000] {
            var recovery = LANPCMRecovery()
            XCTAssertTrue(recovery.ready(frames: 1, rate: Double(rate), atEnd: false))
            recovery.drained()
            for frames in [8192, rate/2-1] {
                XCTAssertFalse(recovery.ready(frames: frames, rate: Double(rate), atEnd: false))
            }
            XCTAssertTrue(recovery.ready(frames: rate/2, rate: Double(rate), atEnd: false))
            recovery.drained()
            XCTAssertFalse(recovery.ready(frames: 0, rate: Double(rate), atEnd: true))
            XCTAssertTrue(recovery.ready(frames: 1, rate: Double(rate), atEnd: true))
            XCTAssertEqual(recovery.underruns, 2)
        }
    }

    func testLookaheadIsFilledIndependentlyOfDoPStartup() throws {
        for rate in [44100, 96000, 192000, 1411200] {
            let window = LANBufferWindow(rate: Double(rate))
            var buffered = 0
            while window.canRequest(buffered: buffered, outstanding: 0) { buffered += 8192 }
            XCTAssertGreaterThanOrEqual(buffered, rate*5)
            XCTAssertFalse(window.canRequest(buffered: buffered-8192, outstanding: 1))
            XCTAssertTrue(window.canRequest(buffered: buffered-8192, outstanding: 0))
        }
        for multiplier in [64,128,256,512] {
            let rate = 44100*multiplier
            let source = try NetworkDSDSource(rate: rate, frames: UInt64(rate), maxCredits: LANBufferWindow.dsdCreditLimit)
            var credits = 0
            while source.window.canRequest(buffered: 0, outstanding: credits) { credits += 1 }
            XCTAssertGreaterThanOrEqual(Double(credits*8192), source.carrier)
            XCTAssertLessThan(Double((credits-1)*8192), source.carrier)
            XCTAssertFalse(source.readyForOutput)
            for frame in stride(from: 0, to: 24576, by: 8192) where !source.readyForOutput {
                try source.append(Data(repeating: 0x69, count: 8192*4), at: UInt64(frame))
            }
            XCTAssertTrue(source.readyForOutput)
            XCTAssertLessThan(Double(source.buffered)/source.carrier, 0.05)
            XCTAssertTrue(source.window.canRequest(buffered: source.buffered, outstanding: 0))
        }
    }

    func testDSDCreditsRespectLegacyLimitAndShortTail() throws {
        let legacy = try NetworkDSDSource(rate: 44100*512, frames: 8193)
        XCTAssertFalse(legacy.window.canRequest(buffered: 0, outstanding: 4))
        let short = try NetworkDSDSource(rate: 44100*512, frames: 8193, maxCredits: LANBufferWindow.dsdCreditLimit)
        XCTAssertTrue(short.needsCredit(outstanding: 2))
        XCTAssertFalse(short.needsCredit(outstanding: 3))
        try short.append(Data(repeating: 0x69, count: 8192*4), at: 0)
        try short.append(Data(repeating: 0x69, count: 4), at: 8192)
        XCTAssertTrue(short.needsCredit(outstanding: 0))
        XCTAssertFalse(short.needsCredit(outstanding: 1))
    }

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
        let token = UUID(), offset = 4410
        let resumed = try LANReader(url, id: token, start: 0.1)
        guard case let .samples(id, n, data) = try resumed.next() else { return XCTFail("Missing resumed PCM") }
        XCTAssertEqual(id, token)
        XCTAssertEqual(n, 9001-offset)
        XCTAssertEqual(data.withUnsafeBytes { $0.loadUnaligned(as: Float.self) }, planes[0][offset])
    }

    @MainActor
    func testTwoBonjourPeersPushAndPull() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MUSE_LAN_INTEGRATION"] == "1",
                          "Requires Local Network permission and a working output device")
        let fm = FileManager.default, key = UUID().uuidString
        let dir = fm.temporaryDirectory.appendingPathComponent(key)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: dir) }
        let icon = try XCTUnwrap(Bundle.main.url(forResource: "Muse", withExtension: "icns"))
        try RemoteLibrary.thumbnail(icon).write(to: dir.appendingPathComponent("cover.png"))
        let url = dir.appendingPathComponent("Silent.flac")
        try "[00:00.00]Intro\n[00:01.25]Next".write(to: dir.appendingPathComponent("Silent.lrc"),
                                                     atomically: true, encoding: .utf8)
        let fmt = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2))
        let buf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 6*44100))
        buf.frameLength = buf.frameCapacity
        let channels = try XCTUnwrap(buf.floatChannelData)
        for c in 0..<2 { channels[c].initialize(repeating: 0, count: Int(buf.frameLength)) }
        try AVAudioFile(forWriting: url, settings: [AVFormatIDKey: kAudioFormatFLAC, AVSampleRateKey: 44100,
                                                     AVNumberOfChannelsKey: 2, AVEncoderBitDepthHintKey: 16]).write(from: buf)
        try MetadataService().write(MediaMetadata(tags: [.init(key: "REPLAYGAIN_TRACK_GAIN", value: "-6.0206 dB"),
                                                        .init(key: "REPLAYGAIN_ALBUM_GAIN", value: "+6.0206 dB")]), to: url)
        let dsfURL = dir.appendingPathComponent("SilentDSD.dsf")
        var fixture = dsf(frames: 2048, byte: 0x69)
        try fixture.write(to: dsfURL)
        let prefs = try XCTUnwrap(UserDefaults(suiteName: key))
        defer { prefs.removePersistentDomain(forName: key) }
        prefs.set([dir.path], forKey: "roots")
        prefs.set(0.4, forKey: "volume")
        prefs.set("track", forKey: "replayGainMode")
        let model = MuseModel(preferences: prefs, directory: dir, activate: false)
        model.rescan()
        let bPrefs = try XCTUnwrap(UserDefaults(suiteName: key + "-b"))
        defer { bPrefs.removePersistentDomain(forName: key + "-b") }
        let aKey = LANPairing(key: .init()), bKey = LANPairing(key: .init())
        defer {
            for id in [aKey.id, bKey.id] {
                let dir = RemoteLibrary.directory(id)
                if fm.fileExists(atPath: dir.path) { try? fm.removeItem(at: dir) }
            }
        }
        var a = LANAudio(displayName: "A-\(key)", preferences: prefs, pairing: aKey)
        var b = LANAudio(displayName: "B-\(key)", preferences: bPrefs, pairing: bKey)
        defer { a.disable(); b.disable(); model.shutdown() }
        func until(_ stage: String, _ condition: () -> Bool) async throws {
            let end = Date().addingTimeInterval(12)
            while !condition() {
                if let error = a.error ?? b.error { throw MuseError.message("\(stage): \(error)") }
                guard Date() < end else { throw MuseError.message("Timeout: \(stage)") }
                try await Task.sleep(for: .milliseconds(50))
            }
        }
        try await until("scan") { model.tracks.count == 2 }
        a.startOnLaunch(model)
        XCTAssertFalse(a.enabled)
        a.setRole(.both, model: model); b.setRole(.both, model: model)
        try await until("Bonjour discovery") { a.peers.contains { $0.displayName == "B-\(key)" } }
        a.invite(try XCTUnwrap(a.peers.first { $0.displayName == "B-\(key)" }))
        try await until("invitation") { b.pending != nil }
        XCTAssertTrue(b.remoteTracks.isEmpty)
        b.accept(true)
        try await until("authorized catalogs") { !a.remoteTracks.isEmpty && !b.remoteTracks.isEmpty }
        let pcm = try XCTUnwrap(model.tracks.first { !$0.isDSD })
        a.push(pcm)
        try await until("push reception") { !b.title.isEmpty }
        XCTAssertEqual(try XCTUnwrap(b.pcmOutputVolume), 0.2, accuracy: 0.00001)
        try await until("push playback drained") { a.title.isEmpty && b.title.isEmpty }
        try await until("remote album index") { a.index(bKey.id) != nil }
        let rows = try XCTUnwrap(a.index(bKey.id)).albums.flatMap(\.songs)
        let selected = try XCTUnwrap(rows.first { $0.museTitle == pcm.museTitle })
        XCTAssertFalse(selected.url.isFileURL)
        let cachedArt = try XCTUnwrap(selected.cover)
        try await until("cached full-quality thumbnail") { fm.fileExists(atPath: cachedArt.path) }
        let imageSource = try XCTUnwrap(CGImageSourceCreateWithURL(cachedArt as CFURL, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(imageSource, 0, nil))
        XCTAssertEqual(CGImageSourceGetType(imageSource) as String?, "public.png")
        XCTAssertEqual(max(image.width, image.height), 480)
        a.play([selected, selected], starting: selected, from: bKey.id)
        try await until("remote lyrics") { a.lyrics(for: selected.url, peer: bKey.id)?.line(at: 1.25) == "Next" }
        XCTAssertEqual(a.lyrics(for: selected.url, peer: bKey.id)?.line(at: 0), "Intro")
        XCTAssertNil(a.lyrics(for: selected.url, peer: aKey.id))
        try await until("pull reception") { !a.title.isEmpty }
        XCTAssertTrue(model.signal.contains("TCP · FLAC → PCM"))
        XCTAssertEqual(try XCTUnwrap(a.pcmOutputVolume), 0.2, accuracy: 0.00001)
        model.replayGainMode = .off
        XCTAssertEqual(try XCTUnwrap(a.pcmOutputVolume), 0.4, accuracy: 0.00001)
        model.replayGainMode = .album
        model.volume = 0.6
        XCTAssertEqual(try XCTUnwrap(a.pcmOutputVolume), 1.2, accuracy: 0.00001)
        XCTAssertEqual(model.current?.id, selected.id)
        XCTAssertEqual(model.upcoming.count, 1)
        try await until("remote clock") { a.position > 0.1 }
        model.toggle()
        XCTAssertFalse(model.playing)
        XCTAssertGreaterThan(model.position, 0)
        let pausedPosition = model.position
        try await until("fill roughly five seconds while manually paused") { a.queuedFrames >= 5*44100 }
        XCTAssertEqual(a.position, pausedPosition)
        XCTAssertFalse(b.title.isEmpty)
        model.toggle()
        try await until("continue from held buffer") { a.position > pausedPosition + 0.1 }
        model.toggle()
        model.seek(2)
        XCTAssertFalse(a.receivingAudio)
        prefs.set(true, forKey: "lanFLACUseMultipeer")
        model.toggle()
        try await until("resume from seek") { a.receivingAudio && a.position > 2.1 }
        XCTAssertTrue(model.signal.contains("LAN · FLAC → PCM"))
        prefs.removeObject(forKey: "lanFLACUseMultipeer")
        try "[00:00.00]Revised".write(to: dir.appendingPathComponent("Silent.lrc"), atomically: true, encoding: .utf8)
        model.next()
        try await until("next remote track") { a.receivingAudio && a.position < 2 }
        try await until("replayed track reloads edited sidecar") { a.lyrics(for: selected.url, peer: bKey.id)?.line(at: 0) == "Revised" }
        XCTAssertTrue(model.upcoming.isEmpty)
        try fm.removeItem(at: dir.appendingPathComponent("Silent.lrc"))
        model.previous()
        try await until("previous remote track") { a.receivingAudio }
        XCTAssertNil(a.lyrics(for: selected.url, peer: bKey.id))
        XCTAssertEqual(model.upcoming.count, 1)
        model.removeQueued(at: [model.history.count + 1])
        prefs.set(true, forKey: "lanForcePCMForFLAC")
        model.seek(5)
        try await until("PCM compatibility path") { a.receivingAudio && model.signal.contains("LAN · PCM ·") }
        try await until("pull playback drained") { a.title.isEmpty && b.title.isEmpty }
        try await until("queue ended") { model.current == nil && !model.playing }
        XCTAssertNil(a.error); XCTAssertNil(b.error)
        let dsd = try XCTUnwrap(model.tracks.first { $0.isDSD })
        a.pull(try XCTUnwrap(a.remoteTracks.first { $0.title == dsd.museTitle }))
        let deadline = Date().addingTimeInterval(5)
        while model.notice?.contains(L10n.text("lan.noCompatibleFormat")) != true || model.playing {
            guard Date() < deadline else { return XCTFail("Negotiation should refuse unauthorized DSD conversion") }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(model.notice?.contains(L10n.text("lan.noCompatibleFormat")) == true)
        XCTAssertNil(b.error)
        XCTAssertTrue(a.title.isEmpty && b.title.isEmpty)
        model.refreshDevices()
        XCTAssertNotNil(model.effectiveDevice)
        model.allowNetworkDSDConversion = true
        let converted = expectation(description: "Receiving peer started decoded PCM on its selected output")
        let observation = a.$title.filter { $0.contains("DSD → PCM") }.prefix(1).sink { _ in converted.fulfill() }
        a.pull(try XCTUnwrap(a.remoteTracks.first { $0.title == dsd.museTitle }))
        await fulfillment(of: [converted], timeout: 8)
        observation.cancel()
        try await until("converted DSD drained") { a.title.isEmpty && b.title.isEmpty }
        XCTAssertNil(a.error); XCTAssertNil(b.error)
        a.disable(); b.disable()
        a.setRole(.client, model: model); b.setRole(.server, model: model)
        a.disable(); b.disable()
        a = LANAudio(displayName: "renamed-A-\(key)", preferences: prefs, pairing: aKey)
        b = LANAudio(displayName: "renamed-B-\(key)", preferences: bPrefs, pairing: bKey)
        a.loadCached(bKey.id)
        try await until("offline catalog") { a.index(bKey.id)?.albums.flatMap(\.songs).count == 2 }
        a.rename(bKey.id, "Listening room")
        XCTAssertEqual(a.name(bKey.id), "Listening room")
        a.startOnLaunch(model); b.startOnLaunch(model)
        try await until("client automatically reconnects to advertising server") { !a.remoteTracks.isEmpty && b.connected != nil }
        XCTAssertEqual(a.role, .client); XCTAssertEqual(b.role, .server)
        XCTAssertTrue(b.peers.isEmpty); XCTAssertTrue(b.remoteTracks.isEmpty)
        XCTAssertNil(b.activeLibrary)
        // The raw DoP reader requires the declared block count to match. The PCM
        // decoder can still play the intact block when the sample count is overstated.
        fixture.replaceSubrange(64..<72, with: [0,0,1,0,0,0,0,0])
        try fixture.write(to: dsfURL)
        let remoteDSD = try XCTUnwrap(rows.first { $0.isDSD })
        model.allowNetworkDSDConversion = false
        a.play([remoteDSD], starting: remoteDSD, from: bKey.id)
        let reason = L10n.text("lan.noCompatibleFormat")
        try await until("unauthorized conversion fails before requesting source audio") { model.notice?.contains(reason) == true && !model.playing }
        XCTAssertNil(b.error)
        model.allowNetworkDSDConversion = true
        let fallback = expectation(description: "PCM fallback despite raw block-count failure")
        let fallbackObserver = a.$title.filter { $0.contains("DSD → PCM") }.prefix(1).sink { _ in fallback.fulfill() }
        a.play([remoteDSD], starting: remoteDSD, from: bKey.id)
        await fulfillment(of: [fallback], timeout: 8)
        fallbackObserver.cancel()
        try await until("fallback audio drained") { model.current == nil && a.title.isEmpty && b.title.isEmpty }
        XCTAssertNil(a.error); XCTAssertNil(b.error)
        a.play([remoteDSD, selected, remoteDSD], starting: selected, from: bKey.id)
        model.seek(2)
        try await until("playing before quit") { a.receivingAudio && a.position > 2.1 }
        model.shutdown()
        b.disable(); a.disable()
        let relaunched = MuseModel(preferences: prefs, directory: dir, activate: false)
        defer { relaunched.shutdown() }
        relaunched.rescan()
        try await until("restore without network") { relaunched.busy == nil }
        XCTAssertEqual(relaunched.current, selected)
        XCTAssertEqual(relaunched.upcoming, [remoteDSD])
        XCTAssertEqual(relaunched.remotePeer, bKey.id)
        let savedPosition = relaunched.position
        XCTAssertGreaterThan(savedPosition, 2)
        XCTAssertFalse(relaunched.playing)
        a = LANAudio(displayName: "restarted-A-\(key)", preferences: prefs, pairing: aKey)
        b.setRole(.server, model: model)
        a.startOnLaunch(relaunched)
        try await until("restore connection, not playback") { !a.remoteTracks.isEmpty }
        XCTAssertFalse(a.receivingAudio)
        XCTAssertFalse(relaunched.playing)
        b.restartAfterWake()
        XCTAssertNil(b.connected)
        XCTAssertEqual(b.role, .server)
        let reconnectDeadline = Date().addingTimeInterval(20)
        while b.connected == nil || a.connected == nil || a.remoteTracks.isEmpty {
            guard Date() < reconnectDeadline else { return XCTFail("Paired client did not reconnect after server wake") }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertNil(b.pending)
        XCTAssertFalse(relaunched.playing)
        relaunched.toggle()
        try await until("explicit remote resume after restart") { a.receivingAudio && a.position >= savedPosition }
        relaunched.toggle()
        b.forget(aKey.id)
        b.startOnLaunch(model)
        XCTAssertTrue(b.enabled)
        XCTAssertNil(b.trusted[aKey.id])
        XCTAssertFalse(fm.fileExists(atPath: RemoteLibrary.directory(aKey.id).path))
    }

    @MainActor
    func testAdaptiveLoopbackRecoversAndPreservesLegacyPeer() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MUSE_LAN_INTEGRATION"] == "1",
                          "Requires Local Network permission and a working output device")
        let key = UUID().uuidString, fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(key)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: dir) }
        let serverPrefs = try XCTUnwrap(UserDefaults(suiteName: key))
        let clientPrefs = try XCTUnwrap(UserDefaults(suiteName: key + "-client"))
        defer { serverPrefs.removePersistentDomain(forName: key); clientPrefs.removePersistentDomain(forName: key + "-client") }
        serverPrefs.set([dir.path], forKey: "roots")
        clientPrefs.set(true, forKey: "lanForcePCMForFLAC")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44100))
        buffer.frameLength = 44100
        let planes = try XCTUnwrap(buffer.floatChannelData)
        for channel in 0..<2 {
            for frame in 0..<44100 { planes[channel][frame] = Float(sin(Double(frame) * 0.15)) * 0.4 }
        }
        do {
            let file = try AVAudioFile(forWriting: dir.appendingPathComponent("Network.flac"),
                settings: [AVFormatIDKey: kAudioFormatFLAC, AVSampleRateKey: 44100,
                           AVNumberOfChannelsKey: 2, AVEncoderBitDepthHintKey: 24])
            for _ in 0..<80 { try file.write(from: buffer) }
        }
        let serverModel = MuseModel(preferences: serverPrefs, directory: dir, activate: false)
        var playbackActivities = 0, legacyActivities = 0
        let activity = PlaybackActivity(begin: { _ in playbackActivities += 1; return NSObject() },
                                        end: { _ in playbackActivities -= 1 })
        let legacyActivity = PlaybackActivity(begin: { _ in legacyActivities += 1; return NSObject() },
                                              end: { _ in legacyActivities -= 1 })
        let clientModel = MuseModel(preferences: clientPrefs, directory: dir, activate: false, playbackActivity: activity)
        clientModel.volume = 0
        let serverKey = LANPairing(key: .init()), clientKey = LANPairing(key: .init())
        defer {
            for id in [serverKey.id, clientKey.id] {
                let cache = RemoteLibrary.directory(id)
                if fm.fileExists(atPath: cache.path) { try? fm.removeItem(at: cache) }
            }
        }
        let limit = LANTestDeliveryLimit(bytesPerSecond: 125000)
        let server = LANAudio(displayName: "Adaptive-server-\(key)", preferences: serverPrefs, pairing: serverKey,
                              deliveryDelay: { limit.delay($0) })
        var client = LANAudio(displayName: "Adaptive-client-\(key)", preferences: clientPrefs, pairing: clientKey,
                              playbackActivity: legacyActivity)
        defer { client.disable(); server.disable(); clientModel.shutdown(); serverModel.shutdown() }
        func until(_ stage: String, timeout: Double = 12, _ condition: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(timeout)
            while !condition() {
                if let error = server.error ?? client.error { throw MuseError.message("\(stage): \(error)") }
                guard Date() < deadline else {
                    throw MuseError.message("Timeout: \(stage); \(clientModel.signal); \(client.networkStatus)")
                }
                try await Task.sleep(for: .milliseconds(50))
            }
        }
        serverModel.rescan()
        try await until("scan") { serverModel.tracks.count == 1 }
        server.setRole(.server, model: serverModel); client.setRole(.client, model: clientModel)
        try await until("discover") { client.peers.contains { $0.id == serverKey.id } }
        client.invite(try XCTUnwrap(client.peers.first { $0.id == serverKey.id }))
        try await until("invitation") { server.pending != nil }
        server.accept(true)
        try await until("catalog") { client.index(serverKey.id) != nil }
        XCTAssertEqual(playbackActivities, 0); XCTAssertEqual(legacyActivities, 0)
        let indexed = try XCTUnwrap(client.index(serverKey.id)?.albums.first?.songs.first)
        let song = Song(url: indexed.url, title: indexed.title, artist: indexed.artist,
                        album: indexed.album, albumArtist: indexed.albumArtist, disc: indexed.disc, number: indexed.number,
                        duration: 0, rate: indexed.rate, channels: indexed.channels, cover: indexed.cover,
                        sacd: indexed.sacd, flacBits: indexed.flacBits)
        client.play([song, song], starting: song, from: serverKey.id)
        XCTAssertEqual(playbackActivities, 1)
        try await until("limited link selects AAC") { clientModel.signal.contains("AAC-LC") && client.position > 0.1 }
        XCTAssertEqual(clientModel.current?.duration, 0)
        XCTAssertEqual(playbackActivities, 1); XCTAssertEqual(legacyActivities, 0)
        XCTAssertTrue(client.networkStatus.contains("15"))
        XCTAssertLessThanOrEqual(client.queuedFrames, 15*48000 + 4*8192)
        XCTAssertEqual(clientModel.upcoming.count, 1)
        clientPrefs.set(true, forKey: "lanFLACUseMultipeer")
        clientModel.seek(client.position)
        try await until("AAC control-channel fallback") {
            client.receivingAudio && clientModel.signal.contains("AAC-LC") && client.queuedFrames > 0
        }
        clientPrefs.removeObject(forKey: "lanFLACUseMultipeer")
        let before = client.position
        limit.set(bytesPerSecond: 2500000)
        try await until("stable link restores original PCM", timeout: 50) { clientModel.signal.contains("LAN · PCM ·") && client.position > before }
        XCTAssertEqual(clientModel.current?.id, song.id)
        XCTAssertEqual(clientModel.upcoming.count, 1)
        XCTAssertLessThanOrEqual(client.queuedFrames, 15*44100 + 4*8192)
        clientModel.toggle()
        XCTAssertEqual(playbackActivities, 0); XCTAssertEqual(legacyActivities, 0)
        XCTAssertTrue(client.holdingPCM)
        let paused = client.position
        clientModel.adaptiveNetworkPlayback = false
        XCTAssertFalse(client.receivingAudio)
        XCTAssertFalse(clientModel.playing)
        XCTAssertEqual(clientModel.position, paused, accuracy: 0.05)
        clientModel.toggle()
        XCTAssertEqual(playbackActivities, 1)
        try await until("disabled adaptation restores fixed quality") { client.receivingAudio && client.networkStatus.contains("5") }
        clientModel.shutdown()
        XCTAssertEqual(playbackActivities, 0)
        client.disable()
        try await until("disconnect") { server.connected == nil }
        server.disable(); server.setRole(.server, model: serverModel)
        client = LANAudio(displayName: "Legacy-client-\(key)", preferences: clientPrefs, pairing: clientKey,
                          negotiateCapabilities: false, playbackActivity: legacyActivity)
        client.setRole(.client, model: clientModel)
        try await until("legacy reconnect") { client.index(serverKey.id) != nil }
        client.play([song], starting: song, from: serverKey.id)
        try await until("legacy fixed-quality playback") { client.receivingAudio && client.position > 0.1 }
        XCTAssertEqual(client.networkStatus, L10n.text("lan.adaptive.legacy"))
        XCTAssertTrue(clientModel.signal.contains("LAN · PCM ·"))
        XCTAssertEqual(playbackActivities, 1); XCTAssertEqual(legacyActivities, 0)
        clientModel.toggle(); client.stopAudio()
        try await until("legacy request stopped") { server.title.isEmpty }
        XCTAssertEqual(playbackActivities, 0); XCTAssertEqual(legacyActivities, 0)
        server.push(try XCTUnwrap(serverModel.tracks.first))
        try await until("unmanaged legacy push") { client.receivingAudio && client.position > 0.1 }
        XCTAssertFalse(clientModel.playing)
        XCTAssertEqual(playbackActivities, 0); XCTAssertEqual(legacyActivities, 1)
        client.disable()
        XCTAssertEqual(legacyActivities, 0)
    }

    func testRememberedIdentityCannotBeReplacedByNameOrReplayedProof() throws {
        let a = LANPairing(key: .init()), b = LANPairing(key: .init()), other = LANPairing(key: .init())
        let x = Data(repeating: 1, count: 32), y = Data(repeating: 2, count: 32)
        let channel = try a.channel(peerID: b.id, localNonce: x, remoteNonce: y)
        let payload = Data("proof".utf8)
        let sealed = try b.channel(peerID: a.id, localNonce: y, remoteNonce: x).seal(payload)
        XCTAssertEqual(try channel.open(sealed), payload)
        XCTAssertThrowsError(try channel.open(other.channel(peerID: a.id, localNonce: y, remoteNonce: x).seal(payload)))
        XCTAssertThrowsError(try a.channel(peerID: b.id, localNonce: Data(repeating: 3, count: 32), remoteNonce: y).open(sealed))
    }

    private final class LANTestDeliveryLimit: @unchecked Sendable {
        private let lock = NSLock()
        private var bytesPerSecond: Double
        init(bytesPerSecond: Double) { self.bytesPerSecond = bytesPerSecond }
        func set(bytesPerSecond: Double) { lock.withLock { self.bytesPerSecond = bytesPerSecond } }
        func delay(_ bytes: Int) {
            let delay = lock.withLock { Double(bytes) / bytesPerSecond }
            Thread.sleep(forTimeInterval: delay)
        }
    }
}
