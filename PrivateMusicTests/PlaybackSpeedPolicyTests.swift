import XCTest
@testable import PrivateMusic

final class PlaybackSpeedPolicyTests: XCTestCase {
    func testStoredSpeedIsFiniteBoundedAndUsesSupportedSteps() {
        XCTAssertEqual(PlaybackSpeedPolicy.normalize(.nan), 1)
        XCTAssertEqual(PlaybackSpeedPolicy.normalize(.infinity), 1)
        XCTAssertEqual(PlaybackSpeedPolicy.normalize(-Double.greatestFiniteMagnitude), 0.5)
        XCTAssertEqual(PlaybackSpeedPolicy.normalize(.greatestFiniteMagnitude), 2)
        XCTAssertEqual(PlaybackSpeedPolicy.normalize(1.38), 1.5)
        for rate in PlaybackSpeedPolicy.rates {
            XCTAssertEqual(PlaybackSpeedPolicy.normalize(rate), rate)
            XCTAssertTrue(PlaybackSpeedPolicy.acceptsRemoteRate(rate))
        }
        XCTAssertFalse(PlaybackSpeedPolicy.acceptsRemoteRate(1.1))
        XCTAssertFalse(PlaybackSpeedPolicy.acceptsRemoteRate(.nan))
        XCTAssertFalse(PlaybackSpeedPolicy.acceptsRemoteRate(0))
    }

    func testLiveRateNeverStartsAStoppedOrGatedEngine() {
        for mask in 0..<64 {
            let isPlaying = mask & 1 != 0
            let intended = mask & 2 != 0
            let engineActive = mask & 4 != 0
            let matching = mask & 8 != 0
            let interrupted = mask & 16 != 0
            let routeAllowed = mask & 32 != 0
            XCTAssertEqual(PlaybackSpeedPolicy.canApplyLiveRate(
                isPlaying: isPlaying, playbackIntended: intended, engineIsActive: engineActive,
                currentItemMatches: matching, isInterrupted: interrupted, automaticPlaybackAllowed: routeAllowed
            ), mask == 47)
        }
    }

    func testOverlapOnlyAtNormalSpeedAndWhenEnabled() {
        for rate in PlaybackSpeedPolicy.rates {
            XCTAssertEqual(PlaybackSpeedPolicy.allowsCrossfade(userEnabled: true, speed: rate), rate == 1)
            XCTAssertFalse(PlaybackSpeedPolicy.allowsCrossfade(userEnabled: false, speed: rate))
        }
    }

    func testRealListeningTimeFollowsActualRateRatherThanMediaClock() {
        XCTAssertEqual(PlaybackSpeedPolicy.listeningSeconds(mediaDelta: 1, actualRate: 2), 0.5)
        XCTAssertEqual(PlaybackSpeedPolicy.listeningSeconds(mediaDelta: 1, actualRate: 0.5), 2)
        XCTAssertEqual(PlaybackSpeedPolicy.listeningSeconds(mediaDelta: 2, actualRate: 1), 2)
        XCTAssertNil(PlaybackSpeedPolicy.listeningSeconds(mediaDelta: 1, actualRate: 0))
        XCTAssertNil(PlaybackSpeedPolicy.listeningSeconds(mediaDelta: .infinity, actualRate: 1))
        XCTAssertNil(PlaybackSpeedPolicy.listeningSeconds(mediaDelta: 1, actualRate: .nan))
        XCTAssertNil(PlaybackSpeedPolicy.listeningSeconds(mediaDelta: -1, actualRate: 1))
    }

    func testSystemTimelineUsesActualRateOnlyWhileAdvancing() {
        XCTAssertEqual(NowPlayingTimelinePolicy.rate(intendsPlayback: true, isAdvancing: true, playerRate: 1.5), 1.5)
        XCTAssertEqual(NowPlayingTimelinePolicy.rate(intendsPlayback: true, isAdvancing: false, playerRate: 1.5), 0)
        XCTAssertEqual(NowPlayingTimelinePolicy.rate(intendsPlayback: false, isAdvancing: true, playerRate: 2), 0)
    }

    func testWatchUsesRateAndPublishesRateChangesWithinTheSameBucket() {
        let date = Date(timeIntervalSince1970: 100)
        func state(rate: Double, playing: Bool = true, buffering: Bool = false) -> WatchRemoteState {
            WatchRemoteState(trackID: "1_2", title: "Synthetic", artist: "Fixture", artworkURL: nil,
                             isPlaying: playing, isBuffering: buffering, elapsed: 10, duration: 30,
                             playbackRate: rate, snapshotDate: date)
        }
        let fast = state(rate: 2)
        XCTAssertEqual(fast.displayedElapsed(at: date.addingTimeInterval(3)), 16)
        XCTAssertEqual(fast.displayedElapsed(at: date.addingTimeInterval(300)), 30)
        XCTAssertEqual(state(rate: 0.5).displayedElapsed(at: date.addingTimeInterval(4)), 12)
        XCTAssertEqual(state(rate: 2, playing: false).displayedElapsed(at: date.addingTimeInterval(4)), 10)
        XCTAssertEqual(state(rate: 2, buffering: true).displayedElapsed(at: date.addingTimeInterval(4)), 10)
        XCTAssertEqual(state(rate: 0).displayedElapsed(at: date.addingTimeInterval(4)), 10)
        XCTAssertEqual(state(rate: .nan).displayedElapsed(at: date.addingTimeInterval(4)), 10)
        XCTAssertNotEqual(fast, state(rate: 1.5))
        XCTAssertEqual(WatchRemoteState(context: fast.context), fast)
    }

    func testOldWatchStateWithoutRateStillInterpolatesNormally() throws {
        let date = Date(timeIntervalSince1970: 100)
        let oldState = WatchRemoteState(trackID: "1_2", title: "Fixture", artist: "Synthetic", artworkURL: nil,
                                        isPlaying: true, isBuffering: false, elapsed: 10, duration: 30,
                                        snapshotDate: date)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(oldState)) as? [String: Any])
        object.removeValue(forKey: "playbackRate")
        let legacy = try JSONDecoder().decode(WatchRemoteState.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertEqual(legacy.playbackRate, 1)
        XCTAssertEqual(legacy.displayedElapsed(at: date.addingTimeInterval(3)), 13)
    }
}
