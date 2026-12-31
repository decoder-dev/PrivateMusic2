import XCTest
@testable import PrivateMusic

final class LibraryTrackSelectionTests: XCTestCase {
    func testEnteringAndExitingSelectionDoesNotRetainOldIDs() {
        var selection = LibraryTrackSelection()
        let context = makeContext()
        let visible = [track(1), track(2)]

        XCTAssertFalse(selection.isActive(in: context))
        selection.begin(in: context)
        selection.selectAll(visible: visible, in: context)
        XCTAssertTrue(selection.isActive(in: context))
        XCTAssertEqual(selection.selectedIDs.count, 2)

        selection.end()
        XCTAssertFalse(selection.isActive(in: context))
        XCTAssertTrue(selection.selectedIDs.isEmpty)
        selection.begin(in: context)
        XCTAssertTrue(selection.selectedTracks(visible: visible, in: context).isEmpty)
    }

    func testTapOrderDoesNotReplaceDisplayedOrderAndDuplicatesAreIgnored() {
        var selection = LibraryTrackSelection()
        let context = makeContext()
        let visible = [track(3), track(1), track(2), track(1)]
        selection.begin(in: context)
        selection.toggle("10_2", visible: visible, in: context)
        selection.toggle("10_1", visible: visible, in: context)
        selection.toggle("10_3", visible: visible, in: context)

        XCTAssertEqual(selection.selectedTracks(visible: visible, in: context).map(\.trackID), [3, 1, 2])
    }

    func testSelectAllIsASnapshotNotAnAutomaticSelectionOfFuturePages() {
        var selection = LibraryTrackSelection()
        let context = makeContext()
        selection.begin(in: context)
        selection.selectAll(visible: [track(1), track(2)], in: context)
        let nextPage = [track(1), track(2), track(3)]

        XCTAssertEqual(selection.selectedTracks(visible: nextPage, in: context).map(\.trackID), [1, 2])
        selection.selectAll(visible: nextPage, in: context)
        XCTAssertEqual(selection.selectedIDs.count, 3)
    }

    func testHiddenOrRemovedRowsCannotRemainSelectedOrReappearAsSelected() {
        var selection = LibraryTrackSelection()
        let context = makeContext()
        selection.begin(in: context)
        selection.selectAll(visible: [track(1), track(2)], in: context)
        selection.retainVisible(["10_1"], in: context)
        let visible = [track(1), track(2)]

        XCTAssertEqual(selection.selectedTracks(visible: visible, in: context).map(\.trackID), [1])
        selection.toggle("10_3", visible: visible, in: context)
        XCTAssertFalse(selection.selectedIDs.contains("10_3"))
        selection.toggle("10_1", visible: visible, in: context)
        XCTAssertTrue(selection.selectedIDs.isEmpty)
    }

    func testAccountQuerySortOfflineSectionAndShareContextChangesDismissSelection() {
        let base = makeContext()
        let contexts = [
            makeContext(accountRevision: 2),
            makeContext(query: "sample"),
            makeContext(sort: .artist),
            makeContext(downloadedOnly: true),
            makeContext(section: "tracks"),
            makeContext(sharingSession: true)
        ]
        for changed in contexts {
            var selection = LibraryTrackSelection()
            selection.begin(in: base)
            selection.selectAll(visible: [track(1)], in: base)
            // Even before the view receives its onChange callback, a stale
            // selection cannot queue the other scope.
            XCTAssertFalse(selection.isActive(in: changed))
            XCTAssertTrue(selection.selectedTracks(visible: [track(1)], in: changed).isEmpty)

            selection.dismissIfChanged(to: changed)
            XCTAssertTrue(selection.selectedIDs.isEmpty)
            XCTAssertFalse(selection.isActive(in: base))
        }
    }

    func testUnchangedContextAndDeselectAllKeepSelectionModeOpen() {
        var selection = LibraryTrackSelection()
        let context = makeContext()
        selection.begin(in: context)
        selection.selectAll(visible: [track(1)], in: context)
        selection.dismissIfChanged(to: context)
        XCTAssertEqual(selection.selectedIDs, ["10_1"])

        selection.clear(in: context)
        XCTAssertTrue(selection.isActive(in: context))
        XCTAssertTrue(selection.selectedIDs.isEmpty)
    }

    func testVisibleProjectionIsIntersectedAgainAtTimeOfAction() {
        var selection = LibraryTrackSelection()
        let context = makeContext()
        selection.begin(in: context)
        selection.selectAll(visible: [track(1), track(2), track(3)], in: context)

        // The user taps Queue as a refresh updates the visible results.
        XCTAssertEqual(selection.selectedTracks(visible: [track(3), track(1)], in: context).map(\.trackID), [3, 1])
    }

    private func makeContext(
        accountRevision: Int = 1,
        section: String = "all",
        query: String = "",
        sort: LibraryTrackSortOrder = .library,
        downloadedOnly: Bool = false,
        sharingSession: Bool = false
    ) -> LibraryTrackSelectionContext {
        LibraryTrackSelectionContext(
            accountRevision: accountRevision,
            section: section,
            display: LibraryTrackDisplayPolicy(query: query, sortOrder: sort, downloadedOnly: downloadedOnly),
            sharingSession: sharingSession
        )
    }

    private func track(_ id: Int) -> Track {
        Track(trackID: id, ownerID: 10, title: "Synthetic \(id)", artist: "Example",
              duration: 180, streamURL: nil, artworkURL: nil)
    }
}
