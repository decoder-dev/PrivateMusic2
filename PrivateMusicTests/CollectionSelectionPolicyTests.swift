import XCTest
@testable import PrivateMusic

final class CollectionSelectionPolicyTests: XCTestCase {
    private func track(
        _ id: Int,
        ownerID: Int = 42,
        title: String = "Sample track",
        artist: String = "Sample artist",
        album: String? = nil,
        duration: Double = 180
    ) -> Track {
        Track(trackID: id, ownerID: ownerID, title: title, artist: artist, albumTitle: album,
              duration: duration, streamURL: nil, artworkURL: nil)
    }

    private func tracks(_ ids: [Int]) -> [Track] { ids.map { track($0) } }

    func testSelectionUsesDisplayedOrderNotTapOrderAndIgnoresHiddenItems() {
        let displayed = tracks([1, 2, 3])
        var selection = CollectionDetailSelection()
        selection.begin(accountRevision: 42)
        selection.toggle(displayed[2])
        selection.toggle(displayed[0])
        selection.toggle(track(99))
        XCTAssertEqual(selection.selectedTracks(in: displayed).map(\.trackID), [1, 3])
        selection.clear()
        XCTAssertFalse(selection.isActive)
        XCTAssertTrue(selection.selectedTracks(in: displayed).isEmpty)
    }

    func testSelectionAccountScopeCannotCrossARevision() {
        var selection = CollectionDetailSelection()
        selection.begin(accountRevision: 42)
        selection.toggle(track(1))
        XCTAssertTrue(selection.belongsToAccount(revision: 42))
        XCTAssertFalse(selection.belongsToAccount(revision: 43))
        selection.clear()
        XCTAssertFalse(selection.belongsToAccount(revision: 42))
        selection.begin(accountRevision: 43)
        XCTAssertTrue(selection.belongsToAccount(revision: 43))
        XCTAssertTrue(selection.selectedTracks(in: [track(1)]).isEmpty)
    }

    func testSelectAllIsOnlyCurrentResultsAndNewPageIsNotImplicitlySelected() {
        var selection = CollectionDetailSelection()
        let first = tracks([1, 2])
        selection.begin(accountRevision: 42)
        selection.toggleVisible(in: first)
        XCTAssertTrue(selection.allVisibleSelected(in: first))
        let extended = first + [track(3)]
        XCTAssertFalse(selection.allVisibleSelected(in: extended))
        XCTAssertEqual(selection.selectedTracks(in: extended).map(\.trackID), [1, 2])
        selection.toggleVisible(in: extended)
        XCTAssertEqual(selection.selectedTracks(in: extended).map(\.trackID), [1, 2, 3])
        selection.toggleVisible(in: extended)
        XCTAssertTrue(selection.selectedTracks(in: extended).isEmpty)
    }

    func testSelectionDeduplicatesStableIDsWithoutConfusingOwners() {
        var selection = CollectionDetailSelection()
        let first = track(1, ownerID: 42)
        let second = track(1, ownerID: 99)
        let visible = [first, first, second]
        selection.begin(accountRevision: 42)
        selection.toggleVisible(in: visible)
        XCTAssertEqual(selection.selectedTracks(in: visible).map(\.id), [first.id, second.id])
        selection.toggle(first)
        XCTAssertEqual(selection.selectedTracks(in: visible), [second])
    }

    func testNextPreservesCurrentAndPlayedPrefixAndDisplayedOrder() {
        let plan = CollectionSelectionQueuePolicy.planNext(
            queue: tracks([1, 2, 3, 4, 5]), currentIndex: 1,
            selected: tracks([5, 6, 5, 1, 2, 3]), upcomingLimit: 10
        )
        XCTAssertEqual(plan.queue.map(\.trackID), [1, 2, 5, 6, 3, 4])
        XCTAssertEqual(plan.promoted.map(\.trackID), [5, 6, 3])
        XCTAssertEqual(plan.queue[1].id, track(2).id)
    }

    func testCapacityOnlyAppliesToNewTracksAndDoesNotDiscardExistingUpcoming() {
        let plan = CollectionSelectionQueuePolicy.planNext(
            queue: tracks([1, 2, 3, 4]), currentIndex: 0,
            selected: tracks([5, 6, 4, 7, 2]), upcomingLimit: 4
        )
        XCTAssertEqual(plan.queue.map(\.trackID), [1, 5, 4, 2, 3])
        XCTAssertEqual(plan.promoted.map(\.trackID), [5, 4, 2])

        let alreadyFull = CollectionSelectionQueuePolicy.planNext(
            queue: tracks([1, 2, 3, 4]), currentIndex: 0,
            selected: tracks([5, 4, 3]), upcomingLimit: 2
        )
        XCTAssertEqual(alreadyFull.queue.map(\.trackID), [1, 4, 3, 2])
        XCTAssertEqual(alreadyFull.promoted.map(\.trackID), [4, 3])
    }

    func testNoActiveTrackIsNotAnImplicitPlaybackRequest() {
        for index: Int? in [nil, -1, 4] {
            let original = tracks([1, 2, 3])
            let plan = CollectionSelectionQueuePolicy.planNext(
                queue: original, currentIndex: index, selected: tracks([5, 4]), upcomingLimit: 80
            )
            XCTAssertEqual(plan.queue, original)
            XCTAssertTrue(plan.promoted.isEmpty)
        }
    }

    func testExistingUpcomingVersionOfTrackIsPreserved() {
        let existing = track(2, title: "Current queue metadata")
        let older = track(2, title: "Stale collection metadata")
        let plan = CollectionSelectionQueuePolicy.planNext(
            queue: [track(1), track(3), existing], currentIndex: 0,
            selected: [older], upcomingLimit: 80
        )
        XCTAssertEqual(plan.promoted, [existing])
        XCTAssertEqual(plan.queue, [track(1), existing, track(3)])
    }

    func testUnshuffleRetainsExplicitNextOrderAndRestoresUnrelatedOrder() {
        let source = tracks([1, 2, 3, 4, 5])
        let live = tracks([3, 5, 6, 1, 2, 4])
        let edited = CollectionSelectionQueuePolicy.restoringSourceOrder(
            liveQueue: live, sourceOrder: source,
            currentID: track(3).id, promoted: tracks([5, 6])
        )
        XCTAssertEqual(edited.map(\.trackID), [1, 2, 3, 5, 6, 4])
    }

    func testCollectionSortByTitleRetainsSearchAndStableTies() {
        let original = [
            track(1, title: "Zulu", artist: "Example"),
            track(2, title: "Alpha", artist: "Other", album: "Example"),
            track(3, title: "Alpha", artist: "Example"),
            track(4, title: "Aardvark", artist: "Unrelated")
        ]
        let policy = CollectionDetailDisplayPolicy(query: "example", sortOrder: .title)
        XCTAssertTrue(policy.requiresAllPages)
        XCTAssertFalse(policy.allowsContinuation)
        XCTAssertEqual(policy.visibleTracks(in: original).map(\.trackID), [2, 3, 1])
        let normal = CollectionDetailDisplayPolicy(query: "", sortOrder: .library)
        XCTAssertTrue(normal.allowsContinuation)
        XCTAssertEqual(normal.visibleTracks(in: original), original)
    }

    func testSortedDurationOrderIncludesLaterPagesAndUnknownsLast() {
        let policy = CollectionDetailDisplayPolicy(query: "", sortOrder: .longest)
        XCTAssertTrue(policy.requiresAllPages)
        XCTAssertFalse(policy.allowsContinuation)
        let original = [track(1, duration: 60), track(2, duration: 0), track(3, duration: 120)]
        XCTAssertEqual(policy.visibleTracks(in: original).map(\.trackID), [3, 1, 2])
    }
}
