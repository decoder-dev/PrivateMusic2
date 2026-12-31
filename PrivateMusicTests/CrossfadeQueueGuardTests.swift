import XCTest
@testable import PrivateMusic

final class CrossfadeQueueGuardTests: XCTestCase {
    func testCommitRequiresSameCurrentUpcomingIdentityAndPosition() {
        XCTAssertTrue(CrossfadeQueueGuard.targetMatches(capturedIndex: 2, capturedID: "old", currentIndex: 2, currentID: "old"))
        XCTAssertFalse(CrossfadeQueueGuard.targetMatches(capturedIndex: 2, capturedID: "old", currentIndex: 2, currentID: "new"))
        XCTAssertFalse(CrossfadeQueueGuard.targetMatches(capturedIndex: 2, capturedID: "old", currentIndex: 3, currentID: "old"))
        XCTAssertFalse(CrossfadeQueueGuard.targetMatches(capturedIndex: 2, capturedID: "old", currentIndex: nil, currentID: nil))
    }

    func testSoftPauseRemembersCompletionOnlyForCurrentIntendedTrack() {
        XCTAssertEqual(CrossfadeQueueGuard.pendingCompletionOnSoftPause(currentID: "a", previousPendingID: nil, outgoingEnded: true, playbackIntended: true), "a")
        XCTAssertEqual(CrossfadeQueueGuard.pendingCompletionOnSoftPause(currentID: "a", previousPendingID: "a", outgoingEnded: false, playbackIntended: true), "a")
        XCTAssertNil(CrossfadeQueueGuard.pendingCompletionOnSoftPause(currentID: "b", previousPendingID: "a", outgoingEnded: false, playbackIntended: true))
        XCTAssertNil(CrossfadeQueueGuard.pendingCompletionOnSoftPause(currentID: "a", previousPendingID: "a", outgoingEnded: true, playbackIntended: false))
    }

    func testFinishingOutgoingDuringCancellationDoesNotOverridePauseOrInterruption() {
        XCTAssertTrue(CrossfadeQueueGuard.shouldAdvanceAfterCancellation(outgoingEnded: true, isPlaying: true,
                                                                        playbackIntended: true, isInterrupted: false))
        XCTAssertFalse(CrossfadeQueueGuard.shouldAdvanceAfterCancellation(outgoingEnded: false, isPlaying: true,
                                                                         playbackIntended: true, isInterrupted: false))
        XCTAssertFalse(CrossfadeQueueGuard.shouldAdvanceAfterCancellation(outgoingEnded: true, isPlaying: false,
                                                                         playbackIntended: false, isInterrupted: false))
        XCTAssertFalse(CrossfadeQueueGuard.shouldAdvanceAfterCancellation(outgoingEnded: true, isPlaying: true,
                                                                         playbackIntended: true, isInterrupted: true))
    }
}
