import XCTest
@testable import Muse

final class PCMRateMatchTests: XCTestCase {
    @MainActor func testDSDConversionRatePriorityAndFallback() async throws {
        for accepted in [176_400.0, 88_200.0, 0.0] {
            var attempted: [Double] = []
            let failures = try await PCMRateMatch.preferDSDConversionRates { rate in
                attempted.append(rate)
                return rate == accepted ? nil : "未确认"
            }
            XCTAssertEqual(attempted, accepted == 176_400 ? [176_400] : [176_400, 88_200])
            XCTAssertEqual(failures.count, accepted == 0 ? 2 : attempted.count - 1)
        }
    }
    @MainActor func testSwitchBothDirectionsWaitsForDeviceReadback() async throws {
        var actual = 44_100.0
        for target in [192_000.0, 44_100.0] {
            var requests = 0, waits = 0
            let note = try await PCMRateMatch.negotiate(rate: target, current: { actual }, supports: { true },
                request: { requests += 1 }, wait: { waits += 1; if waits == 2 { actual = target } })
            XCTAssertNil(note); XCTAssertEqual(requests, 1); XCTAssertEqual(waits, 2)
            XCTAssertEqual(actual, target)
        }
    }

    @MainActor func testNoWriteForMatchedOrUnsupportedRate() async throws {
        for target in [48_000.0, 192_000.0] {
            let note = try await PCMRateMatch.negotiate(rate: target, current: { 48_000 },
                supports: { false }, request: { XCTFail("Unexpected hardware write") },
                wait: { XCTFail("Unexpected wait") })
            XCTAssertEqual(note == nil, target == 48_000)
        }
    }

    @MainActor func testRejectedOrUnconfirmedWriteFallsBack() async throws {
        for rejected in [true, false] {
            var waits = 0
            let note = try await PCMRateMatch.negotiate(rate: 192_000, current: { 44_100 },
                supports: { true }, request: { if rejected { throw MuseError.message("busy") } },
                wait: { waits += 1 })
            XCTAssertNotNil(note); XCTAssertEqual(waits, rejected ? 0 : 20)
        }
    }

    func testPrequeueOnlyWhenNoRateTransitionIsNeeded() {
        XCTAssertFalse(PCMRateMatch.canPrequeue(current: 192000, next: 44100, matching: true))
        XCTAssertTrue(PCMRateMatch.canPrequeue(current: 192000, next: 192000, matching: true))
        XCTAssertTrue(PCMRateMatch.canPrequeue(current: 192000, next: 44100, matching: false))
    }
}
