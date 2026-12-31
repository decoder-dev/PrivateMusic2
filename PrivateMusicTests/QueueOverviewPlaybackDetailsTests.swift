import XCTest
@testable import PrivateMusic

final class QueueOverviewPlaybackDetailsTests: XCTestCase {
    func testOverviewUsesLoadedQueueAndOnlyUpcomingDurations() {
        let overview = QueuePresentationPolicy.overview(durations: [10, 20, 30, 40], currentIndex: 1)
        XCTAssertEqual(overview, QueueOverview(
            loadedCount: 4, currentPosition: 2, earlierCount: 1,
            upcomingCount: 2, upcomingDuration: 70
        ))
        XCTAssertEqual(QueuePresentationPolicy.earlierOffsets(queueCount: 4, currentIndex: 1), [0])
        XCTAssertEqual(QueuePresentationPolicy.upcomingOffsets(queueCount: 4, currentIndex: 1), [2, 3])
    }

    func testLastTrackAndEmptyQueueHaveNoUpcomingDuration() {
        XCTAssertEqual(QueuePresentationPolicy.overview(durations: [10], currentIndex: 0), QueueOverview(
            loadedCount: 1, currentPosition: 1, earlierCount: 0, upcomingCount: 0, upcomingDuration: 0
        ))
        XCTAssertEqual(QueuePresentationPolicy.overview(durations: [], currentIndex: nil), QueueOverview(
            loadedCount: 0, currentPosition: nil, earlierCount: 0, upcomingCount: 0, upcomingDuration: 0
        ))
    }

    func testInvalidPositionShowsLoadedTracksAsUpcomingWithoutPlayingOrEarlier() {
        for index in [nil, -1, 2, Int.max] as [Int?] {
            let overview = QueuePresentationPolicy.overview(durations: [10, 20], currentIndex: index)
            XCTAssertEqual(overview, QueueOverview(
                loadedCount: 2, currentPosition: nil, earlierCount: 0, upcomingCount: 2, upcomingDuration: 30
            ))
            XCTAssertTrue(QueuePresentationPolicy.earlierOffsets(queueCount: 2, currentIndex: index).isEmpty)
        }
    }

    func testUnknownAndOverflowingUpcomingDurationsAreNotReportedAsPartialSum() {
        for invalid in [0, -1, .nan, .infinity, Double(Int.max)] as [TimeInterval] {
            XCTAssertNil(QueuePresentationPolicy.overview(durations: [5, 10, invalid], currentIndex: 0).upcomingDuration)
        }
        XCTAssertEqual(QueuePresentationPolicy.overview(durations: [.nan, 10], currentIndex: 0).upcomingDuration, 10)
        XCTAssertNil(QueuePresentationPolicy.overview(
            durations: [Double(Int.max) / 2, Double(Int.max) / 2], currentIndex: nil
        ).upcomingDuration)
    }

    func testPlaybackDetailsRejectMediaFromOtherOrNotReadyTracks() {
        XCTAssertTrue(PlaybackDetailsPolicy.canReadMedia(
            requestedTrackID: "a", currentTrackID: "a", loadedTrackID: "a", itemIsReady: true
        ))
        XCTAssertFalse(PlaybackDetailsPolicy.canReadMedia(
            requestedTrackID: "a", currentTrackID: "b", loadedTrackID: "a", itemIsReady: true
        ))
        XCTAssertFalse(PlaybackDetailsPolicy.canReadMedia(
            requestedTrackID: "a", currentTrackID: "a", loadedTrackID: "b", itemIsReady: true
        ))
        XCTAssertFalse(PlaybackDetailsPolicy.canReadMedia(
            requestedTrackID: "a", currentTrackID: "a", loadedTrackID: "a", itemIsReady: false
        ))
    }

    func testBitrateUsesFiniteReportedAudioRateOnly() {
        XCTAssertEqual(PlaybackDetailsPolicy.audioBitrateKbps(192_500), 193)
        for invalid in [0, -1, .nan, .infinity, 100, Double.greatestFiniteMagnitude] as [Double] {
            XCTAssertNil(PlaybackDetailsPolicy.audioBitrateKbps(invalid))
        }
        XCTAssertNil(PlaybackDetailsPolicy.duration(.nan))
        XCTAssertNil(PlaybackDetailsPolicy.duration(0))
        XCTAssertEqual(PlaybackDetailsPolicy.duration(120), 120)
    }
}
