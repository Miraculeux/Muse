import XCTest
@testable import Muse

final class RAATDiscoveryTests: XCTestCase {
    func testOnlyMatchingCompleteEndpointRepliesAreListed() throws {
        let fields = [("_tid", "test"), ("service_id", RAATDiscovery.service), ("tcp_port", "42000"),
                      ("unique_id", "abc"), ("model", "mini-i Pro 3"), ("vendor", "Matrix Audio")]
        let reply = packet("R", fields)
        func parse(_ bytes: [UInt8], _ tid: String = "test") -> RAATEndpoint? {
            RAATDiscovery.endpoint(bytes[...], tid: tid, address: "192.0.2.1")
        }
        let device = try XCTUnwrap(parse(reply))
        XCTAssertEqual(device.name, "Matrix Audio mini-i Pro 3")
        XCTAssertEqual(device.port, 42000)
        XCTAssertNil(parse(reply, "stale"))
        XCTAssertNil(parse(Array(reply.dropLast())))
        XCTAssertNil(parse(RAATDiscovery.query("test")))
    }

    @MainActor
    func testAnnouncementsUpdateCachedPortWithoutAQueryOrUniqueID() throws {
        let monitor = RAATMonitor()
        func announcement(_ port: String, _ service: String) -> RAATEndpoint? {
            let bytes = packet("Q", [("vendor", "Matrix Audio"), ("model", "mini-i Pro 3"),
                                     ("service_id", service), ("tcp_port", port)])
            return RAATDiscovery.endpoint(bytes[...], tid: nil, address: "192.0.2.1")
        }
        for port in ["35903", "35903", "42807"] {
            monitor.remember(try XCTUnwrap(announcement(port, RAATDiscovery.announcementService)))
        }
        XCTAssertEqual(monitor.endpoints.map(\.name), ["Matrix Audio mini-i Pro 3"])
        XCTAssertEqual(monitor.endpoints.map(\.port), [42807])
        XCTAssertNil(announcement("0", RAATDiscovery.announcementService))
        XCTAssertNil(announcement("42807", RAATDiscovery.service))
    }

    private func packet(_ type: String, _ fields: [(String, String)]) -> [UInt8] {
        var bytes = Array("SOOD\u{2}\(type)".utf8)
        for (key, value) in fields {
            bytes += [UInt8(key.utf8.count)] + key.utf8 + [0, UInt8(value.utf8.count)] + value.utf8
        }
        return bytes
    }

    func testListenerRecognizesMatrixMulticastReplyOutsideQueryTransaction() {
        let fields = [("_tid", "device-transaction"), ("unique_id", "endpoint"), ("tcp_port", "42807"),
                      ("service_id", RAATDiscovery.announcementService), ("model", "mini-i Pro 3")]
        let reply = packet("R", fields)
        XCTAssertEqual(RAATDiscovery.endpoint(reply[...], tid: nil, address: "192.0.2.1")?.port, 42807)
        XCTAssertNil(RAATDiscovery.endpoint(reply[...], tid: "other", address: "192.0.2.1"))
        XCTAssertNil(RAATDiscovery.endpoint(RAATDiscovery.query("other")[...], tid: nil, address: "192.0.2.1"))
    }
}
