import Foundation
import XCTest
@testable import PrivateMusic

final class SleepTimerDeadlinePolicyTests: XCTestCase {
    func testExtendPreservesExactRemainingSeconds() throws {
        let now = Date(timeIntervalSince1970: 10_000)
        let current = now.addingTimeInterval(95.5)
        let next = try XCTUnwrap(SleepTimerDeadlinePolicy.extendedDeadline(current: current, now: now, addingMinutes: 10))
        XCTAssertEqual(next.timeIntervalSince(current), 600, accuracy: 0.001)
        XCTAssertEqual(SleepTimerDeadlinePolicy.displayMinutes(seconds: next.timeIntervalSince(now)), 12)
    }

    func testMissingExpiredAndInvalidExtensionsAreNoOps() {
        let now = Date(timeIntervalSince1970: 10_000)
        XCTAssertNil(SleepTimerDeadlinePolicy.extendedDeadline(current: nil, now: now, addingMinutes: 10))
        XCTAssertNil(SleepTimerDeadlinePolicy.extendedDeadline(current: now, now: now, addingMinutes: 10))
        XCTAssertNil(SleepTimerDeadlinePolicy.extendedDeadline(current: now.addingTimeInterval(-1), now: now, addingMinutes: 10))
        XCTAssertNil(SleepTimerDeadlinePolicy.extendedDeadline(current: now.addingTimeInterval(10), now: now, addingMinutes: 0))
    }

    func testBoundsAvoidIntegerOverflowAndLimitRemainingDuration() throws {
        let now = Date(timeIntervalSince1970: 10_000)
        XCTAssertEqual(SleepTimerDeadlinePolicy.deadline(afterMinutes: Int.max, now: now).timeIntervalSince(now), 480 * 60)
        XCTAssertEqual(SleepTimerDeadlinePolicy.deadline(afterMinutes: Int.min, now: now).timeIntervalSince(now), 60)
        let current = now.addingTimeInterval(480 * 60 - 10)
        let next = try XCTUnwrap(SleepTimerDeadlinePolicy.extendedDeadline(current: current, now: now, addingMinutes: Int.max))
        XCTAssertEqual(next.timeIntervalSince(now), 480 * 60)
        XCTAssertNil(SleepTimerDeadlinePolicy.extendedDeadline(current: next, now: now, addingMinutes: 10))
    }
}
