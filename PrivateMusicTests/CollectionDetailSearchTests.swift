import XCTest
@testable import PrivateMusic

@MainActor
final class CollectionDetailSearchTests: XCTestCase {
    private func track(
        _ id: Int,
        ownerID: Int = 42,
        title: String = "Sample track",
        artist: String = "Sample artist",
        album: String? = nil
    ) -> Track {
        Track(trackID: id, ownerID: ownerID, title: title, artist: artist, albumTitle: album,
              duration: 180, streamURL: nil, artworkURL: nil)
    }

    private func page(_ tracks: [Track], next: Int?) -> MusicPage<Track> {
        MusicPage(items: tracks, totalCount: 100, nextOffset: next)
    }

    func testSearchMatchesMetadataAndPreservesCollectionOrder() async {
        let tracks = [
            track(1, title: "First", artist: "Example"),
            track(2, title: "Éxample", artist: "Other"),
            track(3, title: "Third", artist: "Other", album: "Example EP"),
            track(4, title: "Unrelated", artist: "Other")
        ]
        XCTAssertEqual(
            CollectionDetailSearchPolicy.matching(tracks, query: "  example  ").map(\.trackID),
            [1, 2, 3]
        )
        XCTAssertEqual(CollectionDetailSearchPolicy.matching(tracks, query: " \n "), tracks)
        XCTAssertFalse(CollectionDetailSearchPolicy.allowsContinuation(query: "example"))
        XCTAssertTrue(CollectionDetailSearchPolicy.allowsContinuation(query: "   "))
    }

    func testSearchScansEveryPageEvenWhenIntermediatePageHasNoMatches() async {
        let model = CollectionDetailTrackModel()
        let first = track(1)
        let sameTrackIDDifferentOwner = track(1, ownerID: 99)
        let late = track(3, title: "Needle")
        await model.load { self.page([first, first], next: 100) }
        var offsets: [Int] = []
        await model.loadAllForSearch { offset in
            offsets.append(offset)
            return offset == 100
                ? self.page([first, sameTrackIDDifferentOwner], next: 200)
                : self.page([late, late], next: nil)
        }
        XCTAssertEqual(offsets, [100, 200])
        XCTAssertEqual(model.tracks.map(\.id), [first.id, sameTrackIDDifferentOwner.id, late.id])
        XCTAssertEqual(CollectionDetailSearchPolicy.matching(model.tracks, query: "Needle"), [late])
        XCTAssertFalse(model.hasMorePages)
    }

    func testFailureRetainsMatchesAndRetryResumesAtSameCursor() async {
        let model = CollectionDetailTrackModel()
        let first = track(1, title: "Needle one")
        let second = track(2, title: "Needle two")
        await model.load { self.page([first], next: 100) }
        await model.loadAllForSearch { _ in throw URLError(.notConnectedToInternet) }
        XCTAssertEqual(model.tracks, [first])
        XCTAssertNotNil(model.paginationErrorMessage)
        XCTAssertTrue(model.hasMorePages)
        await model.loadAllForSearch { offset in
            XCTAssertEqual(offset, 100)
            return self.page([second], next: nil)
        }
        XCTAssertEqual(model.tracks, [first, second])
        XCTAssertNil(model.paginationErrorMessage)
        XCTAssertFalse(model.hasMorePages)
    }

    func testNonAdvancingPageStopsWithoutClaimingSearchComplete() async {
        let model = CollectionDetailTrackModel()
        await model.load { self.page([self.track(1)], next: 100) }
        var offsets: [Int] = []
        await model.loadAllForSearch { offset in
            offsets.append(offset)
            return self.page([self.track(2)], next: offset)
        }
        XCTAssertEqual(offsets, [100])
        XCTAssertTrue(model.hasMorePages)
        XCTAssertNotNil(model.paginationErrorMessage)
        XCTAssertEqual(model.tracks.map(\.trackID), [1, 2])
    }

    func testCancelledPageCannotCommitEvenIfOperationReturnsNormally() async {
        let model = CollectionDetailTrackModel()
        await model.load { self.page([self.track(1)], next: 100) }
        let task = Task {
            await model.loadAllForSearch { _ in
                withUnsafeCurrentTask { $0?.cancel() }
                return self.page([self.track(2)], next: nil)
            }
        }
        await task.value
        XCTAssertEqual(model.tracks.map(\.trackID), [1])
        XCTAssertTrue(model.hasMorePages)
        XCTAssertFalse(model.isLoadingMore)
        XCTAssertFalse(model.isScanningForSearch)
        XCTAssertNil(model.paginationErrorMessage)
    }

    func testRefreshSupersedesPageAndRejectsLateItems() async {
        let model = CollectionDetailTrackModel()
        await model.load { self.page([self.track(1)], next: 100) }
        await model.loadAllForSearch { _ in
            await model.load(force: true) { self.page([self.track(20)], next: nil) }
            return self.page([self.track(2)], next: nil)
        }
        XCTAssertEqual(model.tracks.map(\.trackID), [20])
        XCTAssertFalse(model.hasMorePages)
        XCTAssertFalse(model.isLoadingMore)
    }

    func testRemovalRewalksShiftedPagesAndRejectsLateItems() async {
        let model = CollectionDetailTrackModel()
        let removed = track(1)
        await model.load { self.page([removed, self.track(2)], next: 100) }
        await model.loadAllForSearch { _ in
            let succeeded = await model.remove(removed) {}
            XCTAssertTrue(succeeded)
            return self.page([self.track(999)], next: nil)
        }
        XCTAssertEqual(model.tracks.map(\.trackID), [2])
        await model.loadAllForSearch { offset in
            XCTAssertEqual(offset, 0)
            return self.page([removed, self.track(2), self.track(3)], next: nil)
        }
        XCTAssertEqual(model.tracks.map(\.trackID), [2, 3])
        XCTAssertFalse(model.hasMorePages)
    }
}
