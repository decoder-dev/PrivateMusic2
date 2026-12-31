import XCTest
@testable import PrivateMusic

@MainActor
final class LibraryTrackDisplayPolicyTests: XCTestCase {
    func testDefaultOrderAndWhitespaceQueryLeaveServerOrderAndContinuationIntact() {
        let tracks = [track(3, title: "C"), track(1, title: "A"), track(2, title: "B")]
        let policy = LibraryTrackDisplayPolicy(query: " \n ")
        XCTAssertEqual(policy.visibleTracks(in: tracks).map(\.trackID), [3, 1, 2])
        XCTAssertTrue(policy.allowsContinuation)
        XCTAssertFalse(policy.requiresAllPages)
    }

    func testTitleSortUsesNaturalOrderAndStableTies() {
        let tracks = [
            track(1, title: "Song 10"),
            track(2, title: "Song 2"),
            track(3, title: "Song 2"),
            track(4, title: "Song 1")
        ]
        let policy = LibraryTrackDisplayPolicy(sortOrder: .title)
        XCTAssertEqual(policy.visibleTracks(in: tracks).map(\.trackID), [4, 2, 3, 1])
        XCTAssertEqual(tracks.map(\.trackID), [1, 2, 3, 4], "Source page order must stay unchanged")
    }

    func testSearchAndOfflineFilterAreIntersectedBeforeSorting() {
        let tracks = [
            track(1, title: "A", artist: "Encoder"),
            track(2, title: "B", artist: "Decoder Z"),
            track(3, title: "Decoder Demo", artist: "Alpha"),
            track(4, title: "C", artist: "Decoder A")
        ]
        let policy = LibraryTrackDisplayPolicy(query: " decoder ", sortOrder: .artist, downloadedOnly: true)
        let visible = policy.visibleTracks(in: tracks, availableOfflineIDs: Set([tracks[0].id, tracks[1].id, tracks[2].id]))

        XCTAssertEqual(visible.map(\.trackID), [3, 2])
        XCTAssertTrue(policy.requiresAllPages)
        XCTAssertFalse(policy.allowsContinuation)
    }

    func testDurationOrdersAreStableAndUnknownDurationsStayLast() {
        let tracks = [
            track(1, duration: 200),
            track(2, duration: 100),
            track(3, duration: 200),
            track(4, duration: 0),
            track(5, duration: .nan)
        ]
        let ascending = LibraryTrackDisplayPolicy(sortOrder: .shortest)
        let descending = LibraryTrackDisplayPolicy(sortOrder: .longest)

        XCTAssertEqual(ascending.visibleTracks(in: tracks).map(\.trackID), [2, 1, 3, 4, 5])
        XCTAssertEqual(descending.visibleTracks(in: tracks).map(\.trackID), [1, 3, 2, 4, 5])
    }

    func testEveryCustomPresentationDisablesUnsortedContinuation() {
        for order in LibraryTrackSortOrder.allCases where order != .library {
            let policy = LibraryTrackDisplayPolicy(sortOrder: order)
            XCTAssertTrue(policy.requiresAllPages)
            XCTAssertFalse(policy.allowsContinuation)
        }
        XCTAssertFalse(LibraryTrackDisplayPolicy(query: "a").allowsContinuation)
        XCTAssertFalse(LibraryTrackDisplayPolicy(downloadedOnly: true).allowsContinuation)
    }

    func testLatePageParticipatesInSortWithoutReorderingStoredPages() async {
        let model = TrackCollectionViewModel(source: .library)
        let first = track(1, title: "Z")
        let second = track(2, title: "A")
        let policy = LibraryTrackDisplayPolicy(sortOrder: .title)
        await model.load {
            MusicPage(items: [first], totalCount: 2, nextOffset: 1)
        }
        XCTAssertEqual(policy.visibleTracks(in: model.tracks).map(\.trackID), [1])
        await model.loadAllForSearch { offset in
            XCTAssertEqual(offset, 1)
            return MusicPage(items: [second, first], totalCount: 2, nextOffset: nil)
        }
        XCTAssertEqual(model.tracks.map(\.trackID), [1, 2])
        XCTAssertEqual(policy.visibleTracks(in: model.tracks).map(\.trackID), [2, 1])
        XCTAssertNil(model.nextPageOffset)
        XCTAssertFalse(policy.allowsContinuation)
    }

    func testOfflineFilterNeverFallsBackToTheUnfilteredLibrary() {
        let tracks = [track(1), track(2)]
        let policy = LibraryTrackDisplayPolicy(downloadedOnly: true)
        XCTAssertTrue(policy.visibleTracks(in: tracks).isEmpty)
        XCTAssertEqual(policy.visibleTracks(in: tracks, availableOfflineIDs: [tracks[1].id]).map(\.trackID), [2])
    }

    private func track(
        _ id: Int,
        title: String = "Sample track",
        artist: String = "Sample artist",
        duration: TimeInterval = 180
    ) -> Track {
        Track(
            trackID: id, ownerID: 10, title: title, artist: artist,
            duration: duration, streamURL: nil, artworkURL: nil
        )
    }
}
