import XCTest
@testable import PrivateMusic

@MainActor
final class CollectionSelectionPlayerTests: XCTestCase {
    private func track(_ id: Int) -> Track {
        Track(trackID: id, ownerID: 1, title: "Sample \(id)", artist: "Artist",
              duration: 180, streamURL: nil, artworkURL: nil)
    }

    private func withPlayer(_ test: (AudioPlayer) -> Void) {
        let suite = "CollectionSelectionPlayerTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let player = AudioPlayer(
            settings: AppSettings(defaults: defaults),
            historyStore: ListeningHistoryStore(defaults: defaults),
            defaults: defaults
        )
        defer {
            player.stop()
            defaults.removePersistentDomain(forName: suite)
        }
        test(player)
    }

    func testBatchNextDoesNotStartPlaybackWithoutCurrentTrack() {
        withPlayer { player in
            XCTAssertEqual(player.enqueueCollectionNext([track(1), track(2)]), 0)
            XCTAssertTrue(player.queue.isEmpty)
            XCTAssertNil(player.currentTrack)
            XCTAssertFalse(player.isPlaying)
        }
    }

    func testBatchNextRetainsCurrentAndDoesNotResumePausedPlayback() {
        withPlayer { player in
            let original = (1...4).map { track($0) }
            player.play(original[1], in: original, source: .library)
            player.pause()
            XCTAssertEqual(player.enqueueCollectionNext([track(4), track(5), track(4), track(1)]), 2)
            XCTAssertEqual(player.currentTrack?.id, original[1].id)
            XCTAssertEqual(player.currentIndex, 1)
            XCTAssertEqual(player.queue.map(\.trackID), [1, 2, 4, 5, 3])
            XCTAssertFalse(player.isPlaying)
        }
    }

    func testBatchNextUsesCurrentQueueLimit() {
        withPlayer { player in
            let source = QueueSource.playlist(title: "Collection")
            let limit = LibraryQueuePolicy.upcomingLimit(for: source)
            let original = (1...(limit + 1)).map { track($0) }
            player.play(original[0], in: original, source: source)
            player.pause()
            let last = original.last!
            XCTAssertEqual(player.enqueueCollectionNext([track(limit + 2), last]), 1)
            XCTAssertEqual(player.queue.count, original.count)
            XCTAssertEqual(player.queue[1].id, last.id)
            XCTAssertEqual(player.currentTrack?.id, original[0].id)
        }
    }
}
