import XCTest
@testable import Muse

final class EQCatalogTests: XCTestCase {
    private actor Service {
        var requests = [URLRequest]()
        var response = #"{"parametric_eq":{"preamp":-2.1,"filters":[{"type":"LOW_SHELF","fc":90,"gain":2,"q":0.8}]}}"#

        func setResponse(_ value: String) { response = value }
        func send(_ request: URLRequest) throws -> Data {
            requests.append(request)
            switch request.url?.path {
            case "/entries":
                return Data(#"{"Studio Example":[{"source":"Lab","rig":"A","form":"in-ear"},{"source":"Lab","rig":"B","form":"in-ear"},{"source":"Lab","rig":null,"form":"in-ear"}],"Sennheiser HD 660S2":[{"source":"Lab","rig":"B","form":"in-ear"}],"Sennheiser HD 660S":[{"source":"Lab","rig":"B","form":"in-ear"}],"No Target":[{"source":"Lab","rig":"A","form":"over-ear"}]}"#.utf8)
            case "/targets":
                return Data(#"[{"label":"Specific","compatible":[{"source":"Lab","form":"in-ear","rig":"B"}],"bassBoost":{"fc":100,"gain":2,"q":0.8}},{"label":"Both","compatible":[{"source":"Lab","form":"in-ear"}],"bassBoost":{"fc":105,"gain":1,"q":0.7}}]"#.utf8)
            case "/equalize": return Data(response.utf8)
            default: throw URLError(.badURL)
            }
        }
    }

    func testCompactModelNumberMatchesSpacedCatalogNameWithoutLosingGeneration() async throws {
        let service = Service(), client = EQCatalog.Client { try await service.send($0) }
        for query in ["hd660s2", "HD-660S2", "660s2 Sennheiser", "HD 660 S2"] {
            let matches = try await client.search(query)
            XCTAssertEqual(Set(matches.map(\.model)), ["Sennheiser HD 660S2"], query)
        }
    }

    func testSearchIsLocalKeepsDistinctVariantsAndPostsOnlySelection() async throws {
        let service = Service(), client = EQCatalog.Client { try await service.send($0) }
        let empty = try await client.search("  ")
        let initial = await service.requests
        XCTAssertTrue(empty.isEmpty)
        XCTAssertTrue(initial.isEmpty)
        let matches = try await client.search("eXAmple stu")
        XCTAssertEqual(matches.count, 4)
        XCTAssertEqual(Set(matches.map(\.id)).count, 4)
        let match = try XCTUnwrap(matches.first { $0.target == "Specific" })
        XCTAssertEqual(match.source, "Lab · B · in-ear")
        let absent = try await client.search("a private query")
        XCTAssertTrue(absent.isEmpty)
        do {
            _ = try await client.search("no target")
            XCTFail("A known model without compatible metadata must be reported.")
        } catch { }
        let eq = try await client.load(match)
        XCTAssertEqual(eq, HeadphoneEQ(preamp: -2.1, bands: [.init(kind: .lowShelf, frequency: 90, gain: 2, q: 0.8)]))
        let requests = await service.requests
        XCTAssertEqual(requests.count, 3)
        XCTAssertEqual(Set(requests.prefix(2).compactMap(\.url?.path)), ["/entries", "/targets"])
        XCTAssertTrue(requests.prefix(2).allSatisfy { $0.httpMethod == "GET" && $0.url?.query == nil && $0.httpBody == nil })
        let post = try XCTUnwrap(requests.last)
        XCTAssertEqual(post.httpMethod, "POST")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(post.httpBody)) as? [String: Any])
        XCTAssertEqual(body["name"] as? String, "Studio Example")
        XCTAssertEqual(body["source"] as? String, "Lab")
        XCTAssertEqual(body["rig"] as? String, "B")
        XCTAssertEqual(body["target"] as? String, "Specific")
        XCTAssertEqual(body["bass_boost_gain"] as? Double, 2)
        XCTAssertEqual(body["parametric_eq_config"] as? String, "8_PEAKING_WITH_SHELVES")
    }

    func testUnspecifiedRigUsesAPIKeyAndOnlyWildcardTargets() async throws {
        let service = Service(), client = EQCatalog.Client { try await service.send($0) }
        let matches = try await client.search("Studio").filter { $0.source == "Lab · in-ear" }
        XCTAssertEqual(matches.map(\.target), ["Both"])
        _ = try await client.load(XCTUnwrap(matches.first))
        let requests = await service.requests
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(requests.last?.httpBody)) as? [String: Any])
        XCTAssertEqual(body["rig"] as? String, "null")
    }

    func testLoadRejectsUnknownFiltersAndIncompleteResponse() async throws {
        let service = Service(), client = EQCatalog.Client { try await service.send($0) }
        let matches = try await client.search("studio")
        let match = try XCTUnwrap(matches.first)
        for response in ["{}", #"{"parametric_eq":{"preamp":0,"filters":[{"type":"NOTCH","fc":300,"q":1,"gain":-1}]}}"#] {
            await service.setResponse(response)
            do {
                _ = try await client.load(match)
                XCTFail("Unexpected response should not replace the user's EQ.")
            } catch { }
        }
    }

    func testAPOImportsWholeFileWithExplicitShelfCentersAndDisabledBand() throws {
        let eq = try EQCatalog.parse("\u{feff}# synthetic settings\r\nPreamp: -1.5 dB # headroom\r\nFilter 7: ON LSC Fc 86 Hz Gain 1 dB Q 0.8\r\nFilter: OFF PK Fc 612 Hz Gain -1.5 dB Q 1.7\r\nFilter 9: ON HSC Fc 8100 Hz Gain -2 dB Q 0.9")
        XCTAssertEqual(eq, .init(preamp: -1.5, bands: [
            .init(kind: .lowShelf, frequency: 86, gain: 1, q: 0.8),
            .init(kind: .peak, frequency: 612, gain: -1.5, q: 1.7, enabled: false),
            .init(kind: .highShelf, frequency: 8100, gain: -2, q: 0.9)
        ]))
    }

    func testAPORejectsTruncationAmbiguousAndUnsupportedDirectives() throws {
        let filter = "Filter: ON PK Fc 230 Hz Gain -2 dB Q 1"
        XCTAssertEqual(try EQCatalog.parse(filter).preamp, 0)
        for invalid in ["Channel: L", "Include: settings.txt", "Preamp: 1 dB\nPreamp: 2 dB",
                        "Filter: ON LS Fc 40 Hz Gain 1 dB Q 1", "Filter: OFF PK Fc 20 Hz Gain 0 dB Q nan",
                        "Filter: ON PK Fc 4 Hz Gain 0 dB Q 1", Array(repeating: filter, count: 10).joined(separator: "\n")] {
            XCTAssertThrowsError(try EQCatalog.parse(filter + "\n" + invalid))
        }
        XCTAssertThrowsError(try EQCatalog.parse("Preamp: -1 dB"))
    }

    func testAPOSizeLimitCountsUTF8Bytes() throws {
        let filter = "Filter: ON PK Fc 230 Hz Gain -2 dB Q 1\n#é"
        let text = filter + String(repeating: "a", count: 128 * 1024 - filter.utf8.count)
        XCTAssertEqual(try EQCatalog.parse(text).bands.count, 1)
        XCTAssertThrowsError(try EQCatalog.parse(text + "a"))
    }
}
