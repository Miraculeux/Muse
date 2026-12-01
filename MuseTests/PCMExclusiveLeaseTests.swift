import XCTest
@testable import Muse

final class PCMExclusiveLeaseTests: XCTestCase {
    func testFreshTrackMustActuallyAdvanceAfterExclusiveStart() {
        let now = ContinuousClock.now
        var old = ExclusiveRenderStart(now: now)
        XCTAssertFalse(old.timedOut(position: 0, now: now))
        XCTAssertFalse(old.timedOut(position: 0.1, now: now.advanced(by: .milliseconds(200))))
        XCTAssertFalse(old.timedOut(position: 3, now: now.advanced(by: .seconds(3))))

        var next = ExclusiveRenderStart(now: now)
        XCTAssertFalse(next.timedOut(position: 41, now: now))
        XCTAssertFalse(next.timedOut(position: 41, now: now.advanced(by: .milliseconds(1999))))
        XCTAssertTrue(next.timedOut(position: 41, now: now.advanced(by: .seconds(2))))
    }

    @MainActor func testExclusiveDefaultsOnAndRemembersOptOut() throws {
        let suite = UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let model = MuseModel(preferences: prefs, activate: false)
        XCTAssertTrue(model.preferExclusivePCM)
        model.setPreferExclusivePCM(false)
        XCTAssertFalse(MuseModel(preferences: prefs, activate: false).preferExclusivePCM)
    }

    func testOwnsAndReleasesExactlyOnce() throws {
        var pid: pid_t = -1
        var writes = [pid_t]()
        let lease = try PCMExclusiveLease(owner: { pid }, setOwner: { pid = $0; writes.append($0) })
        XCTAssertTrue(lease.held)
        lease.release(); lease.release()
        XCTAssertEqual(writes, [getpid(), -1])
    }

    func testDoesNotStealOrReleaseAnotherLease() throws {
        for owner in [nil, getpid(), 42] as [pid_t?] {
            XCTAssertThrowsError(try PCMExclusiveLease(owner: { owner }, setOwner: { _ in XCTFail("unexpected write") }))
        }
        var pid: pid_t = -1
        let lease = try PCMExclusiveLease(owner: { pid }, setOwner: { pid = $0 })
        pid = 42
        XCTAssertFalse(lease.held)
        lease.release()
        XCTAssertEqual(pid, 42)
    }

    func testDriverMustConfirmAcquisition() {
        var writes = [pid_t]()
        XCTAssertThrowsError(try PCMExclusiveLease(owner: { -1 }, setOwner: { writes.append($0) }))
        XCTAssertEqual(writes, [getpid()])
    }
}
