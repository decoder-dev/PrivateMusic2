import XCTest
@testable import PrivateMusic

final class LocalLongFormSeekPolicyTests: XCTestCase {
    func testSkipIsOnlyOfferedForLongLocalAudio() {
        XCTAssertTrue(LocalLongFormSeekPolicy.offersSkip(isLocal: true, duration: 600))
        XCTAssertFalse(LocalLongFormSeekPolicy.offersSkip(isLocal: false, duration: 600))
        XCTAssertFalse(LocalLongFormSeekPolicy.offersSkip(isLocal: true, duration: 599))
        XCTAssertFalse(LocalLongFormSeekPolicy.offersSkip(isLocal: true, duration: .infinity))
    }

    func testSkipClampsToKnownDurationAndRejectsBadProgress() {
        XCTAssertEqual(LocalLongFormSeekPolicy.target(elapsed: 10, duration: 600, delta: -30), 0)
        XCTAssertEqual(LocalLongFormSeekPolicy.target(elapsed: 590, duration: 600, delta: 30), 600)
        XCTAssertEqual(LocalLongFormSeekPolicy.target(elapsed: 100, duration: 600, delta: 30), 130)
        XCTAssertNil(LocalLongFormSeekPolicy.target(elapsed: .nan, duration: 600, delta: 30))
        XCTAssertNil(LocalLongFormSeekPolicy.target(elapsed: 100, duration: 0, delta: 30))
    }
}
