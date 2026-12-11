import XCTest
import Darwin
import AppKit
@testable import Muse

final class UPnPTests: XCTestCase {
    private func song(_ url: URL, title: String = "Track & <one>", duration: Double = 8, number: Int = 1) -> Song {
        Song(url: url, title: title, artist: "Artist", album: "Album", albumArtist: "Artist",
             disc: 1, number: number, duration: duration, rate: 44100, channels: 2, cover: nil, sacd: nil)
    }
    private func listen(_ handler: @escaping UPnPHTTP.Handler) async throws -> (UPnPHTTP, UInt16) {
        let http = UPnPHTTP()
        let (stream, continuation) = AsyncThrowingStream<UInt16, Error>.makeStream()
        do {
            try http.start(handler: handler, ready: {
                continuation.yield($0); continuation.finish()
            }, failure: { continuation.finish(throwing: $0) })
            var iterator = stream.makeAsyncIterator()
            guard let port = try await iterator.next() else { throw URLError(.cannotConnectToHost) }
            return (http, port)
        } catch { http.stop(); throw error }
    }
    private func request(_ path: String, headers: [String: String] = [:], method: String = "GET", body: Data = Data()) -> UPnPRequest {
        UPnPRequest(method: method, path: path, headers: headers, body: body, peer: "127.0.0.1")
    }
    private func arguments(_ values: [(String, String)], action: String = "Browse") throws -> UPnPXML.Node {
        try UPnPXML.parse(Data(("<\(action)>" + values.map { "<\($0.0)>\(UPnP.escape($0.1))</\($0.0)>" }.joined() + "</\(action)>").utf8))
    }
    private func browse(_ id: String, start: Int = 0, count: Int = 10, flag: String = "BrowseDirectChildren",
                        filter: String = "*", sort: String = "") throws -> UPnPXML.Node {
        try arguments([("ObjectID", id), ("BrowseFlag", flag), ("Filter", filter), ("StartingIndex", "\(start)"),
                       ("RequestedCount", "\(count)"), ("SortCriteria", sort)])
    }

    func testCatalogPagingReferencesFilteringAndSearchGrammar() throws {
        let songs = (1...300).map { song(URL(fileURLWithPath: "/Music/\($0).flac"), title: String(format: "Track %03d", $0), number: $0) }
        let catalog = try UPnPCatalog(songs: songs), base = URL(string: "http://127.0.0.1:8000/")!
        let result = Dictionary(uniqueKeysWithValues: try catalog.browse(browse("tracks", start: 9, count: 3, sort: "+dc:title"), base: base, search: false))
        XCTAssertEqual(result["TotalMatches"], "300"); XCTAssertEqual(result["NumberReturned"], "3")
        let xml = try UPnPXML.parse(Data(try XCTUnwrap(result["Result"]).utf8))
        XCTAssertEqual(xml.children.map { $0.value("title") }, ["Track 010", "Track 011", "Track 012"])
        XCTAssertTrue(xml.children.allSatisfy { $0.child("res")?.attributes["protocolInfo"]?.contains("DLNA.ORG_OP=01") == true })
        let album = try XCTUnwrap(catalog.children["albums"]?.first)
        let reference = try XCTUnwrap(catalog.children[album]?.first)
        let metadata = Dictionary(uniqueKeysWithValues: try catalog.browse(browse(reference, flag: "BrowseMetadata", filter: ""),
                                                                          base: base, search: false))
        let item = try UPnPXML.parse(Data(try XCTUnwrap(metadata["Result"]).utf8)).children[0]
        XCTAssertEqual(item.attributes["refID"], UPnPCatalog.id(songs[0]))
        XCTAssertEqual(item.attributes["parentID"], album)
        XCTAssertEqual(item.value("title"), "Track 001")
        XCTAssertNil(item.child("res")); XCTAssertNil(item.child("artist"))
        let capped = Dictionary(uniqueKeysWithValues: try catalog.browse(browse("tracks", count: 0), base: base, search: false))
        XCTAssertEqual(capped["NumberReturned"], "256"); XCTAssertEqual(capped["TotalMatches"], "300")
        let criteria = #"upnp:class derivedfrom "object.item.audioItem" and (dc:title = "track 002" or dc:title = "Track 001")"#
        let search = try arguments([("ContainerID", "tracks"), ("SearchCriteria", criteria), ("Filter", "dc:title"),
                                   ("StartingIndex", "0"), ("RequestedCount", "10"), ("SortCriteria", "-dc:title")])
        let found = Dictionary(uniqueKeysWithValues: try catalog.browse(search, base: base, search: true))
        XCTAssertEqual(found["TotalMatches"], "2")
        XCTAssertTrue(try XCTUnwrap(found["Result"]).contains("Track 002"))
        XCTAssertThrowsError(try catalog.browse(browse("missing"), base: base, search: false))
        XCTAssertThrowsError(try catalog.browse(browse("tracks", start: -1), base: base, search: false))
        XCTAssertThrowsError(try catalog.browse(browse("tracks", start: 1, flag: "BrowseMetadata"), base: base, search: false))
        XCTAssertThrowsError(try catalog.browse(browse("tracks", sort: "+unknown"), base: base, search: false))
        let badSearch = try arguments([("ContainerID", "tracks"), ("SearchCriteria", #"dc:title contains "Track" garbage"#),
                                      ("StartingIndex", "0"), ("RequestedCount", "10")])
        XCTAssertThrowsError(try catalog.browse(badSearch, base: base, search: true))
    }

    func testXMLAndSSDPRejectUnsafeOrUnboundedInputs() throws {
        XCTAssertThrowsError(try UPnPXML.parse(Data("<!DOCTYPE x [<!ENTITY a SYSTEM 'file:///etc/passwd'>]><x>&a;</x>".utf8)))
        XCTAssertThrowsError(try UPnPXML.parse(Data((String(repeating: "<x>", count: 40) + String(repeating: "</x>", count: 40)).utf8)))
        XCTAssertEqual(try UPnPXML.parse(Data("<x>\(UPnP.escape("Music\u{0} & <title>"))</x>".utf8)).text, "Music & <title>")
        XCTAssertThrowsError(try UPnP.headers("GET / HTTP/1.1\r\nContent-Length: 0\r\ncontent-length: 5"))
        XCTAssertThrowsError(try UPnP.headers("GET / HTTP/1.1\r\nBad Name: value"))
        XCTAssertThrowsError(try UPnP.headers("GET / HTTP/1.1\r\nValid-Name: value\ninjected"))
        XCTAssertNil(UPnP.seconds("1e308:00:00"), "Finite components must not overflow the resulting duration")
        let packet = "HTTP/1.1 200 OK\r\nST: \(UPnP.renderer)\r\nUSN: uuid:test::\(UPnP.renderer)\r\nLOCATION: http://192.168.1.10/device.xml\r\nCACHE-CONTROL: max-age=3600\r\n\r\n"
        let (line, fields) = try UPnP.headers(packet)
        let advertisement = try XCTUnwrap(UPnPDiscovery.advertisement(line, fields: fields, peer: "192.168.1.10"))
        XCTAssertEqual(advertisement.id, "uuid:test"); XCTAssertEqual(advertisement.maxAge, 1800)
        XCTAssertThrowsError(try UPnPDiscovery.advertisement(line, fields: fields, peer: "192.168.1.11"))
        XCTAssertThrowsError(try UPnP.url("http://example.com/remote", relativeTo: advertisement.location, host: "192.168.1.10"))
        XCTAssertThrowsError(try UPnP.url("http://user:password@192.168.1.10/resource", host: "192.168.1.10"))
        let removed = try XCTUnwrap(UPnPDiscovery.advertisement("NOTIFY * HTTP/1.1",
            fields: ["usn": "uuid:test::upnp:rootdevice", "nts": "ssdp:byebye"], peer: "192.168.1.10"))
        XCTAssertTrue(removed.removed)
    }

    func testOriginalFileRangesAndRevocationOverRealHTTP() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".flac")
        let bytes = Data((0..<200000).map { UInt8($0 % 251) })
        try bytes.write(to: file); defer { try? FileManager.default.removeItem(at: file) }
        let song = song(file), server = UPnPServer(udn: "uuid:test", name: "Test")
        await server.update([song])
        let (http, port) = try await listen { await server.handle($0) }; defer { http.stop() }
        await server.setPort(port)
        let base = URL(string: "http://127.0.0.1:\(port)/")!
        let (url, _) = try await server.metadata(song, base: base, mime: "audio/flac")
        for (range, expected) in [(nil, bytes), ("bytes=13-65580", bytes.subdata(in: 13..<65581)),
                                   ("bytes=-17", bytes.suffix(17)), ("bytes=199990-", bytes.suffix(10))] as [(String?, Data)] {
            var request = URLRequest(url: url)
            request.setValue("1", forHTTPHeaderField: "getcontentFeatures.dlna.org")
            request.setValue("Streaming", forHTTPHeaderField: "transferMode.dlna.org")
            if let range { request.setValue(range, forHTTPHeaderField: "Range") }
            let (body, response) = try await UPnPClient.request(request)
            XCTAssertEqual(response.statusCode, range == nil ? 200 : 206)
            XCTAssertEqual(body, expected)
            XCTAssertEqual(response.value(forHTTPHeaderField: "Content-Length"), "\(expected.count)")
            XCTAssertEqual(response.value(forHTTPHeaderField: "Accept-Ranges"), "bytes")
            XCTAssertEqual(response.value(forHTTPHeaderField: "transferMode.dlna.org"), "Streaming")
            XCTAssertEqual(response.value(forHTTPHeaderField: "contentFeatures.dlna.org"), UPnP.features)
        }
        var timeRange = URLRequest(url: url)
        timeRange.setValue("npt=1-", forHTTPHeaderField: "TimeSeekRange.dlna.org")
        let unsupportedTimeRange = try await UPnPClient.request(timeRange)
        XCTAssertEqual(unsupportedTimeRange.1.statusCode, 406)
        for range in ["bytes=200000-", "bytes=15-12", "bytes=-0", "bytes=abc"] {
            var request = URLRequest(url: url); request.setValue(range, forHTTPHeaderField: "Range")
            let (body, response) = try await UPnPClient.request(request)
            XCTAssertEqual(response.statusCode, 416); XCTAssertTrue(body.isEmpty)
            XCTAssertEqual(response.value(forHTTPHeaderField: "Content-Range"), "bytes */200000")
        }
        var caseInsensitiveRange = URLRequest(url: url)
        caseInsensitiveRange.setValue("Bytes=3-5", forHTTPHeaderField: "Range")
        let partial = try await UPnPClient.request(caseInsensitiveRange)
        XCTAssertEqual(partial.1.statusCode, 206)
        XCTAssertEqual(partial.0, bytes.subdata(in: 3..<6))
        var head = URLRequest(url: url); head.httpMethod = "HEAD"
        let (empty, headers) = try await UPnPClient.request(head)
        XCTAssertTrue(empty.isEmpty); XCTAssertEqual(headers.value(forHTTPHeaderField: "Content-Length"), "200000")
        head.setValue("bytes=0-1", forHTTPHeaderField: "Range")
        let rangedHead = try await UPnPClient.request(head)
        XCTAssertEqual(rangedHead.1.statusCode, 200)
        XCTAssertEqual(rangedHead.1.value(forHTTPHeaderField: "Content-Length"), "200000")
        XCTAssertNil(rangedHead.1.value(forHTTPHeaderField: "Content-Range"))
        XCTAssertTrue(rangedHead.0.isEmpty)
        var conditional = URLRequest(url: url)
        conditional.setValue("bytes=0-1", forHTTPHeaderField: "Range")
        conditional.setValue("\"old-file\"", forHTTPHeaderField: "If-Range")
        let changed = try await UPnPClient.request(conditional)
        XCTAssertEqual(changed.1.statusCode, 200); XCTAssertEqual(changed.0, bytes)
        conditional.setValue(headers.value(forHTTPHeaderField: "ETag"), forHTTPHeaderField: "If-Range")
        let unchanged = try await UPnPClient.request(conditional)
        XCTAssertEqual(unchanged.1.statusCode, 206); XCTAssertEqual(unchanged.0, bytes.prefix(2))
        conditional.setValue(try XCTUnwrap(headers.value(forHTTPHeaderField: "Last-Modified")), forHTTPHeaderField: "If-Range")
        let matchingDate = try await UPnPClient.request(conditional)
        XCTAssertEqual(matchingDate.1.statusCode, 206); XCTAssertEqual(matchingDate.0, bytes.prefix(2))
        conditional.setValue(UPnP.httpDate(Date().addingTimeInterval(86400)), forHTTPHeaderField: "If-Range")
        let differentDate = try await UPnPClient.request(conditional)
        XCTAssertEqual(differentDate.1.statusCode, 200, "If-Range dates require an exact validator match")
        XCTAssertEqual(differentDate.0, bytes)
        var cached = URLRequest(url: url)
        let etag = try XCTUnwrap(headers.value(forHTTPHeaderField: "ETag"))
        for validator in ["W/\(etag)", "\"other,version\", W/\(etag)"] {
            cached.setValue(validator, forHTTPHeaderField: "If-None-Match")
            let notModified = try await UPnPClient.request(cached)
            XCTAssertEqual(notModified.1.statusCode, 304)
            XCTAssertTrue(notModified.0.isEmpty)
        }
        let replacement = bytes + Data(repeating: 42, count: 17)
        try replacement.write(to: file, options: .atomic)
        cached.setValue("W/\(etag)", forHTTPHeaderField: "If-None-Match")
        let updated = try await UPnPClient.request(cached)
        XCTAssertEqual(updated.1.statusCode, 200)
        XCTAssertEqual(updated.0, replacement)
        XCTAssertNotEqual(updated.1.value(forHTTPHeaderField: "ETag"), etag)
        let description = try await UPnPClient.request(URLRequest(url: base.appendingPathComponent("upnp/device.xml")))
        XCTAssertEqual(try UPnPXML.parse(description.0).descendants("deviceType").first?.text, UPnP.server)
        for content in [true, false] {
            let scpd = try UPnPXML.parse(UPnPDescription.scpd(content: content))
            let states = Set(scpd.descendants("stateVariable").map { $0.value("name") })
            XCTAssertTrue(scpd.descendants("relatedStateVariable").allSatisfy { states.contains($0.text) })
        }
        let result = try await UPnPClient.action("Browse", service: UPnP.content,
            url: base.appendingPathComponent("upnp/content/control"),
            arguments: [("ObjectID", "tracks"), ("BrowseFlag", "BrowseDirectChildren"), ("Filter", "*"),
                        ("StartingIndex", "0"), ("RequestedCount", "5"), ("SortCriteria", "")])
        XCTAssertEqual(result.value("NumberReturned"), "1")
        XCTAssertEqual(try UPnPXML.parse(Data(result.value("Result").utf8)).children[0].value("title"), song.title)
        do {
            _ = try await UPnPClient.action("DeleteEverything", service: UPnP.content, url: base.appendingPathComponent("upnp/content/control"))
            XCTFail("Unknown action succeeded")
        } catch let fault as UPnP.Fault { XCTAssertEqual(fault.code, 401) }
        try FileManager.default.removeItem(at: file)
        let deleted = try await UPnPClient.request(URLRequest(url: url))
        XCTAssertEqual(deleted.1.statusCode, 404)
        await server.update([])
        let removed = try await UPnPClient.request(URLRequest(url: url))
        XCTAssertEqual(removed.1.statusCode, 404)
        let arbitrary = await server.handle(request("/upnp/media/../../etc/passwd"))
        XCTAssertEqual(arbitrary.status, 404)
        await server.stop()
        let stopped = await server.handle(request("/upnp/device.xml"))
        XCTAssertEqual(stopped.status, 503)
    }

    func testServerEventSubscriptionRenewalSequenceAndUnsubscribe() async throws {
        actor Events {
            var values: [UPnPRequest] = []
            func record(_ request: UPnPRequest) -> UPnPResponse { values.append(request); return UPnPResponse() }
            func count() -> Int { values.count }
        }
        let events = Events()
        let (callback, callbackPort) = try await listen { await events.record($0) }; defer { callback.stop() }
        let server = UPnPServer(udn: "uuid:test", name: "Test")
        let (http, port) = try await listen { await server.handle($0) }; defer { http.stop() }
        await server.setPort(port)
        let url = URL(string: "http://127.0.0.1:\(port)/upnp/content/event")!
        var subscribe = URLRequest(url: url); subscribe.httpMethod = "SUBSCRIBE"
        subscribe.setValue("<http://127.0.0.1:\(callbackPort)/events>", forHTTPHeaderField: "CALLBACK")
        subscribe.setValue("upnp:event", forHTTPHeaderField: "NT")
        subscribe.setValue("Second-30", forHTTPHeaderField: "TIMEOUT")
        let (_, reply) = try await UPnPClient.request(subscribe)
        XCTAssertEqual(reply.statusCode, 200)
        let sid = try XCTUnwrap(reply.value(forHTTPHeaderField: "SID"))
        for _ in 0..<100 {
            if await events.count() == 1 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        await server.update([song(URL(fileURLWithPath: "/Music/song.flac"))])
        for _ in 0..<100 {
            if await events.count() == 2 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let values = await events.values
        XCTAssertEqual(values.count, 2)
        XCTAssertEqual(values.map { $0.headers["seq"] }, ["0", "1"])
        XCTAssertEqual(values.map { $0.headers["sid"] }, [sid, sid])
        let updatedEvent = try XCTUnwrap(values.dropFirst().first)
        XCTAssertEqual(try UPnPXML.parse(updatedEvent.body).descendants("SystemUpdateID").first?.text, "1")
        var renewal = URLRequest(url: url); renewal.httpMethod = "SUBSCRIBE"
        renewal.setValue(sid, forHTTPHeaderField: "SID"); renewal.setValue("Second-60", forHTTPHeaderField: "TIMEOUT")
        let renewed = try await UPnPClient.request(renewal)
        XCTAssertEqual(renewed.1.statusCode, 200); XCTAssertEqual(renewed.1.value(forHTTPHeaderField: "TIMEOUT"), "Second-60")
        renewal.httpMethod = "UNSUBSCRIBE"
        let unsubscribed = try await UPnPClient.request(renewal)
        XCTAssertEqual(unsubscribed.1.statusCode, 200)
        let gone = try await UPnPClient.request(renewal)
        XCTAssertEqual(gone.1.statusCode, 412)
        let external = await server.handle(request("/upnp/content/event", headers: ["nt": "upnp:event", "callback": "<http://10.0.0.1:80/target>"], method: "SUBSCRIBE"))
        XCTAssertEqual(external.status, 412)
        await server.stop()
    }

    @MainActor func testControllerAgainstSoftwareRendererAndIndependentHTTPPull() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".flac")
        try Data(repeating: 42, count: 8192).write(to: file); defer { try? FileManager.default.removeItem(at: file) }
        let tracks = [song(file), song(file, title: "Second", duration: 8)]
        let server = UPnPServer(udn: "uuid:muse-test", name: "Muse Test")
        await server.update(tracks)
        var activeLeases = 0
        let activity = PlaybackActivity(begin: { options in
            XCTAssertTrue(options.contains(.idleSystemSleepDisabled))
            activeLeases += 1; return NSObject()
        }, end: { _ in activeLeases -= 1 })
        let controller = UPnPController(activity: activity)
        let (http, port) = try await listen { request in
            if request.path.hasPrefix("/upnp/callback/") { return await controller.event(request) }
            return await server.handle(request)
        }; defer { http.stop() }
        await server.setPort(port); controller.configure(server: server, port: port)
        let fixture = UPnPTestRenderer()
        let (deviceHTTP, devicePort) = try await listen { await fixture.handle($0) }; defer { deviceHTTP.stop() }
        let advertisement = UPnPDiscovery.Advertisement(id: "uuid:renderer-test",
            location: URL(string: "http://127.0.0.1:\(devicePort)/device.xml"), peer: "127.0.0.1", maxAge: 1800, removed: false)
        let renderer = try await UPnPRenderer.load(advertisement)
        XCTAssertEqual(renderer.name, "Software renderer")
        XCTAssertEqual(try renderer.mime(for: tracks[0]), "audio/flac")
        XCTAssertThrowsError(try renderer.mime(for: song(URL(fileURLWithPath: "/Music/native.dsf"))))
        controller.play(tracks, on: renderer)
        try await wait { !controller.busy && controller.state == "PLAYING" }
        XCTAssertNil(controller.error)
        XCTAssertEqual(activeLeases, 1)
        try await wait { await fixture.pulled == Data(repeating: 42, count: 16) }
        try await wait { await fixture.subscriptions.count == 2 }
        let firstCallback = await fixture.firstCallback()
        let callback = try XCTUnwrap(firstCallback)
        let change = "<Event xmlns=\"urn:schemas-upnp-org:metadata-1-0/RCS/\"><InstanceID val=\"0\"><Volume channel=\"Master\" val=\"35\"/></InstanceID></Event>"
        let eventBody = Data("<e:propertyset xmlns:e=\"urn:schemas-upnp-org:event-1-0\"><e:property><LastChange>\(UPnP.escape(change))</LastChange></e:property></e:propertyset>".utf8)
        let eventHeaders = ["nt": "upnp:event", "nts": "upnp:propchange", "sid": callback.0, "seq": "0"]
        var notify = URLRequest(url: callback.1)
        notify.httpMethod = "NOTIFY"; notify.httpBody = eventBody
        eventHeaders.forEach { notify.setValue($0.value, forHTTPHeaderField: $0.key) }
        let delivery = try await UPnPClient.request(notify)
        XCTAssertEqual(delivery.1.statusCode, 200)
        XCTAssertEqual(controller.volume, 0.35)
        let replay = controller.event(UPnPRequest(method: "NOTIFY", path: callback.1.path, headers: eventHeaders,
            body: Data("<invalid/>".utf8), peer: "127.0.0.1"))
        XCTAssertEqual(replay.status, 200, "Already-seen event must be ignored before processing its body")
        let forged = controller.event(UPnPRequest(method: "NOTIFY", path: callback.1.path, headers: eventHeaders,
            body: eventBody, peer: "127.0.0.2"))
        XCTAssertEqual(forged.status, 412)
        var nextHeaders = eventHeaders
        nextHeaders["seq"] = "1"
        let invalidEvent = Data("<e:propertyset xmlns:e=\"urn:schemas-upnp-org:event-1-0\"><e:property><LastChange>invalid XML</LastChange></e:property></e:propertyset>".utf8)
        let invalid = controller.event(request(callback.1.path, headers: nextHeaders, method: "NOTIFY", body: invalidEvent))
        XCTAssertEqual(invalid.status, 400)
        let correctedEvent = Data(String(decoding: eventBody, as: UTF8.self).replacingOccurrences(of: "35", with: "65").utf8)
        let corrected = controller.event(request(callback.1.path, headers: nextHeaders, method: "NOTIFY", body: correctedEvent))
        XCTAssertEqual(corrected.status, 200)
        XCTAssertEqual(controller.volume, 0.65, "Rejected events must not consume their sequence number")
        controller.toggle()
        try await wait { !controller.busy && controller.state == "PAUSED_PLAYBACK" }
        XCTAssertEqual(activeLeases, 0)
        controller.seek(3)
        try await wait { !controller.busy && controller.position == 3 }
        controller.setVolume(0.5)
        try await wait { !controller.busy && controller.volume == 0.5 }
        let rawVolume = await fixture.volumeValue()
        XCTAssertEqual(rawVolume, 50)
        controller.toggleMute()
        try await wait { !controller.busy && controller.muted }
        controller.toggle()
        try await wait { !controller.busy && controller.state == "PLAYING" }
        try await Task.sleep(for: .milliseconds(1200))
        await fixture.finishTrack()
        try await wait { controller.index == 1 && !controller.busy && controller.state == "PLAYING" }
        let starts = await fixture.starts
        XCTAssertEqual(starts, 3)
        controller.stop()
        try await wait { !controller.busy && controller.state == "STOPPED" }
        XCTAssertEqual(activeLeases, 0)
        try await Task.sleep(for: .milliseconds(1100))
        XCTAssertEqual(controller.index, 1, "Manual Stop must not advance the queue")
        let renewals = await fixture.renewals
        XCTAssertGreaterThan(renewals, 0)
        await controller.shutdown()
        let remainingSubscriptions = await fixture.subscriptions.count
        XCTAssertEqual(remainingSubscriptions, 0)
        controller.disconnected(renderer.id)
        XCTAssertEqual(controller.state, "OFFLINE"); XCTAssertNotNil(controller.error)
        await fixture.rejectSubscriptions()
        controller.configure(server: server, port: port)
        controller.play([tracks[0]], on: renderer)
        try await wait { !controller.busy && controller.state == "PLAYING" && controller.eventWarning != nil }
        XCTAssertEqual(controller.queue.count, 1)
        XCTAssertEqual(activeLeases, 1)
        await fixture.rejectPlayback()
        controller.play([tracks[0]], on: renderer)
        try await wait { !controller.busy && controller.error != nil }
        XCTAssertEqual(activeLeases, 0)
        await controller.shutdown(); await server.stop()
        XCTAssertEqual(activeLeases, 0)
    }

    @MainActor private func wait(_ condition: () async -> Bool) async throws {
        for _ in 0..<200 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTFail("Timed out waiting for software interoperability")
        throw URLError(.timedOut)
    }

    @MainActor private func withController(_ fixture: UPnPTestRenderer, duration: Double = 8,
        activity: PlaybackActivity, controller existingController: UPnPController? = nil,
        body: (UPnPController, UPnPRenderer, [Song]) async throws -> Void) async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".flac")
        try Data(repeating: 42, count: 8192).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let tracks = (0..<3).map { song(file, title: "Track \($0)", duration: duration) }
        let server = UPnPServer(udn: "uuid:muse-test", name: "Test")
        await server.update(tracks)
        let controller = existingController ?? UPnPController(activity: activity)
        let (http, port) = try await listen { request in
            if request.path.hasPrefix("/upnp/callback/") { return await controller.event(request) }
            return await server.handle(request)
        }
        defer { http.stop() }
        await server.setPort(port); controller.configure(server: server, port: port)
        let (deviceHTTP, devicePort) = try await listen { await fixture.handle($0) }
        defer { deviceHTTP.stop() }
        let renderer = try await UPnPRenderer.load(UPnPDiscovery.Advertisement(id: "uuid:renderer-test",
            location: URL(string: "http://127.0.0.1:\(devicePort)/device.xml"), peer: "127.0.0.1", maxAge: 1800, removed: false))
        do { try await body(controller, renderer, tracks) }
        catch { await controller.shutdown(); await server.stop(); throw error }
        await controller.shutdown(); await server.stop()
    }

    @MainActor func testVolumeFailureWhileBufferingDoesNotStopPlayback() async throws {
        let fixture = UPnPTestRenderer()
        await fixture.rejectVolumeChanges()
        var leases = 0
        let activity = PlaybackActivity(begin: { _ in leases += 1; return NSObject() }, end: { _ in leases -= 1 })
        try await withController(fixture, activity: activity) { controller, renderer, tracks in
            controller.play([tracks[0]], on: renderer)
            try await wait { await fixture.subscriptions.count == 2 }
            await fixture.reportState("TRANSITIONING", position: 1)
            let response = try await fixture.notify("<TransportState val=\"TRANSITIONING\"/>", service: "/avt/events")
            XCTAssertEqual(response, 200)
            controller.setVolume(0.5)
            try await wait { !controller.busy && controller.error != nil }
            let stops = await fixture.stopRequests, remoteState = await fixture.state
            XCTAssertEqual(stops, 0, "A failed optional control is not a failed track start")
            XCTAssertEqual(remoteState, "TRANSITIONING")
            XCTAssertEqual(controller.state, "TRANSITIONING")
            XCTAssertEqual(leases, 1)
        }
        XCTAssertEqual(leases, 0)
    }

    @MainActor func testMetadataFailureDoesNotStopUnownedRenderer() async throws {
        let fixture = UPnPTestRenderer()
        let activity = PlaybackActivity(begin: { _ in NSObject() }, end: { _ in })
        try await withController(fixture, activity: activity) { controller, renderer, _ in
            await fixture.reportState("PLAYING", position: 1)
            let unshared = song(URL(fileURLWithPath: "/unshared-\(UUID().uuidString).flac"))
            controller.play([unshared], on: renderer)
            try await wait { !controller.busy && controller.error != nil }
            let stops = await fixture.stopRequests, remoteState = await fixture.state
            XCTAssertEqual(stops, 0, "No transport command was sent for this unshared track")
            XCTAssertEqual(remoteState, "PLAYING")
            XCTAssertEqual(controller.state, "ERROR")
        }
    }

    @MainActor func testDisconnectDuringFailedStartCleanupPreservesOfflineState() async throws {
        let fixture = UPnPTestRenderer(stopDelay: .seconds(1))
        await fixture.rejectPlayback()
        var leases = 0
        let activity = PlaybackActivity(begin: { _ in leases += 1; return NSObject() }, end: { _ in leases -= 1 })
        try await withController(fixture, activity: activity) { controller, renderer, tracks in
            controller.play([tracks[0]], on: renderer)
            try await wait { await fixture.stopRequests > 0 }
            controller.disconnected(renderer.id)
            try await wait { await fixture.stopReplies > 0 }
            XCTAssertEqual(controller.state, "OFFLINE")
            XCTAssertEqual(controller.error, L10n.text("upnp.disconnected"))
            XCTAssertFalse(controller.busy)
            XCTAssertEqual(leases, 0)
        }
    }

    @MainActor func testRejectedURILeavesExistingRendererPlaybackAlone() async throws {
        let fixture = UPnPTestRenderer()
        await fixture.rejectTransportURI()
        let activity = PlaybackActivity(begin: { _ in NSObject() }, end: { _ in })
        try await withController(fixture, activity: activity) { controller, renderer, tracks in
            await fixture.reportState("PLAYING", position: 1)
            controller.play([tracks[0]], on: renderer)
            try await wait { !controller.busy && controller.error != nil }
            let stops = await fixture.stopRequests, state = await fixture.state
            XCTAssertEqual(stops, 0)
            XCTAssertEqual(state, "PLAYING")
            XCTAssertFalse(controller.canSeek)
        }
    }

    @MainActor func testControllerPollsAndAdvancesWhileSubscriptionsAreSlow() async throws {
        let fixture = UPnPTestRenderer(duration: 4, automatic: true, eventDelay: .seconds(4))
        await fixture.rejectSubscriptions()
        var leases = 0
        let activity = PlaybackActivity(begin: { _ in leases += 1; return NSObject() }, end: { _ in leases -= 1 })
        try await withController(fixture, duration: 4, activity: activity) { controller, renderer, tracks in
            controller.play(Array(tracks.prefix(2)), on: renderer)
            try await wait { !controller.busy && controller.state == "PLAYING" }
            try await wait {
                let attempts = await fixture.subscriptionAttempts, polls = await fixture.polls
                return attempts > 0 && polls > 0
            }
            let receivedReplies = await fixture.subscriptionReplies
            XCTAssertEqual(receivedReplies, 0, "Status polling must not wait for SUBSCRIBE")
            try await wait { controller.index == 1 && !controller.busy }
            await fixture.finishTrack()
            try await wait { controller.state == "STOPPED" && leases == 0 }
            XCTAssertEqual(controller.index, 1)
        }
        XCTAssertEqual(leases, 0)
    }

    @MainActor func testControllerRestartsMonitoringAndProtectsQueueDuringSkip() async throws {
        let fixture = UPnPTestRenderer(stopDelay: .milliseconds(400))
        var leases = 0
        let activity = PlaybackActivity(begin: { _ in leases += 1; return NSObject() }, end: { _ in leases -= 1 })
        try await withController(fixture, activity: activity) { controller, renderer, tracks in
            controller.play(tracks, on: renderer)
            try await wait { !controller.busy && controller.state == "PLAYING" }
            controller.disconnected(renderer.id)
            XCTAssertEqual(leases, 0)
            controller.skip(1)
            try await wait { await fixture.stopRequests > 0 }
            XCTAssertTrue(controller.busy)
            controller.remove(at: 1)
            controller.append([tracks[0]])
            XCTAssertEqual(controller.queue.count, 3)
            XCTAssertNotNil(controller.error)
            try await wait { !controller.busy && controller.index == 1 && controller.state == "PLAYING" }
            XCTAssertNotNil(controller.current)
            await fixture.finishTrack()
            try await wait { !controller.busy && controller.index == 2 && controller.state == "PLAYING" }
            await fixture.finishTrack()
            try await wait { controller.state == "STOPPED" && leases == 0 }
        }
        XCTAssertEqual(leases, 0)
    }

    @MainActor func testSlowVolumeQueriesDoNotBlockPlaybackPolling() async throws {
        let fixture = UPnPTestRenderer(duration: 4, automatic: true, volumeDelay: .seconds(6))
        let activity = PlaybackActivity(begin: { _ in NSObject() }, end: { _ in })
        try await withController(fixture, duration: 4, activity: activity) { controller, renderer, tracks in
            controller.play(Array(tracks.prefix(2)), on: renderer)
            try await wait {
                let requests = await fixture.volumeRequests, polls = await fixture.polls
                return requests > 0 && polls >= 2
            }
            let replies = await fixture.volumeReplies
            XCTAssertEqual(replies, 0)
            try await wait { controller.index == 1 && !controller.busy }
        }
    }

    @MainActor func testDelayedVolumeReplyDoesNotOverwriteNewerEvent() async throws {
        let fixture = UPnPTestRenderer(volumeDelay: .seconds(1))
        let activity = PlaybackActivity(begin: { _ in NSObject() }, end: { _ in })
        try await withController(fixture, activity: activity) { controller, renderer, tracks in
            controller.play([tracks[0]], on: renderer)
            try await wait {
                let requests = await fixture.volumeRequests, subscriptions = await fixture.subscriptions.count
                return requests == 1 && subscriptions == 2
            }
            let firstCallback = await fixture.firstCallback()
            let callback = try XCTUnwrap(firstCallback)
            await fixture.setReportedVolume(65)
            let change = "<Event><InstanceID val=\"0\"><Volume channel=\"Master\" val=\"65\"/></InstanceID></Event>"
            let body = Data("<e:propertyset xmlns:e=\"urn:schemas-upnp-org:event-1-0\"><e:property><LastChange>\(UPnP.escape(change))</LastChange></e:property></e:propertyset>".utf8)
            let response = controller.event(request(callback.1.path,
                headers: ["nt": "upnp:event", "nts": "upnp:propchange", "sid": callback.0, "seq": "0"],
                method: "NOTIFY", body: body))
            XCTAssertEqual(response.status, 200)
            XCTAssertEqual(controller.volume, 0.65)
            try await wait { await fixture.volumeRequests >= 2 }
            XCTAssertEqual(controller.volume, 0.65, "An older polling response must not overwrite an accepted event")
        }
    }

    @MainActor func testFailedVolumeQueryStillPollsMute() async throws {
        let fixture = UPnPTestRenderer()
        await fixture.rejectVolumeQueries()
        await fixture.setMuteReply("1")
        let activity = PlaybackActivity(begin: { _ in NSObject() }, end: { _ in })
        try await withController(fixture, activity: activity) { controller, renderer, tracks in
            controller.play([tracks[0]], on: renderer)
            try await wait { controller.muted }
            XCTAssertNotNil(controller.error, "Keep the volume failure visible even when mute polling succeeds")
            XCTAssertEqual(controller.state, "PLAYING")
        }
    }

    @MainActor func testRenderingEventsOnlyInvalidateTheirOwnPolledField() async throws {
        for delayedMute in [false, true] {
            let fixture = UPnPTestRenderer(volumeDelay: delayedMute ? .zero : .seconds(1),
                                          muteDelay: delayedMute ? .seconds(1) : .zero)
            await fixture.setMuteReply("1")
            let activity = PlaybackActivity(begin: { _ in NSObject() }, end: { _ in })
            try await withController(fixture, activity: activity) { controller, renderer, tracks in
                controller.play([tracks[0]], on: renderer)
                try await wait {
                    let requests = delayedMute ? await fixture.muteRequests : await fixture.volumeRequests
                    let subscriptions = await fixture.subscriptions.count
                    return requests == 1 && subscriptions == 2
                }
                let change = delayedMute ? "<Volume channel=\"Master\" val=\"65\"/>" : "<Mute channel=\"Master\" val=\"1\"/>"
                let response = try await fixture.notify(change, service: "/rc/events")
                XCTAssertEqual(response, 200)
                try await wait {
                    let requests = delayedMute ? await fixture.muteRequests : await fixture.volumeRequests
                    return requests >= 2
                }
                if delayedMute {
                    XCTAssertTrue(controller.muted, "A volume event must not discard a valid mute reply")
                } else {
                    XCTAssertEqual(controller.volume, 0.25, "A mute event must not discard a valid volume reply")
                }
            }
        }
    }

    @MainActor func testNativeDecibelVolumeNegotiatesFixedPointAndReadsBackActualLevel() async throws {
        for (advertisedStep, actualStep) in [(1, 1), (256, 256), (1, 256)] {
            let fixture = UPnPTestRenderer(volumeDBStep: advertisedStep)
            await fixture.setActualVolumeDBStep(actualStep)
            let activity = PlaybackActivity(begin: { _ in NSObject() }, end: { _ in })
            try await withController(fixture, activity: activity) { controller, renderer, tracks in
                XCTAssertEqual(renderer.rendering?.volumeDBRange, -60...0)
                controller.play([tracks[0]], on: renderer)
                try await wait { controller.volumeDecibels == -20 }
                controller.setVolumeDecibels(-19.9)
                try await wait { !controller.busy }
                XCTAssertNil(controller.error)
                let target = await fixture.lastVolumeDBTarget
                XCTAssertEqual(target, advertisedStep == 1 ? -5094 : -5120)
                XCTAssertEqual(try XCTUnwrap(controller.volumeDecibels), actualStep == 1 ? -5094.0 / 256 : -20)
                controller.toggleMute()
                try await wait { !controller.busy }
                XCTAssertTrue(controller.muted)
                XCTAssertNotNil(controller.volumeDecibels, "Mute must retain the device's gain setting")
                controller.setVolumeDecibels(10)
                try await wait { !controller.busy }
                XCTAssertEqual(controller.volumeDecibels, 0)
                XCTAssertTrue(controller.muted, "Adjusting a muted renderer must not unexpectedly unmute it")
            }
        }
    }

    @MainActor func testNativeDecibelEventsInvalidateOlderReadsAndRejectMalformedUpdatesAtomically() async throws {
        let fixture = UPnPTestRenderer(volumeDelay: .milliseconds(500), volumeDBStep: 1)
        let activity = PlaybackActivity(begin: { _ in NSObject() }, end: { _ in })
        try await withController(fixture, activity: activity) { controller, renderer, tracks in
            controller.play([tracks[0]], on: renderer)
            try await wait {
                let reads = await fixture.volumeDBRequests, subscriptions = await fixture.subscriptions.count
                return reads == 1 && subscriptions == 2
            }
            await fixture.setReportedVolumeDB(-2560)
            let reply = try await fixture.notify("<VolumeDB channel=\"Master\" val=\"-2560\"/>", service: "/rc/events")
            XCTAssertEqual(reply, 200)
            try await wait { await fixture.muteRequests > 0 }
            XCTAssertEqual(controller.volumeDecibels, -10)
            let oldVolume = controller.volume
            let bad = try await fixture.notify("<Volume channel=\"Master\" val=\"90\"/><VolumeDB channel=\"Master\" val=\"-32768\"/>",
                                               service: "/rc/events")
            XCTAssertEqual(bad, 400)
            XCTAssertEqual(controller.volume, oldVolume)
            XCTAssertEqual(controller.volumeDecibels, -10)
            let changed = try await fixture.notify("<Volume channel=\"Master\" val=\"40\"/>", service: "/rc/events")
            XCTAssertEqual(changed, 200)
            XCTAssertNil(controller.volumeDecibels, "Percent events must invalidate a now-unknown dB value")
            try await wait { controller.volumeDecibels == -10 }
        }
    }

    @MainActor func testUnavailableDecibelControlKeepsDeviceVolumeStepsWithoutInventingDB() async throws {
        for invalidRange in [false, true] {
            let fixture = UPnPTestRenderer(volumeDBStep: invalidRange ? 1 : nil)
            if invalidRange { await fixture.rejectVolumeDBRange() }
            let activity = PlaybackActivity(begin: { _ in NSObject() }, end: { _ in })
            try await withController(fixture, activity: activity) { controller, renderer, tracks in
                XCTAssertNil(renderer.rendering?.volumeDBRange)
                XCTAssertEqual(renderer.rendering?.volumeDBWarning != nil, invalidRange)
                controller.play([tracks[0]], on: renderer)
                try await wait { controller.volume == 0.25 }
                controller.setVolume(0.26)
                try await wait { !controller.busy }
                let volume = await fixture.volumeValue(), dbReads = await fixture.volumeDBRequests
                XCTAssertEqual(volume, 26)
                XCTAssertEqual(dbReads, 0)
                XCTAssertNil(controller.volumeDecibels)
            }
        }
    }

    func testVolumeDBRejectsReservedValueAndNonIntegerUnits() throws {
        XCTAssertEqual(try UPnP.volumeDB("-2560"), -10)
        XCTAssertEqual(try UPnP.volumeDB("256"), 1)
        for text in ["-32768", "32768", "nan", "25.6", ""] {
            XCTAssertThrowsError(try UPnP.volumeDB(text))
        }
    }

    @MainActor func testFailingAdvertisedDBActionsFallBackWithoutDisablingVolume() async throws {
        let fixture = UPnPTestRenderer(volumeDBStep: 1)
        await fixture.rejectDecibelQueries()
        let activity = PlaybackActivity(begin: { _ in NSObject() }, end: { _ in })
        try await withController(fixture, activity: activity) { controller, renderer, tracks in
            XCTAssertNotNil(renderer.rendering?.volumeDBRange)
            controller.play([tracks[0]], on: renderer)
            try await wait { controller.volume == 0.25 }
            XCTAssertNil(controller.volumeDBRange)
            XCTAssertNotNil(controller.volumeDBError)
            controller.setVolume(0.26)
            try await wait { !controller.busy }
            let volume = await fixture.volumeValue()
            XCTAssertEqual(volume, 26)
            XCTAssertEqual(controller.state, "PLAYING")
        }
    }

    @MainActor func testMuteEventDuringCommandDoesNotInvertAcknowledgedValue() async throws {
        let fixture = UPnPTestRenderer()
        await fixture.enableMuteEvents()
        let activity = PlaybackActivity(begin: { _ in NSObject() }, end: { _ in })
        try await withController(fixture, activity: activity) { controller, renderer, tracks in
            controller.play([tracks[0]], on: renderer)
            try await wait { await fixture.subscriptions.count == 2 }
            for desired in [true, false] {
                controller.toggleMute()
                try await wait { !controller.busy }
                XCTAssertNil(controller.error)
                XCTAssertEqual(controller.muted, desired)
                let remoteMute = await fixture.mute
                XCTAssertEqual(remoteMute, desired)
            }
        }
    }

    @MainActor func testCommandRepliesDoNotOverwriteNewerRenderingEvents() async throws {
        let fixture = UPnPTestRenderer()
        await fixture.enableRenderingChangesDuringCommands()
        let activity = PlaybackActivity(begin: { _ in NSObject() }, end: { _ in })
        try await withController(fixture, activity: activity) { controller, renderer, tracks in
            controller.play([tracks[0]], on: renderer)
            try await wait { await fixture.subscriptions.count == 2 }
            controller.setVolume(0.65)
            try await wait { !controller.busy }
            XCTAssertNil(controller.error)
            XCTAssertEqual(controller.volume, 0.35, "The newer device event is authoritative, not the command target")
            controller.toggleMute()
            try await wait { !controller.busy }
            XCTAssertNil(controller.error)
            XCTAssertFalse(controller.muted, "Another controller unmuted the device before the command reply arrived")
        }
    }

    @MainActor func testDelayedTransportReplyDoesNotOverwritePauseEvent() async throws {
        let fixture = UPnPTestRenderer(transportDelay: .seconds(1))
        var leases = 0
        let activity = PlaybackActivity(begin: { _ in leases += 1; return NSObject() }, end: { _ in leases -= 1 })
        try await withController(fixture, activity: activity) { controller, renderer, tracks in
            controller.play([tracks[0]], on: renderer)
            try await wait {
                let requests = await fixture.transportRequests, subscriptions = await fixture.subscriptions.count
                return requests == 1 && subscriptions == 2
            }
            await fixture.reportState("PAUSED_PLAYBACK", position: 3)
            let response = try await fixture.notify("<TransportState val=\"PAUSED_PLAYBACK\"/>", service: "/avt/events")
            XCTAssertEqual(response, 200)
            XCTAssertEqual(controller.state, "PAUSED_PLAYBACK")
            try await wait { await fixture.transportRequests >= 2 }
            XCTAssertEqual(controller.state, "PAUSED_PLAYBACK")
            XCTAssertEqual(controller.position, 3, "New transport events must not discard position polling")
            XCTAssertEqual(leases, 0)
        }
        XCTAssertEqual(leases, 0)
    }

    @MainActor func testPolledExternalPauseThenStopDoesNotAdvanceQueue() async throws {
        let fixture = UPnPTestRenderer()
        await fixture.rejectSubscriptions()
        let activity = PlaybackActivity(begin: { _ in NSObject() }, end: { _ in })
        try await withController(fixture, activity: activity) { controller, renderer, tracks in
            controller.play(tracks, on: renderer)
            try await wait { !controller.busy && controller.playing }
            await fixture.reportState("PAUSED_PLAYBACK", position: 7)
            try await wait { controller.state == "PAUSED_PLAYBACK" && controller.position == 7 }
            await fixture.finishTrack()
            try await wait { (!controller.busy && controller.state == "STOPPED") || controller.index > 0 }
            XCTAssertEqual(controller.index, 0, "Stopping a paused renderer is not natural track completion")
        }
    }

    @MainActor func testStoppedPlaybackCannotAdvanceBySeeking() async throws {
        for duration in [8.0, 0.0] {
            let fixture = UPnPTestRenderer(duration: duration)
            let activity = PlaybackActivity(begin: { _ in NSObject() }, end: { _ in })
            try await withController(fixture, duration: duration, activity: activity) { controller, renderer, tracks in
                controller.play(tracks, on: renderer)
                try await wait { !controller.busy && controller.playing }
                let stoppedPosition = min(1, duration)
                await fixture.reportState("STOPPED", position: stoppedPosition)
                try await wait { controller.state == "STOPPED" && controller.position == stoppedPosition && !controller.busy }
                if duration == 0 {
                    XCTAssertEqual(controller.error, L10n.text("upnp.unknownEnd"))
                    XCTAssertFalse(controller.canSeek)
                    XCTAssertEqual(controller.index, 0)
                    return
                }
                controller.seek(7)
                try await wait { !controller.busy && controller.position == 7 }
                let polls = await fixture.polls
                try await wait { await fixture.polls >= polls + 2 }
                XCTAssertEqual(controller.index, 0, "Seeking a stopped track must not count as finishing playback")
                XCTAssertEqual(controller.state, "STOPPED")
                let starts = await fixture.starts
                XCTAssertEqual(starts, 1)
            }
        }
    }

    @MainActor func testNoMediaClearsTransportOwnershipFromPollingAndEvents() async throws {
        for useEvents in [false, true] {
            let fixture = UPnPTestRenderer()
            let activity = PlaybackActivity(begin: { _ in NSObject() }, end: { _ in })
            try await withController(fixture, activity: activity) { controller, renderer, tracks in
                controller.play(tracks, on: renderer)
                try await wait { await fixture.subscriptions.count == 2 }
                await fixture.reportState("NO_MEDIA_PRESENT", position: 0)
                if useEvents {
                    let response = try await fixture.notify("<TransportState val=\"NO_MEDIA_PRESENT\"/>", service: "/avt/events")
                    XCTAssertEqual(response, 200)
                } else {
                    try await wait { controller.state == "NO_MEDIA_PRESENT" }
                }
                XCTAssertFalse(controller.canSeek, "An ejected resource is no longer owned by this controller")
                controller.seek(1)
                try await wait { !controller.busy }
                XCTAssertNotNil(controller.error)
                let position = await fixture.position
                XCTAssertEqual(position, 0, "Do not send seek commands after the renderer reports no media")
            }
        }
    }

    @MainActor func testShutdownRejectsEventsBeforeStopReply() async throws {
        let fixture = UPnPTestRenderer(stopDelay: .seconds(1))
        let activity = PlaybackActivity(begin: { _ in NSObject() }, end: { _ in })
        try await withController(fixture, activity: activity) { controller, renderer, tracks in
            controller.play([tracks[0]], on: renderer)
            try await wait { await fixture.subscriptions.count == 2 }
            let shutdown = Task { await controller.shutdown() }
            do {
                try await wait { await fixture.stopRequests > 0 }
                let response = try await fixture.notify("<TransportState val=\"PLAYING\"/>", service: "/avt/events")
                XCTAssertEqual(response, 412)
                XCTAssertEqual(controller.state, "STOPPED")
            } catch { await shutdown.value; throw error }
            await shutdown.value
            XCTAssertFalse(controller.playing)
        }
    }

    @MainActor func testPartialSubscriptionFailureRemainsVisibleAfterSuccessfulRenewal() async throws {
        let fixture = UPnPTestRenderer()
        await fixture.rejectTransportSubscriptions()
        let activity = PlaybackActivity(begin: { _ in NSObject() }, end: { _ in })
        try await withController(fixture, activity: activity) { controller, renderer, tracks in
            controller.play([tracks[0]], on: renderer)
            try await wait { await fixture.renewals > 0 }
            XCTAssertNotNil(controller.eventWarning)
            XCTAssertEqual(controller.state, "PLAYING")
            await controller.shutdown()
            XCTAssertNil(controller.eventWarning)
        }
    }

    @MainActor func testInitialEventsBindSubscriptionIdentityBeforeSubscribeReply() async throws {
        for mismatchedReply in [false, true] {
            let fixture = UPnPTestRenderer()
            await fixture.enableInitialEvents(mismatchedReply: mismatchedReply)
            let activity = PlaybackActivity(begin: { _ in NSObject() }, end: { _ in })
            try await withController(fixture, activity: activity) { controller, renderer, tracks in
                controller.play([tracks[0]], on: renderer)
                try await wait { await fixture.initialEventReplies.count == 2 }
                let replies = await fixture.initialEventReplies
                XCTAssertEqual(replies, [200, 412], "A callback must not accept a second SID while SUBSCRIBE is pending")
                XCTAssertEqual(controller.volume, 0.35)
                if mismatchedReply {
                    try await wait { controller.eventWarning != nil }
                    let retired = try await fixture.notify("<Volume channel=\"Master\" val=\"65\"/>", service: "/rc/events")
                    XCTAssertEqual(retired, 412, "A mismatched SUBSCRIBE reply must retire the pending callback")
                } else {
                    try await wait { await fixture.subscriptions.count == 2 }
                    XCTAssertNil(controller.eventWarning)
                }
            }
        }
    }

    @MainActor func testInvalidSubscriptionTimeoutFallsBackToPolling() async throws {
        for timeout in ["Invalid2", "Second-0", nil] as [String?] {
            let fixture = UPnPTestRenderer()
            await fixture.setSubscriptionTimeout(timeout)
            let activity = PlaybackActivity(begin: { _ in NSObject() }, end: { _ in })
            try await withController(fixture, activity: activity) { controller, renderer, tracks in
                controller.play([tracks[0]], on: renderer)
                try await wait { controller.eventWarning != nil }
                try await wait { await fixture.polls > 0 }
                XCTAssertEqual(controller.state, "PLAYING")
            }
        }
    }

    @MainActor func testExpiredSubscriptionRejectsOldCallbackAndRestartsSequence() async throws {
        let fixture = UPnPTestRenderer()
        let activity = PlaybackActivity(begin: { _ in NSObject() }, end: { _ in })
        try await withController(fixture, activity: activity) { controller, renderer, tracks in
            controller.play([tracks[0]], on: renderer)
            try await wait { await fixture.subscriptions.count == 2 }
            let oldCallback = await fixture.callback("/rc/events")
            let old = try XCTUnwrap(oldCallback)
            await fixture.expireSubscriptions()
            try await wait { await fixture.newSubscriptions > 2 }
            let event = "<Event><InstanceID val=\"0\"><Volume channel=\"Master\" val=\"75\"/></InstanceID></Event>"
            let body = Data("<e:propertyset xmlns:e=\"urn:schemas-upnp-org:event-1-0\"><e:property><LastChange>\(UPnP.escape(event))</LastChange></e:property></e:propertyset>".utf8)
            let late = controller.event(request(old.1.path, headers: [
                "nt": "upnp:event", "nts": "upnp:propchange", "sid": old.0, "seq": "10"
            ], method: "NOTIFY", body: body))
            XCTAssertEqual(late.status, 412, "Expired subscriptions must not accept delayed events")
            try await wait { await fixture.subscriptions.count == 2 }
            let response = try await fixture.notify("<Volume channel=\"Master\" val=\"65\"/>", service: "/rc/events")
            XCTAssertEqual(response, 200)
            XCTAssertEqual(controller.volume, 0.65, "The replacement subscription starts with sequence zero")
        }
    }

    @MainActor func testFailedInitialSubscriptionRetiresItsCallback() async throws {
        let fixture = UPnPTestRenderer()
        await fixture.failInitialSubscriptionResponses()
        let activity = PlaybackActivity(begin: { _ in NSObject() }, end: { _ in })
        try await withController(fixture, activity: activity) { controller, renderer, tracks in
            controller.play([tracks[0]], on: renderer)
            try await wait { controller.eventWarning != nil }
            let rejectedCallback = await fixture.rejectedCallback
            let callback = try XCTUnwrap(rejectedCallback)
            let late = controller.event(request(callback.1.path, headers: [
                "nt": "upnp:event", "nts": "upnp:propchange", "sid": callback.0, "seq": "10"
            ], method: "NOTIFY", body: Data("<propertyset/>".utf8)))
            XCTAssertEqual(late.status, 412, "A failed initial attempt must not share its callback with a retry")
        }
    }

    @MainActor func testMalformedRenderingEventIsAtomicAndDoesNotConsumeSequence() async throws {
        let fixture = UPnPTestRenderer()
        let activity = PlaybackActivity(begin: { _ in NSObject() }, end: { _ in })
        try await withController(fixture, activity: activity) { controller, renderer, tracks in
            controller.play([tracks[0]], on: renderer)
            try await wait { await fixture.subscriptions.count == 2 }
            let renderingCallback = await fixture.callback("/rc/events")
            let callback = try XCTUnwrap(renderingCallback)
            @MainActor func deliver(_ change: String, sequence: Int) -> Int {
                let event = "<Event><InstanceID val=\"0\">\(change)</InstanceID></Event>"
                let body = Data("<e:propertyset xmlns:e=\"urn:schemas-upnp-org:event-1-0\"><e:property><LastChange>\(UPnP.escape(event))</LastChange></e:property></e:propertyset>".utf8)
                return controller.event(request(callback.1.path, headers: [
                    "nt": "upnp:event", "nts": "upnp:propchange", "sid": callback.0, "seq": "\(sequence)"
                ], method: "NOTIFY", body: body)).status
            }
            XCTAssertEqual(deliver("<Mute channel=\"Master\" val=\"1\"/>", sequence: 0), 200)
            let previousVolume = controller.volume
            XCTAssertEqual(deliver("<Volume channel=\"Master\" val=\"65\"/><Mute channel=\"Master\" val=\"invalid\"/>", sequence: 1), 400)
            XCTAssertEqual(controller.volume, previousVolume)
            XCTAssertTrue(controller.muted)
            XCTAssertEqual(deliver("<Volume channel=\"Master\" val=\"65\"/><Mute channel=\"Master\" val=\"yes\"/>", sequence: 1), 200)
            XCTAssertEqual(controller.volume, 0.65)
            XCTAssertTrue(controller.muted)
            XCTAssertEqual(deliver("<Mute channel=\"Master\" val=\"0\"/><Volume channel=\"Master\" val=\"NaN\"/>", sequence: 2), 400)
            XCTAssertTrue(controller.muted)
            XCTAssertEqual(deliver("<Mute channel=\"Master\" val=\"no\"/>", sequence: 2), 200)
            XCTAssertFalse(controller.muted)
            let previousState = controller.state
            XCTAssertEqual(deliver("<TransportState/><Mute channel=\"Master\" val=\"1\"/>", sequence: 3), 400)
            XCTAssertEqual(controller.state, previousState)
            XCTAssertFalse(controller.muted)
            XCTAssertEqual(deliver("<TransportState val=\"PAUSED_PLAYBACK\"/><Mute channel=\"Master\" val=\"1\"/>", sequence: 3), 200)
            XCTAssertEqual(controller.state, "PAUSED_PLAYBACK")
            XCTAssertTrue(controller.muted)
        }
    }

    @MainActor func testLegacyMuteBooleanPolling() async throws {
        let fixture = UPnPTestRenderer()
        await fixture.setMuteReply("yes")
        let activity = PlaybackActivity(begin: { _ in NSObject() }, end: { _ in })
        try await withController(fixture, activity: activity) { controller, renderer, tracks in
            controller.play([tracks[0]], on: renderer)
            try await wait { controller.muted }
            await fixture.setMuteReply("no")
            try await wait { !controller.muted }
            await fixture.setMuteReply("invalid")
            try await wait { controller.error != nil }
            XCTAssertFalse(controller.muted)
        }
    }

    @MainActor func testDiscoveryDrainsQueuedLoadsAndDropsWithdrawnDevices() async throws {
        let suite = "UPnPQueuedLoads-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = UPnPModel(defaults: defaults)
        var servers: [UPnPHTTP] = [], fixtures: [UPnPTestRenderer] = []
        var advertisements: [UPnPDiscovery.Advertisement] = []
        defer { servers.forEach { $0.stop() } }
        for index in 0..<6 {
            let id = "uuid:queued-renderer-\(index)", fixture = UPnPTestRenderer(id: "uuid:queued-renderer-\(index)")
            let (http, port) = try await listen { await fixture.handle($0) }
            servers.append(http); fixtures.append(fixture)
            advertisements.append(.init(id: id, location: URL(string: "http://127.0.0.1:\(port)/device.xml"),
                peer: "127.0.0.1", maxAge: 1800, removed: false))
        }
        for advertisement in advertisements { model.remember(advertisement) }
        model.remember(.init(id: advertisements[4].id, location: nil, peer: "127.0.0.1", maxAge: 0, removed: true))
        do { try await wait { model.renderers.count == 5 } }
        catch { await model.shutdown(); throw error }
        XCTAssertFalse(model.renderers.contains { $0.id == advertisements[4].id })
        let withdrawnLoads = await fixtures[4].descriptionRequests
        XCTAssertEqual(withdrawnLoads, 0)
        await model.shutdown()
    }

    @MainActor func testChangedRendererLocationRetriesAfterDescriptionFailure() async throws {
        let suite = "UPnPLocations-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = UPnPModel(defaults: defaults)
        let old = UPnPTestRenderer(), replacement = UPnPTestRenderer()
        let (oldHTTP, oldPort) = try await listen { await old.handle($0) }
        let (newHTTP, newPort) = try await listen { await replacement.handle($0) }
        defer { oldHTTP.stop(); newHTTP.stop() }
        func advertisement(_ port: UInt16) -> UPnPDiscovery.Advertisement {
            .init(id: "uuid:renderer-test", location: URL(string: "http://127.0.0.1:\(port)/device.xml"),
                  peer: "127.0.0.1", maxAge: 1800, removed: false)
        }
        model.remember(advertisement(oldPort))
        try await wait { model.renderers.first?.transport.control.port == Int(oldPort) }
        await replacement.failNextDescription()
        model.remember(advertisement(newPort))
        XCTAssertTrue(model.renderers.isEmpty, "Do not offer stale endpoints while loading their replacement")
        try await wait { model.error != nil }
        model.remember(advertisement(newPort))
        try await wait { model.renderers.first?.transport.control.port == Int(newPort) }
        let attempts = await replacement.descriptionRequests
        XCTAssertEqual(attempts, 2); XCTAssertNil(model.error)
        await model.shutdown()
    }

    @MainActor func testRediscoveredRendererUpdatesRetainedQueueEndpointWithoutAutoplay() async throws {
        let suite = "UPnPReconnect-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = UPnPModel(defaults: defaults)
        let old = UPnPTestRenderer(), replacement = UPnPTestRenderer()
        let (newHTTP, newPort) = try await listen { await replacement.handle($0) }
        defer { newHTTP.stop() }
        let activity = PlaybackActivity(begin: { _ in NSObject() }, end: { _ in })
        func advertisement(_ port: Int) -> UPnPDiscovery.Advertisement {
            .init(id: "uuid:renderer-test", location: URL(string: "http://127.0.0.1:\(port)/device.xml"),
                  peer: "127.0.0.1", maxAge: 1800, removed: false)
        }
        do {
            try await withController(old, activity: activity, controller: model.controller) { controller, renderer, tracks in
                let oldPort = try XCTUnwrap(renderer.transport.control.port)
                model.remember(advertisement(oldPort))
                try await wait { model.renderers.count == 1 }
                controller.play(tracks, on: renderer)
                try await wait { !controller.busy && controller.playing }
                model.remember(advertisement(Int(newPort)))
                try await wait { model.renderers.first?.transport.control.port == Int(newPort) }
                XCTAssertEqual(controller.renderer?.transport.control.port, Int(newPort))
                XCTAssertEqual(controller.queue, tracks)
                XCTAssertEqual(controller.index, 0)
                XCTAssertFalse(controller.playing)
                let automaticStarts = await replacement.starts
                XCTAssertEqual(automaticStarts, 0)
                await old.rejectPlayback()
                controller.skip(1)
                try await wait { !controller.busy }
                XCTAssertNil(controller.error)
                XCTAssertEqual(controller.index, 1)
                let manualStarts = await replacement.starts
                XCTAssertEqual(manualStarts, 1, "Manual Next must use the refreshed control URL")

                model.remember(.init(id: renderer.id, location: nil, peer: renderer.host, maxAge: 0, removed: true))
                controller.toggle()
                try await wait { !controller.busy && controller.playing }
                model.remember(advertisement(Int(newPort)))
                try await wait { model.renderers.count == 1 }
                XCTAssertTrue(controller.playing, "Reloading unchanged endpoints must not interrupt a manual reconnection")
            }
        } catch { await model.shutdown(); throw error }
        await model.shutdown()
    }

    @MainActor func testSharingDefaultsOffWithoutChangingMuseProtocolPreferences() {
        let suite = "UPnPTests-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("server", forKey: "lanRole")
        let model = UPnPModel(defaults: defaults)
        XCTAssertFalse(model.enabled); XCTAssertFalse(model.ready)
        XCTAssertEqual(defaults.string(forKey: "lanRole"), "server")
    }

    @MainActor func testSharingLifecycleRevokesHTTPAndRestartsAfterWakeWithoutPlayback() async throws {
        guard ProcessInfo.processInfo.environment["MUSE_LAN_INTEGRATION"] == "1" else {
            throw XCTSkip("Set MUSE_LAN_INTEGRATION=1 to exercise sharing lifecycle")
        }
        let suite = "UPnPLifecycle-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let model = MuseModel(preferences: defaults, directory: directory, activate: false)
        let sharing = UPnPModel(defaults: defaults)
        sharing.start(model); sharing.setEnabled(true)
        try await wait { sharing.ready }
        let interface = try XCTUnwrap(UPnP.interfaces().first { !$0.address.hasPrefix("127.") })
        let target = "uuid:" + (try XCTUnwrap(defaults.string(forKey: "upnpDeviceID"))).lowercased()
        let reply = try await Task.detached { try Self.ssdpQuery(host: interface.address, target: target) }.value
        let (_, fields) = try UPnP.headers(reply)
        let location = try XCTUnwrap(fields["location"].flatMap(URL.init(string:)))
        let response = try await UPnPClient.request(URLRequest(url: location))
        XCTAssertEqual(response.1.statusCode, 200)
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
        try await wait { !sharing.ready }
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        try await wait { sharing.ready }
        XCTAssertFalse(sharing.controller.playing)
        XCTAssertTrue(defaults.bool(forKey: "upnpEnabled"))
        sharing.setEnabled(false)
        await sharing.shutdown()
        XCTAssertFalse(sharing.ready); XCTAssertFalse(defaults.bool(forKey: "upnpEnabled"))
        do {
            _ = try await UPnPClient.request(URLRequest(url: location))
            XCTFail("Disabled HTTP endpoint remains reachable")
        } catch is URLError {}
        model.shutdown()
    }

    @MainActor func testLargeCatalogBuildAndCancellationDoNotBlockUI() async throws {
        let songs = (0..<50000).map { song(URL(fileURLWithPath: "/Music/\($0).flac"), title: "Track \($0)") }
        let server = UPnPServer(udn: "uuid:performance", name: "Test")
        var ticks = 0
        var longest = Duration.zero
        let heartbeat = Task {
            var previous = ContinuousClock.now
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(10)) } catch { return }
                let now = ContinuousClock.now
                longest = max(longest, previous.duration(to: now)); previous = now; ticks += 1
            }
        }
        defer { heartbeat.cancel() }
        await server.update(songs)
        let count = await server.catalog.children["tracks"]?.count
        XCTAssertEqual(count, 50000); XCTAssertGreaterThan(ticks, 0)
        XCTAssertLessThan(longest, .milliseconds(200))
        print("UPnP 50,000-track catalog: longest main-actor heartbeat gap \(longest)")
        let cancelled = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return try UPnPCatalog(songs: songs)
        }
        do { _ = try await cancelled.value; XCTFail("Cancelled index completed") }
        catch is CancellationError {}
        await server.stop()
    }

    func testRealSSDPDiscoveryResponseMatchesHTTPDescription() async throws {
        guard ProcessInfo.processInfo.environment["MUSE_LAN_INTEGRATION"] == "1" else {
            throw XCTSkip("Set MUSE_LAN_INTEGRATION=1 to exercise multicast discovery")
        }
        let interface = try XCTUnwrap(UPnP.interfaces().first { !$0.address.hasPrefix("127.") })
        let server = UPnPServer(udn: "uuid:ssdp-test", name: "Muse software test")
        let (http, port) = try await listen { await server.handle($0) }; defer { http.stop() }
        await server.setPort(port)
        let discovery = UPnPDiscovery()
        try discovery.start(port: port, udn: "uuid:ssdp-test", receive: { _ in },
                            failure: { NSLog("UPnP test SSDP: %@", $0.localizedDescription) })
        defer { discovery.stop() }
        let reply = try await Task.detached { try Self.ssdpQuery(host: interface.address) }.value
        let (line, fields) = try UPnP.headers(reply)
        XCTAssertEqual(line, "HTTP/1.1 200 OK"); XCTAssertEqual(fields["st"], UPnP.server)
        let location = try XCTUnwrap(fields["location"].flatMap(URL.init(string:)))
        let response = try await UPnPClient.request(URLRequest(url: location))
        XCTAssertEqual(try UPnPXML.parse(response.0).descendants("UDN").first?.text, "uuid:ssdp-test")
        await server.stop()
    }

    private static func ssdpQuery(host: String, target: String = UPnP.server) throws -> String {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { throw POSIXError(.ENETDOWN) }
        defer { close(fd) }
        var destination = sockaddr_in()
        destination.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); destination.sin_family = sa_family_t(AF_INET)
        destination.sin_port = UInt16(1900).bigEndian; destination.sin_addr.s_addr = inet_addr(host)
        let bytes = Array("M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: \"ssdp:discover\"\r\nMX: 1\r\nST: \(target)\r\n\r\n".utf8)
        let sent = withUnsafePointer(to: &destination) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(fd, bytes, bytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard sent == bytes.count else { throw POSIXError(.ENETUNREACH) }
        var entry = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        guard poll(&entry, 1, 5000) == 1 else { throw URLError(.timedOut) }
        var buffer = [UInt8](repeating: 0, count: 8192)
        let n = recv(fd, &buffer, buffer.count, 0)
        guard n > 0 else { throw URLError(.badServerResponse) }
        return String(decoding: buffer.prefix(n), as: UTF8.self)
    }
}

private actor UPnPTestRenderer {
    var state = "STOPPED"
    var uri = ""
    var position = 0.0
    var volume = 25
    var mute = false
    var starts = 0
    var renewals = 0
    var rejectEvents = false
    var rejectTransportEvents = false
    var rejectPlay = false
    private var rejectURI = false
    var pulled = Data()
    var subscriptions: [String: (URL, UInt32)] = [:]
    var subscriptionAttempts = 0
    var subscriptionReplies = 0
    var stopRequests = 0
    var stopReplies = 0
    var polls = 0
    var descriptionRequests = 0
    var volumeRequests = 0
    var volumeReplies = 0
    var volumeDBRequests = 0
    var volumeDBReplies = 0
    var lastVolumeDBTarget: Int?
    private var volumeDB = -5120
    private let volumeDBStep: Int?
    private var actualVolumeDBStep = 1
    private var invalidVolumeDBRange = false
    private var rejectVolumeDBQuery = false
    var muteRequests = 0
    var transportRequests = 0
    var newSubscriptions = 0
    var rejectedCallback: (String, URL)?
    var initialEventReplies: [Int] = []
    private var initialEvents = false
    private var mismatchedSubscriptionReply = false
    private var renderingChangesDuringCommands = false
    private var subscriptionTimeout: String? = "Second-2"
    private var failInitialReplies = false
    private var resubscribeDelay = Duration.zero
    private var muteReply: String?
    private let id: String
    private var muteEvents = false
    private var rejectVolume = false
    private var rejectVolumeQuery = false
    private var serviceSIDs: [String: String] = [:]
    private var failedDescriptions = 0
    private let trackDuration: Double
    private let automatic: Bool
    private let eventDelay, stopDelay, volumeDelay, transportDelay, muteDelay: Duration
    private var startedAt: Date?
    private let avt = ["SetAVTransportURI", "Play", "Pause", "Stop", "Seek", "GetTransportInfo", "GetPositionInfo"]
    private let rc = ["GetVolume", "SetVolume", "GetMute", "SetMute"]

    init(duration: Double = 8, automatic: Bool = false, eventDelay: Duration = .zero,
         stopDelay: Duration = .zero, volumeDelay: Duration = .zero, transportDelay: Duration = .zero,
         id: String = "uuid:renderer-test", muteDelay: Duration = .zero, volumeDBStep: Int? = nil) {
        self.id = id
        trackDuration = duration; self.automatic = automatic; self.eventDelay = eventDelay; self.stopDelay = stopDelay
        self.volumeDelay = volumeDelay
        self.transportDelay = transportDelay
        self.muteDelay = muteDelay
        self.volumeDBStep = volumeDBStep
        actualVolumeDBStep = volumeDBStep ?? 1
    }
    func setActualVolumeDBStep(_ value: Int) { actualVolumeDBStep = value }
    func setReportedVolumeDB(_ value: Int) { volumeDB = value }
    func rejectVolumeDBRange() { invalidVolumeDBRange = true }
    func rejectDecibelQueries() { rejectVolumeDBQuery = true }
    func failNextDescription() { failedDescriptions += 1 }
    func volumeValue() -> Int { volume }
    func setReportedVolume(_ value: Int) { volume = value }
    func enableMuteEvents() { muteEvents = true }
    func setMuteReply(_ value: String) { muteReply = value }
    func expireSubscriptions() { subscriptions.removeAll(); resubscribeDelay = .seconds(1) }
    func failInitialSubscriptionResponses() { failInitialReplies = true }
    func enableInitialEvents(mismatchedReply: Bool = false) {
        initialEvents = true; mismatchedSubscriptionReply = mismatchedReply
    }
    func enableRenderingChangesDuringCommands() { renderingChangesDuringCommands = true }
    func setSubscriptionTimeout(_ value: String?) { subscriptionTimeout = value }
    private func subscribed(_ sid: String) -> UPnPResponse {
        var headers = ["SID": sid]
        headers["TIMEOUT"] = subscriptionTimeout
        return UPnPResponse(headers: headers)
    }
    func callback(_ service: String) -> (String, URL)? {
        guard let sid = serviceSIDs[service], let subscription = subscriptions[sid] else { return nil }
        return (sid, subscription.0)
    }
    func reportState(_ value: String, position: Double) { state = value; self.position = position }
    func notify(_ change: String, service: String, overrideSID: String? = nil) async throws -> Int {
        guard let sid = serviceSIDs[service], let (url, sequence) = subscriptions[sid] else {
            throw URLError(.resourceUnavailable)
        }
        subscriptions[sid] = (url, sequence &+ 1)
        let event = "<Event><InstanceID val=\"0\">\(change)</InstanceID></Event>"
        var request = URLRequest(url: url)
        request.httpMethod = "NOTIFY"
        request.httpBody = Data("<e:propertyset xmlns:e=\"urn:schemas-upnp-org:event-1-0\"><e:property><LastChange>\(UPnP.escape(event))</LastChange></e:property></e:propertyset>".utf8)
        for (key, value) in [("NT", "upnp:event"), ("NTS", "upnp:propchange"), ("SID", overrideSID ?? sid), ("SEQ", "\(sequence)")] {
            request.setValue(value, forHTTPHeaderField: key)
        }
        return try await UPnPClient.request(request).1.statusCode
    }
    func rejectSubscriptions() { rejectEvents = true }
    func rejectTransportSubscriptions() { rejectTransportEvents = true }
    func rejectPlayback() { rejectPlay = true }
    func rejectTransportURI() { rejectURI = true }
    func rejectVolumeChanges() { rejectVolume = true }
    func rejectVolumeQueries() { rejectVolumeQuery = true }
    func firstCallback() -> (String, URL)? { subscriptions.first.map { ($0.key, $0.value.0) } }
    func finishTrack() { position = trackDuration; state = "STOPPED" }
    func handle(_ request: UPnPRequest) async -> UPnPResponse {
        if request.path == "/device.xml" {
            descriptionRequests += 1
            if failedDescriptions > 0 { failedDescriptions -= 1; return UPnPResponse(status: 503) }
            let services = [("avt", "AVTransport"), ("rc", "RenderingControl"), ("cm", "ConnectionManager")].map {
                "<service><serviceType>urn:schemas-upnp-org:service:\($0.1):1</serviceType><serviceId>urn:upnp-org:serviceId:\($0.1)</serviceId><SCPDURL>/\($0.0).xml</SCPDURL><controlURL>/\($0.0)/control</controlURL><eventSubURL>/\($0.0)/events</eventSubURL></service>"
            }.joined()
            return .xml(Data("""
            <root xmlns="urn:schemas-upnp-org:device-1-0"><specVersion><major>1</major><minor>0</minor></specVersion><device><deviceType>urn:schemas-upnp-org:device:MediaRenderer:1</deviceType><friendlyName>Software renderer</friendlyName><manufacturer>Test</manufacturer><modelName>Test renderer</modelName><UDN>\(UPnP.escape(id))</UDN><serviceList>\(services)</serviceList></device></root>
            """.utf8))
        }
        if request.path.hasSuffix(".xml") {
            let rendering = rc + (volumeDBStep == nil ? [] : ["GetVolumeDB", "SetVolumeDB", "GetVolumeDBRange"])
            let actions = request.path == "/avt.xml" ? avt : request.path == "/rc.xml" ? rendering : ["GetProtocolInfo"]
            let db = volumeDBStep.map {
                "<stateVariable sendEvents=\"no\"><name>VolumeDB</name><dataType>i2</dataType><allowedValueRange><minimum>-15360</minimum><maximum>0</maximum><step>\($0)</step></allowedValueRange></stateVariable>"
            } ?? ""
            let xml = "<scpd xmlns=\"urn:schemas-upnp-org:service-1-0\"><actionList>" +
                actions.map { "<action><name>\($0)</name></action>" }.joined() +
                "</actionList><serviceStateTable><stateVariable sendEvents=\"no\"><name>Volume</name><dataType>ui2</dataType><allowedValueRange><minimum>0</minimum><maximum>100</maximum><step>1</step></allowedValueRange></stateVariable>\(db)</serviceStateTable></scpd>"
            return .xml(Data(xml.utf8))
        }
        if request.method == "SUBSCRIBE" {
            subscriptionAttempts += 1
            do { try await Task.sleep(for: eventDelay) } catch { return UPnPResponse(status: 503) }
            subscriptionReplies += 1
            if rejectEvents || (rejectTransportEvents && request.path.hasPrefix("/avt/")) { return UPnPResponse(status: 500) }
            if let sid = request.headers["sid"], subscriptions[sid] != nil {
                renewals += 1
                return subscribed(sid)
            }
            guard let callback = request.headers["callback"], let url = URL(string: String(callback.dropFirst().dropLast())) else {
                return UPnPResponse(status: 412)
            }
            newSubscriptions += 1
            do { try await Task.sleep(for: resubscribeDelay) } catch { return UPnPResponse(status: 503) }
            let sid = "uuid:" + UUID().uuidString
            subscriptions[sid] = (url, 0)
            serviceSIDs[request.path] = sid
            if initialEvents, request.path == "/rc/events" {
                do {
                    let first = try await notify("<Volume channel=\"Master\" val=\"35\"/>", service: request.path)
                    let wrong = try await notify("<Volume channel=\"Master\" val=\"90\"/>", service: request.path,
                                                 overrideSID: "uuid:" + UUID().uuidString)
                    initialEventReplies = [first, wrong]
                } catch { return .xml(UPnP.fault(UPnP.Fault(code: 501, text: error.localizedDescription)), status: 500) }
            }
            if failInitialReplies {
                if rejectedCallback == nil { rejectedCallback = (sid, url) }
                return UPnPResponse(status: 500)
            }
            return subscribed(mismatchedSubscriptionReply && request.path == "/rc/events" ? "uuid:" + UUID().uuidString : sid)
        }
        if request.method == "UNSUBSCRIBE", let sid = request.headers["sid"] {
            subscriptions[sid] = nil; return UPnPResponse()
        }
        do {
            let xml = try UPnPXML.parse(request.body)
            guard let action = xml.child("Body")?.children.first else { return UPnPResponse(status: 400) }
            let service = request.path.hasPrefix("/cm/") ? UPnP.connection : request.path.hasPrefix("/avt/") ? UPnP.transport : UPnP.rendering
            var values: [(String, String)] = []
            if automatic, state == "PLAYING", let startedAt {
                position = Date().timeIntervalSince(startedAt)
                if position >= trackDuration { position = 0; state = "STOPPED" }
            }
            switch action.name {
            case "GetProtocolInfo": values = [("Source", ""), ("Sink", "http-get:*:audio/flac:*,http-get:*:*:*")]
            case "SetAVTransportURI":
                if rejectURI { return .xml(UPnP.fault(UPnP.Fault(code: 714, text: "Unsupported resource")), status: 500) }
                uri = action.value("CurrentURI"); position = 0; state = "STOPPED"
                let didl = try UPnPXML.parse(Data(action.value("CurrentURIMetaData").utf8))
                guard didl.descendants("res").first?.text == uri else { return UPnPResponse(status: 400) }
            case "Play":
                if rejectPlay { return .xml(UPnP.fault(UPnP.Fault(code: 714, text: "Unsupported resource")), status: 500) }
                guard let url = URL(string: uri) else { return UPnPResponse(status: 400) }
                var pull = URLRequest(url: url); pull.setValue("bytes=0-15", forHTTPHeaderField: "Range")
                let result = try await UPnPClient.request(pull)
                guard result.1.statusCode == 206 else { return UPnPResponse(status: 500) }
                pulled = result.0; state = "PLAYING"; starts += 1
                startedAt = Date().addingTimeInterval(-position)
            case "Pause": state = "PAUSED_PLAYBACK"
            case "Stop":
                stopRequests += 1
                try await Task.sleep(for: stopDelay)
                stopReplies += 1
                state = "STOPPED"
            case "Seek": position = UPnP.seconds(action.value("Target")) ?? 0
            case "GetTransportInfo":
                transportRequests += 1
                values = [("CurrentTransportState", state), ("CurrentTransportStatus", "OK"), ("CurrentSpeed", "1")]
                try await Task.sleep(for: transportDelay)
            case "GetPositionInfo":
                polls += 1
                values = [("Track", "1"), ("TrackDuration", UPnP.time(trackDuration)), ("TrackMetaData", ""), ("TrackURI", uri),
                                               ("RelTime", UPnP.time(position)), ("AbsTime", "NOT_IMPLEMENTED"), ("RelCount", "-1"), ("AbsCount", "-1")]
            case "GetVolumeDBRange":
                values = [("MinValue", invalidVolumeDBRange ? "-32768" : "-15360"), ("MaxValue", "0")]
            case "GetVolumeDB":
                volumeDBRequests += 1
                if rejectVolumeDBQuery { return .xml(UPnP.fault(UPnP.Fault(code: 501, text: "Decibel query unavailable")), status: 500) }
                values = [("CurrentVolume", "\(volumeDB)")]
                try await Task.sleep(for: volumeDelay)
                volumeDBReplies += 1
            case "SetVolumeDB":
                guard let value = Int(action.value("DesiredVolume")), volumeDBStep != nil else {
                    return UPnPResponse(status: 400)
                }
                lastVolumeDBTarget = value
                volumeDB = min(0, max(-15360, Int((Double(value) / Double(actualVolumeDBStep)).rounded()) * actualVolumeDBStep))
            case "GetVolume":
                volumeRequests += 1
                if rejectVolumeQuery { return .xml(UPnP.fault(UPnP.Fault(code: 501, text: "Volume query unavailable")), status: 500) }
                values = [("CurrentVolume", "\(volume)")]
                try await Task.sleep(for: volumeDelay)
                volumeReplies += 1
            case "SetVolume":
                if rejectVolume { return .xml(UPnP.fault(UPnP.Fault(code: 501, text: "Volume unavailable")), status: 500) }
                volume = Int(action.value("DesiredVolume")) ?? 0
                if renderingChangesDuringCommands {
                    volume = 35
                    let response = try await notify("<Volume channel=\"Master\" val=\"35\"/>", service: "/rc/events")
                    guard response == 200 else { throw URLError(.badServerResponse) }
                }
            case "GetMute":
                muteRequests += 1
                values = [("CurrentMute", muteReply ?? (mute ? "1" : "0"))]
                try await Task.sleep(for: muteDelay)
            case "SetMute":
                mute = action.value("DesiredMute") == "1"
                if renderingChangesDuringCommands { mute = false }
                if muteEvents || renderingChangesDuringCommands {
                    let response = try await notify("<Mute channel=\"Master\" val=\"\(mute ? "1" : "0")\"/>", service: "/rc/events")
                    guard response == 200 else { throw URLError(.badServerResponse) }
                }
            default: return UPnPResponse(status: 500)
            }
            // Encode the fixture response independently of the production SOAP encoder.
            let body = "<s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\"><s:Body><u:\(action.name)Response xmlns:u=\"\(service)\">" +
                values.map { "<\($0.0)>\(UPnP.escape($0.1))</\($0.0)>" }.joined() +
                "</u:\(action.name)Response></s:Body></s:Envelope>"
            return .xml(Data(body.utf8))
        } catch { return .xml(UPnP.fault(UPnP.Fault(code: 501, text: error.localizedDescription)), status: 500) }
    }
}
