import XCTest
import CoreAudio
@testable import Muse

final class PCMRateMatchTests: XCTestCase {
    func testDACRateRangesIncludeExactUnusualSourceAndDiscreteRates() {
        let ranges = [AudioValueRange(mMinimum: 44100, mMaximum: 48000),
                      AudioValueRange(mMinimum: 96000, mMaximum: 96000)]
        XCTAssertEqual(PCMRateMatch.networkRates(ranges: ranges, source: 46000), [44100, 46000, 48000, 96000])
        XCTAssertEqual(PCMRateMatch.networkRates(ranges: ranges, source: 192000), [44100, 48000, 96000])
        XCTAssertTrue(PCMRateMatch.networkRates(ranges: [], source: 44100).isEmpty)
    }

    @MainActor func testServerAndDeviceConversionsAreIndependent() {
        XCTAssertNil(PCMRateMatch.serverDetail(source: 96_000, dsd: false, input: 96_000))
        XCTAssertEqual(PCMRateMatch.serverDetail(source: 192_000, dsd: false, input: 96_000),
                       .lines([.key("rate.serverSRC", .literal("192.0"), .literal("96.0"))]))
        XCTAssertNil(PCMRateMatch.networkDetail(input: 96_000, output: 96_000, matching: true, note: nil))
        let dsd = L10n.Message.key("rate.serverDSD", .literal("88.2"))
        XCTAssertEqual(PCMRateMatch.serverDetail(source: 2_822_400, dsd: true, input: 88_200), .lines([dsd]))
        XCTAssertEqual(PCMRateMatch.serverDetail(source: 2_822_400, dsd: true, input: 48_000),
                       .lines([dsd, .key("rate.serverSRC", .literal("88.2"), .literal("48.0"))]))
        XCTAssertEqual(PCMRateMatch.serverDetail(source: 2_822_400, dsd: true, input: 48_000, directDSD: true),
                       .lines([.key("rate.serverDSD", .literal("48.0"))]))
    }

    @MainActor func testNetworkRateDetailUsesDeviceReadback() {
        XCTAssertNil(PCMRateMatch.networkDetail(input: 96_000, output: 96_000, matching: true, note: "timeout"))
        let fallback = PCMRateMatch.networkDetail(input: 96_000, output: 44_100, matching: true, note: "unsupported")
        XCTAssertEqual(fallback?.text, "SRC: 96.0 → 44.1 kHz\nunsupported")
        XCTAssertEqual(PCMRateMatch.networkDetail(input: 96_000, output: nil, matching: true, note: nil), .key("rate.unknown"))
    }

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
