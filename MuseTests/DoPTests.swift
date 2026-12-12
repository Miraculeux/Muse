import XCTest
import CoreAudio
import CryptoKit
@testable import Muse

final class DoPTests: XCTestCase {
    private let le24 = DoPLayout(bytes:3,high:false,bigEndian:false)
    private func tag(_ s: String) -> Data { Data(s.utf8) }
    private func num(_ v: Int, _ n: Int, le: Bool = false) -> Data {
        Data((0..<n).map { UInt8(truncatingIfNeeded:v >> (8*(le ? $0 : n-1-$0))) })
    }
    private func chunk(_ id: String, _ d: Data) -> Data {
        tag(id) + num(d.count,8) + d + Data(repeating:0,count:d.count%2)
    }
    private func dff(rate: Int = 2822400, codec: String = "DSD ", payload: Data = Data([0x12,0x56,0x34,0x78,0xaa,0xcc,0xbb,0xdd])) -> Data {
        let fs = chunk("FS  ",num(rate,4)), channels = chunk("CHNL",num(2,2)+tag("SLFTSRGT"))
        let props = chunk("PROP",tag("SND ")+fs+channels+chunk("CMPR",tag(codec)+Data([0])))
        return chunk("FRM8",tag("DSD ")+props+chunk("DSD ",payload))
    }
    private func dsf(samples: Int, bitOrder: Int = 1, bytes: Data) -> Data {
        let fields = [1,0,2,2,2822400,bitOrder].reduce(into:Data()) { $0 += num($1,4,le:true) }
        let fmt = tag("fmt ")+num(52,8,le:true)+fields+num(samples,8,le:true)+num(4096,4,le:true)+num(0,4)
        let data = tag("data")+num(bytes.count+12,8,le:true)+bytes
        return tag("DSD ")+num(28,8,le:true)+num(92+bytes.count,8,le:true)+num(0,8)+fmt+data
    }
    private func withFile(_ d: Data, _ body: (URL) throws -> Void) throws {
        let url = URL(fileURLWithPath:#filePath).deletingLastPathComponent().appendingPathComponent(".dop-\(UUID().uuidString)")
        try d.write(to:url)
        defer { try? FileManager.default.removeItem(at:url) }
        try body(url)
    }
    func testDFFGoldenWordsAndMarkerPhase() throws {
        let vectors: [(DoPLayout,[UInt8])] = [
            (le24,[0x34,0x12,5,0x78,0x56,5,0xbb,0xaa,250,0xdd,0xcc,250]),
            (.init(bytes:3,high:false,bigEndian:true),[5,0x12,0x34,5,0x56,0x78,250,0xaa,0xbb,250,0xcc,0xdd]),
            (.init(bytes:4,high:true,bigEndian:false),[0,0x34,0x12,5,0,0x78,0x56,5,0,0xbb,0xaa,250,0,0xdd,0xcc,250]),
            (.init(bytes:4,high:true,bigEndian:true),[5,0x12,0x34,0,5,0x56,0x78,0,250,0xaa,0xbb,0,250,0xcc,0xdd,0]),
            (.init(bytes:4,high:false,bigEndian:false),[0x34,0x12,5,0,0x78,0x56,5,0,0xbb,0xaa,250,0,0xdd,0xcc,250,0])
        ]
        try withFile(dff()) { url in
            let s = try DSDSource(url:url)
            for (layout,golden) in vectors {
                let first = try s.packet(frame:0,origin:0,limit:1,layout:layout)
                let second = try s.packet(frame:1,origin:0,limit:1,layout:layout)
                XCTAssertEqual(first+second, Data(golden))
            }

            XCTAssertEqual(try s.seekFrame(1/s.carrier),1)
            XCTAssertEqual(try s.packet(frame:1,origin:1,limit:8,layout:le24),Data([0xbb,0xaa,5,0xdd,0xcc,5]))
            XCTAssertEqual(try s.seekFrame(1000),2)
            XCTAssertThrowsError(try s.seekFrame(.nan))
        }
    }
    func testNetworkDSDRoundTripAcrossPacketBoundary() throws {
        var payload = Data(repeating: 0x69, count: 8192*4)
        payload.append(contentsOf: [0x12,0x56,0x34,0x78])
        try withFile(dff(payload: payload)) { url in
            let sender = try LANDSDReader(url)
            let receiver = try NetworkDSDSource(rate: sender.source.sampleRate, frames: sender.source.frames)
            XCTAssertThrowsError(try receiver.append(Data(repeating: 0, count: 4), at: 1))
            for expected in [0,8192] {
                let wire = try PropertyListEncoder().encode(sender.next())
                guard case let .dsd(id, frame, bytes) = try PropertyListDecoder().decode(LANMessage.self, from: wire) else {
                    return XCTFail("Expected raw DSD")
                }
                XCTAssertEqual(id, sender.id); XCTAssertEqual(frame, UInt64(expected))
                try receiver.append(bytes, at: frame)
                XCTAssertThrowsError(try receiver.append(bytes, at: frame))
            }
            XCTAssertTrue(receiver.complete)
            _ = try receiver.packet(frame: 0, origin: 0, limit: 8191, layout: le24)
            XCTAssertEqual(try receiver.packet(frame: 8191, origin: 0, limit: 2, layout: le24),
                           Data([0x69,0x69,250,0x69,0x69,250]))
            XCTAssertEqual(try receiver.packet(frame: 8192, origin: 0, limit: 1, layout: le24),
                           Data([0x34,0x12,5,0x78,0x56,5]))
            guard case .end(sender.id) = try sender.next() else { return XCTFail("Expected end") }
        }
    }

    @MainActor func testPairedTCPDeliversNativeDSD128ThroughPartialTail() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MUSE_LAN_INTEGRATION"] == "1")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).dff")
        try dff(rate: 44100*128, payload: Data(repeating: 0x69, count: 8191*4)).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let nextURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).dff")
        try dff(rate: 44100*128, payload: Data([1,2,3,4,0x12,0x56,0x34,0x78])).write(to: nextURL)
        defer { try? FileManager.default.removeItem(at: nextURL) }
        let reader = try LANDSDReader(url)
        let nextTrack = Song(url: nextURL, title: "II", artist: "", album: "", albumArtist: "", disc: 1, number: 2,
                             duration: 0, rate: 44100*128, channels: 2, cover: nil, sacd: nil)
        try await reader.prepare([nextTrack])
        XCTAssertEqual(reader.album.trackFrames, [8191, 2])
        let source = try NetworkDSDSource(rate: reader.source.sampleRate, frames: reader.album.frames)
        let a = LANPairing(key: .init()), b = LANPairing(key: .init())
        let x = Data(repeating: 1, count: 32), y = Data(repeating: 2, count: 32)
        let end = expectation(description: "Authenticated DSD EOF")
        let fail: (Error) -> Void = { error in XCTFail(error.localizedDescription); end.fulfill() }
        let sender = LANAudioTCP(id: reader.id, payload: .dsd,
                                 channel: try a.channel(peerID: b.id, localNonce: x, remoteNonce: y), failure: fail)
        let receiver = LANAudioTCP(id: reader.id, payload: .dsd,
                                   channel: try b.channel(peerID: a.id, localNonce: y, remoteNonce: x), failure: fail)
        defer { sender.stop(); receiver.stop() }
        func sendNext() {
            do {
                let message = try reader.next()
                try sender.send(message) { if case .dsd = message { sendNext() } }
            } catch { fail(error) }
        }
        try sender.listen { endpoint in
            do {
                try receiver.connect(to: endpoint) {
                    receiver.receive { message, next in
                        switch message {
                        case .dsd(_, let frame, let bytes): try source.append(bytes, at: frame)
                        case .end: end.fulfill()
                        default: XCTFail("Expected native DSD")
                        }
                        next()
                    }
                    sendNext()
                }
            } catch { fail(error) }
        }
        await fulfillment(of: [end], timeout: 20)
        XCTAssertTrue(source.complete)
        let full = try source.packet(frame: 0, origin: 0, limit: 8192, layout: le24)
        let tail = try source.packet(frame: 8192, origin: 0, limit: 1, layout: le24)
        let expected = try reader.source.packet(frame: 0, origin: 0, limit: 8191, layout: le24)
        XCTAssertEqual(full, expected + Data([3,1,250,4,2,250]))
        XCTAssertEqual(tail, Data([0x34,0x12,5,0x78,0x56,5]))
    }

    func testAlbumDoPRendersAcrossOddBoundaryInOneCallbackWithoutSilenceOrPhaseReset() throws {
        try withFile(dff()) { firstURL in
            try withFile(dff(payload: Data([1,2,3,4,5,6,7,8]))) { nextURL in
                let album = try DSDAlbumSource(first: DSDSource(url: firstURL), start: 1)
                XCTAssertTrue(try album.append(DSDSource(url: nextURL)))
                XCTAssertEqual(album.trackFrames, [1,2])
                try withFile(dff(rate: 5644800)) { url in XCTAssertFalse(try album.append(DSDSource(url: url))) }
                let fifo = LocalAudioReadAhead(source: album, from: 0, origin: 0, layout: le24)
                defer { fifo.stop() }
                let deadline = Date().addingTimeInterval(2)
                while fifo.buffered < 3 && Date() < deadline { Thread.sleep(forTimeInterval: 0.001) }
                XCTAssertEqual(fifo.buffered, 3)
                let ring = DoPBuffer(layout: le24, total: album.frames, capacity: 3)
                while ring.produced < 3 {
                    let packet = try fifo.packet(frame: UInt64(ring.produced), origin: 0, limit: 3, layout: le24)
                    guard !packet.isEmpty else { return XCTFail("Missing album frames") }
                    ring.append(packet)
                }
                var output = [UInt8](repeating: 0, count: 18)
                output.withUnsafeMutableBytes { raw in
                    var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: 18, mData: raw.baseAddress))
                    ring.render(&list)
                }
                XCTAssertEqual(output, [0xbb,0xaa,5,0xdd,0xcc,5,3,1,250,4,2,250,7,5,5,8,6,5])
                XCTAssertEqual(ring.fault, 0)
            }
        }
        try withFile(dff(payload: Data([1,2]))) { url in
            let partial = try DSDSource(url: url)
            XCTAssertFalse(DSDAlbumSource(first: partial, start: 0).append(partial))
        }
    }

    func testLocalReadAheadBoundsRefillsAndPreservesDoPPhaseAfterSeek() throws {
        let capacity = 176400 * 5, origin: UInt64 = 7, start = origin + 44101
        let total = Int(start) + capacity + 17
        var payload = Data(repeating: 0x69, count: total*4)
        payload.replaceSubrange(Int(start)*4..<Int(start)*4+4, with: [1,2,3,4])
        payload.replaceSubrange(payload.count-4..<payload.count, with: [5,6,7,8])
        try withFile(dff(payload: payload)) { url in
            let cache = LocalAudioReadAhead(source: try DSDSource(url: url), from: start, origin: origin, layout: le24)
            defer { cache.stop() }
            func waitForWindow() {
                let end = Date().addingTimeInterval(5)
                while cache.buffered < capacity && Date() < end { Thread.sleep(forTimeInterval: 0.005) }
                XCTAssertEqual(cache.buffered, capacity)
            }
            waitForWindow()
            let first = try cache.packet(frame: start, origin: origin, limit: 17, layout: le24)
            XCTAssertEqual(first.prefix(6), Data([3,1,250,4,2,250]))
            waitForWindow()
            var frame = start + 17, last = Data()
            while frame < UInt64(total) {
                last = try cache.packet(frame: frame, origin: origin, limit: 8192, layout: le24)
                guard !last.isEmpty else { return XCTFail("Missing buffered tail") }
                frame += UInt64(last.count/6)
            }
            XCTAssertEqual(frame, UInt64(total))
            XCTAssertEqual(last.suffix(6), Data([7,5,250,8,6,250]))
            XCTAssertEqual(cache.buffered, 0)
        }
    }

    func testFLACPreservesLowBitsAndSignedExtremesThroughRender() throws {
        let fixture = try XCTUnwrap(Data(base64Encoded: "ZkxhQ4AAACISABIAAAAAAG5aCsRDcAAAAAMAAAAAAAAAAAAAAAAAAAAA//hprAAC8AIAgID///8AAAACAIGDP///wAAAQDUR"))
        try withFile(fixture) { url in
            let source = try IntegerPCMSource(url: url)
            XCTAssertEqual(source.carrier, 44100)
            XCTAssertEqual(source.frames, 3)
            let packet = try source.packet(frame: 0, origin: 0, limit: 3, layout: le24)
            let expected: [UInt8] = [3,2,1,253,254,255,255,255,127,0,0,128,1,0,0,255,255,255]
            XCTAssertEqual(packet, Data(expected))
            let ring = DoPBuffer(layout: le24, total: 3, capacity: 4, dsd: false)
            ring.append(packet)
            var output = [UInt8](repeating: 0xff, count: 24)
            output.withUnsafeMutableBytes { raw in
                var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: 24, mData: raw.baseAddress))
                ring.render(&list)
            }
            XCTAssertEqual(output, expected + Array(repeating: 0, count: 6))
            let high32 = DoPLayout(bytes: 4, high: true, bigEndian: false)
            XCTAssertEqual(try source.packet(frame: 1, origin: 1, limit: 1, layout: high32),
                           Data([0,255,255,127,0,0,0,128]))
            let cache = LocalAudioReadAhead(source: source, from: 1, origin: 1, layout: le24)
            defer { cache.stop() }
            let deadline = Date().addingTimeInterval(2)
            while cache.buffered < 2 && Date() < deadline { Thread.sleep(forTimeInterval: 0.005) }
            XCTAssertEqual(cache.buffered, 2)
            XCTAssertEqual(try cache.packet(frame: 1, origin: 1, limit: 8, layout: le24), Data(expected.dropFirst(6)))
        }
    }

    func testFLACShortNativeReadRecoversFinalBlockButRejectsTruncation() throws {
        let fixture = try XCTUnwrap(Data(base64Encoded: "ZkxhQ4AAACIQABAAAAAQAAASC7gDcAAAEhObHtWXbJ3BtPPJ1q0NQR/+//jKHAArAYkaKwDcupnqqv/4ehwBAhLHAYkaKwDcuplW/Q=="))
        // Two constant channels, 4096 + 531 frames. A trailing non-audio byte
        // makes AVAudioFile omit the final block on affected macOS versions.
        try withFile(fixture + Data([0x42])) { url in
            let source = try IntegerPCMSource(url: url)
            // Replace the library entry while this session retains the old recording.
            try Data(fixture.prefix(58)).write(to: url, options: .atomic)
            let layout = DoPLayout(bytes: 4, high: true, bigEndian: false)
            let sample = Data([0,0x56,0x34,0x12,0,0x99,0xba,0xdc])
            var actual = Data()
            while actual.count < 4627 * 8 {
                let part = try source.packet(frame: UInt64(actual.count/8), origin: 0, limit: 4500, layout: layout)
                guard !part.isEmpty else { return XCTFail("Missing FLAC tail") }
                actual += part
            }
            XCTAssertEqual(actual, (0..<4627).reduce(into: Data()) { data, _ in data += sample })
            XCTAssertEqual(try source.packet(frame: 4626, origin: 4626, limit: 10, layout: le24),
                           Data([0x56,0x34,0x12,0x99,0xba,0xdc]))
        }
        try withFile(Data(fixture.prefix(58))) { url in
            XCTAssertThrowsError(try IntegerPCMSource(url: url).packet(frame: 4096, origin: 4096, limit: 531, layout: le24))
        }
    }

    func testStrict24BitFLACMatchesStreamInfoDigest() throws {
        guard let path = ProcessInfo.processInfo.environment["MUSE_TEST_24BIT_FLAC"] else {
            throw XCTSkip("Set MUSE_TEST_24BIT_FLAC to a stereo 24-bit FLAC with a STREAMINFO MD5.")
        }
        let url = URL(fileURLWithPath: path)
        let file = try FlacFile.read(url, summaryOnly: true)
        let source = try IntegerPCMSource(url: url)
        var digest = Insecure.MD5(), frame: UInt64 = 0
        while frame < source.frames {
            let packet = try source.packet(frame: frame, origin: 0, limit: 8192, layout: le24)
            guard !packet.isEmpty else { return XCTFail("Missing audio at \(frame)") }
            digest.update(data: packet)
            frame += UInt64(packet.count / 6)
        }
        XCTAssertEqual(frame, source.frames)
        XCTAssertEqual(Data(digest.finalize()), file.blocks.first?.data.suffix(16))
    }

    func testSlowIntegerReadDoesNotBlockConsumptionOrStop() throws {
        final class SlowSource: IntegerStreamSource {
            let carrier = 44100.0
            let frames: UInt64 = 2
            var duration: Double { Double(frames)/carrier }
            let reading = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
            func seekFrame(_ seconds: Double) throws -> UInt64 { 0 }
            func packet(frame: UInt64, origin: UInt64, limit: Int, layout: DoPLayout) throws -> Data {
                if frame == 1 { reading.signal(); release.wait() }
                return Data(repeating: UInt8(frame + 1), count: layout.bytes * 2)
            }
        }
        let source = SlowSource()
        let cache = LocalAudioReadAhead(source: source, from: 0, origin: 0, layout: le24)
        defer { source.release.signal(); cache.stop() }
        XCTAssertEqual(source.reading.wait(timeout: .now() + 2), .success)
        let start = ContinuousClock.now
        XCTAssertEqual(try cache.packet(frame: 0, origin: 0, limit: 2, layout: le24), Data(repeating: 1, count: 6))
        XCTAssertTrue(try cache.packet(frame: 1, origin: 0, limit: 2, layout: le24).isEmpty)
        cache.stop()
        XCTAssertLessThan(start.duration(to: .now), .milliseconds(100))
    }

    func testDSFBlockBoundaryBitOrderAndTail() throws {
        var b = Data(repeating:0,count:16384)
        b[4094] = 0x01; b[4095] = 0x02; b[8190] = 0x04; b[8191] = 0x08
        b[8192] = 0x01; b[12288] = 0x03
        try withFile(dsf(samples:32768+3,bytes:b)) { url in
            let s = try DSDSource(url:url)
            XCTAssertEqual(s.frames,2049)
            XCTAssertEqual(try s.packet(frame:2047,origin:2047,limit:128,layout:le24),Data([64,128,5,16,32,5]))
            XCTAssertEqual(try s.packet(frame:2048,origin:2047,limit:128,layout:le24),Data([0x69,0x89,250,0x69,0xc9,250]))
        }
        try withFile(dsf(samples:16,bitOrder:8,bytes:b.prefix(8192))) { url in
            XCTAssertEqual(try DSDSource(url:url).frames,1)
        }
    }
    func testCompressedAndTruncatedFilesFailClosed() throws {
        for d in [dff(codec:"DST "), dff(rate:48000), chunk("FRM8",tag("DSD ")+chunk("DST ",Data()))] {
            try withFile(d) { url in
                XCTAssertThrowsError(try DSDSource(url:url)) { error in
                    guard case DoPError.unsupported = error else { return XCTFail("\(error)") }
                }
            }
        }
        try withFile(dff().dropLast()) { url in XCTAssertThrowsError(try DSDSource(url:url)) }
    }
    func testAuthorizationIsExplicitAndBounded() throws {
        let device = MuseDevice(id:0,uid:"synthetic",name:"test",detail:"",rates:[176400,1411200])
        for bad in [0,-1,1,1024,65] { XCTAssertThrowsError(try AudioOutputs.authorize(device,rate:176400,confirmed:bad)) }
        XCTAssertThrowsError(try AudioOutputs.authorize(device,rate:352800,confirmed:512))
        XCTAssertThrowsError(try AudioOutputs.authorize(device,rate:1411200,confirmed:256))
        XCTAssertNoThrow(try AudioOutputs.authorize(device,rate:1411200,confirmed:512))
        for mult in [64,128,256,512] {
            try withFile(dff(rate:44100*mult)) { url in XCTAssertEqual(try DSDSource(url:url).carrier,Double(mult*44100)/16) }
        }
    }
    func testIntegerNegotiationPrefersSharedExactFormatWithoutReconfiguringWorkingPairs() {
        var physical = AudioStreamBasicDescription()
        physical.mFormatID = kAudioFormatLinearPCM
        physical.mSampleRate = 48000
        physical.mChannelsPerFrame = 2
        physical.mBitsPerChannel = 32
        physical.mBytesPerFrame = 8; physical.mBytesPerPacket = 8; physical.mFramesPerPacket = 1
        physical.mFormatFlags = kAudioFormatFlagIsPacked | kAudioFormatFlagIsSignedInteger
        var exclusive = physical
        exclusive.mFormatFlags |= kAudioFormatFlagIsNonMixable
        var float = physical
        float.mFormatFlags = kAudioFormatFlagIsPacked | kAudioFormatFlagIsFloat
        func select(_ virtual: AudioStreamBasicDescription) -> UInt32? {
            IntegerStreamFormat.select(physical: physical, virtual: virtual, candidates: [physical, exclusive],
                                       virtuals: [exclusive])?.mFormatFlags
        }
        XCTAssertEqual(select(float), exclusive.mFormatFlags)
        XCTAssertEqual(select(exclusive), physical.mFormatFlags)
    }

    func testInt32Eligibility() {
        let flags = kAudioFormatFlagIsPacked | kAudioFormatFlagIsSignedInteger
        var f = AudioStreamBasicDescription(mSampleRate:176400,mFormatID:kAudioFormatLinearPCM,mFormatFlags:flags,
                mBytesPerPacket:8,mFramesPerPacket:1,mBytesPerFrame:8,mChannelsPerFrame:2,mBitsPerChannel:32,mReserved:0)
        XCTAssertEqual(HAL.layout(f),DoPLayout(bytes:4,high:true,bigEndian:false))
        f.mFormatFlags |= kAudioFormatFlagIsBigEndian
        XCTAssertEqual(HAL.layout(f),DoPLayout(bytes:4,high:true,bigEndian:true))
        for bad in [kAudioFormatFlagIsFloat,kAudioFormatFlagIsNonInterleaved,kLinearPCMFormatFlagsSampleFractionMask] {
            f.mFormatFlags = flags | bad; XCTAssertNil(HAL.layout(f))
        }
        f.mFormatFlags = flags; f.mChannelsPerFrame = 1; XCTAssertNil(HAL.layout(f))
    }
    @MainActor func testSessionLifecycleAtEOFWithoutHAL() async throws {
        let device = MuseDevice(id:0,uid:"synthetic",name:"test",detail:"",rates:[176400])
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).dff")
        try dff().write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            _ = try await ExclusiveIntegerSession(url:url,device:device,confirmedMultiplier:0,start:0)
            XCTFail("Unconfirmed DoP must be rejected")
        } catch is DoPError {}
        let session = try await ExclusiveIntegerSession(url:url,device:device,confirmedMultiplier:64,start:100)
        try await session.start() // clamped to EOF: must not enumerate or touch any device
        XCTAssertTrue(session.finished); XCTAssertNil(session.failure)
        XCTAssertEqual(session.position,2/176400.0)
        session.stop(); session.stop()
        do { try await session.start(); XCTFail("Stopped sessions cannot restart") }
        catch is CancellationError {}
        let resumed = try await ExclusiveIntegerSession(url:url,device:device,confirmedMultiplier:64,start:1/176400.0)
        XCTAssertEqual(resumed.position,1/176400.0)
        resumed.stop()
        do { try await resumed.start(); XCTFail("Stopping before start must prevent device access") }
        catch is CancellationError {}
        await ExclusiveAudioControl.drain()
    }

    @MainActor func testQueuedStartStopAndDeinitDoNotBlockMainActor() async throws {
        let device = MuseDevice(id:0,uid:"synthetic",name:"test",detail:"",rates:[176400])
        let source = try NetworkDSDSource(rate: 2822400, frames: 1)
        let session = try ExclusiveIntegerSession(networkDSD: source, device: device, confirmedMultiplier: 64)
        var abandoned: ExclusiveIntegerSession? = try ExclusiveIntegerSession(networkDSD: source, device: device, confirmedMultiplier: 64)
        let wasReleased = { [weak abandoned] in abandoned == nil }
        let gate = DispatchSemaphore(value: 0)
        let entered = expectation(description: "Previous DAC restoration is pending")
        ExclusiveAudioControl.queue.async {
            entered.fulfill()
            XCTAssertEqual(gate.wait(timeout: .now() + 3), .success)
        }
        defer { gate.signal() }
        await fulfillment(of: [entered], timeout: 1)
        let pending = Task { try await session.start() }
        let tick = Date()
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertLessThan(Date().timeIntervalSince(tick), 0.2)
        pending.cancel()
        let stopping = Date()
        session.stop()
        abandoned = nil
        XCTAssertTrue(wasReleased())
        XCTAssertLessThan(Date().timeIntervalSince(stopping), 0.1)

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).dff")
        try dff().write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let replacement = try await ExclusiveIntegerSession(url:url,device:device,confirmedMultiplier:64,start:100)
        var started = false, drained = false
        let next = Task { try await replacement.start(); started = true }
        let cleanup = Task { await ExclusiveAudioControl.drain(); drained = true }
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertFalse(started)
        XCTAssertFalse(drained)
        gate.signal()
        do { try await pending.value; XCTFail("Cancelled startup must not reach HAL") }
        catch is CancellationError {}
        try await next.value
        await cleanup.value
        XCTAssertTrue(started); XCTAssertTrue(drained)
        XCTAssertNil(session.failure)
        replacement.stop()
        await ExclusiveAudioControl.drain()
    }

    @MainActor func testSlowSourcePreparationIsCancellableAndOffMain() async throws {
        let entered = expectation(description: "Opening source off main")
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let pending = Task {
            try await ExclusiveAudioControl.prepare {
                XCTAssertFalse(Thread.isMainThread)
                entered.fulfill()
                XCTAssertEqual(gate.wait(timeout: .now() + 3), .success)
                return 42
            }
        }
        await fulfillment(of: [entered], timeout: 1)
        let tick = Date()
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertLessThan(Date().timeIntervalSince(tick), 0.2)
        pending.cancel()
        gate.signal()
        do { _ = try await pending.value; XCTFail("A cancelled source must not be published") }
        catch is CancellationError {}
    }
    private func render(_ ring: DoPBuffer, frames: Int) -> Data {
        var d = Data(repeating:0xef,count:6*frames)
        d.withUnsafeMutableBytes { p in
            var list = AudioBufferList(mNumberBuffers:1,mBuffers:AudioBuffer(mNumberChannels:2,mDataByteSize:UInt32(p.count),mData:p.baseAddress))
            ring.render(&list)
        }
        return d
    }
    @MainActor func testLatchedDSDUnderrunAdaptsAfterLateRefill() throws {
        let source = try NetworkDSDSource(rate: 2822400, frames: 65536)
        let ring = DoPBuffer(layout: le24, total: source.frames, capacity: 8192)
        _ = render(ring, frames: 128)
        XCTAssertEqual(ring.fault, 2)
        try source.append(Data(repeating: 0x69, count: 8192 * 4), at: 0)
        ring.invalidate(4)
        XCTAssertGreaterThan(source.buffered, 0)
        XCTAssertEqual(ring.fault, 2)
        let capabilities = LANCapabilities.mac(dopRates: [2822400], adaptive: true, allowDSDConversion: true)
        var controller = LANAdaptivePlayback(songID: "dsd",
            choices: try capabilities.profiles(rate: 2822400, channels: 2, dsd: true, flac: false, peer: capabilities))
        var action: LANAdaptivePlayback.Action?
        let handled = try LANAudio.handleDSDFailure(failure: "underrun", networkUnderrun: ring.fault == 2) {
            action = controller.update(.init(bandwidth: 300000, mediaBitRate: 5644800,
                bufferedSeconds: Double(source.buffered) / source.carrier, underruns: 1),
                now: 1, maximumBuffer: 15, urgent: true)
            return action != nil
        }
        XCTAssertTrue(handled)
        XCTAssertEqual(action, .profile(.init(encoding: .aac, rate: 48000, channels: 2, bitRate: 192000)))
    }

    @MainActor func testDSDUnderrunPublishedBetweenStatusReadsStillAdapts() throws {
        let ring = DoPBuffer(layout: le24, total: 65536, capacity: 8192)
        func publishFailure() -> String {
            _ = render(ring, frames: 128)
            return "underrun"
        }
        XCTAssertTrue(try LANAudio.handleDSDFailure(failure: publishFailure(), networkUnderrun: ring.fault == 2) {
            true
        })
    }

    @MainActor func testDSDFailuresRemainVisibleWhenRecoveryIsUnavailable() {
        for (underrun, canAdapt) in [(true, false), (false, true)] {
            var attempted = false
            XCTAssertThrowsError(try LANAudio.handleDSDFailure(failure: "output failed", networkUnderrun: underrun) {
                attempted = true
                return canAdapt
            }) { XCTAssertEqual($0.localizedDescription, "output failed") }
            XCTAssertEqual(attempted, underrun)
        }
        XCTAssertFalse(try LANAudio.handleDSDFailure(failure: nil, networkUnderrun: false) {
            XCTFail("Healthy playback must not enter recovery")
            return true
        })
    }

    func testRingWrapDrainUnderrunAndInvalidation() {
        let ring = DoPBuffer(layout:le24,total:4,capacity:3)
        ring.append(Data(0..<18))
        XCTAssertEqual(render(ring,frames:2),Data(0..<12))
        ring.append(Data(18..<24))
        XCTAssertEqual(render(ring,frames:3),Data(12..<24)+Data([0x69,0x69,5,0x69,0x69,5]))
        XCTAssertFalse(ring.drained)
        XCTAssertEqual(render(ring,frames:1),Data([0x69,0x69,250,0x69,0x69,250]))
        XCTAssertTrue(ring.drained)
        for reason: Int64 in [2,3] {
            let r = DoPBuffer(layout:le24,total:10,capacity:3)
            if reason == 3 { r.invalidate(3) }
            XCTAssertEqual(render(r,frames:2),Data(repeating:0,count:12))
            XCTAssertEqual(r.fault,reason); XCTAssertEqual(r.consumed,0)
        }
    }
}
