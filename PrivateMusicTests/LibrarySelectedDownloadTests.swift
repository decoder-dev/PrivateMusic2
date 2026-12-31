import XCTest
@testable import PrivateMusic

@MainActor
final class LibrarySelectedDownloadTests: XCTestCase {
    func testPreparedSelectionContainsOnlyUniqueRemoteMetadataAndNoCursor() throws {
        let local = Track(trackID: 0, ownerID: 0, title: "Local", artist: "Example",
                          duration: 60, streamURL: nil, artworkURL: nil, localFileID: UUID())
        let invalid = track(0)
        let source = [track(3), track(1), track(3), local, invalid]
        let snapshot = try XCTUnwrap(LibraryDownloadSnapshot.selected(source))

        XCTAssertEqual(snapshot.pending.map(\.trackID), [3, 1])
        XCTAssertTrue(snapshot.pending.allSatisfy { $0.streamURL == nil && $0.artworkURL == nil })
        XCTAssertTrue(snapshot.pending.allSatisfy { $0.accessKey == "synthetic-track-key" })
        XCTAssertNil(snapshot.nextOffset)
        XCTAssertEqual(snapshot.total, 2)
        XCTAssertEqual(snapshot.completed, 0)
        XCTAssertTrue(snapshot.wifiOnly)
        XCTAssertTrue(snapshot.isSelection)
        XCTAssertFalse(snapshot.finished)
    }

    func testPreparationPersistsWithoutStartingAndRestoresPerAccount() throws {
        let directory = tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let job = LibraryDownloadJob(directory: directory)
        job.configure(accountID: 10)
        try job.prepareSelection([track(2), track(1)], accountID: 10)
        XCTAssertTrue(job.hasJob)
        XCTAssertFalse(job.running)

        let restored = LibraryDownloadJob(directory: directory)
        restored.configure(accountID: 11)
        XCTAssertFalse(restored.hasJob)
        restored.configure(accountID: 10)
        XCTAssertTrue(restored.hasJob)
        XCTAssertTrue(restored.snapshot.isSelection)
        XCTAssertNil(restored.snapshot.nextOffset)
        XCTAssertEqual(restored.snapshot.pending.map(\.trackID), [2, 1])
        XCTAssertFalse(restored.running)
    }

    func testPausedSelectionCannotBeReplacedByAnotherSelection() throws {
        let directory = tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let job = LibraryDownloadJob(directory: directory)
        job.configure(accountID: 10)
        try job.prepareSelection([track(1)], accountID: 10)
        let manifest = directory.appendingPathComponent("10.json")
        let bytes = try Data(contentsOf: manifest)

        XCTAssertThrowsError(try job.prepareSelection([track(3)], accountID: 10)) { error in
            XCTAssertEqual(error as? LibraryDownloadSelectionError, .existingJob)
        }
        XCTAssertEqual(job.snapshot.pending.map(\.trackID), [1])
        XCTAssertEqual(try Data(contentsOf: manifest), bytes)
    }

    func testPausedLegacyLibraryQueueIsPreserved() throws {
        let directory = tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let manifest = directory.appendingPathComponent("10.json")
        // Schema used before selected downloads: no scope field.
        let legacy = Data(#"{"pending":[],"nextOffset":100,"completed":90,"total":700,"wifiOnly":false}"#.utf8)
        try legacy.write(to: manifest)

        let job = LibraryDownloadJob(directory: directory)
        job.configure(accountID: 10)
        XCTAssertFalse(job.snapshot.isSelection)
        XCTAssertFalse(job.running)
        XCTAssertThrowsError(try job.prepareSelection([track(2)], accountID: 10)) { error in
            XCTAssertEqual(error as? LibraryDownloadSelectionError, .existingJob)
        }
        XCTAssertEqual(job.snapshot.nextOffset, 100)
        XCTAssertEqual(job.snapshot.completed, 90)
        XCTAssertEqual(try Data(contentsOf: manifest), legacy)
    }

    func testWrongAccountAndEmptySelectionDoNotCreateJob() throws {
        let directory = tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let job = LibraryDownloadJob(directory: directory)
        job.configure(accountID: 10)

        XCTAssertThrowsError(try job.prepareSelection([track(1)], accountID: 11)) { error in
            XCTAssertEqual(error as? LibraryDownloadSelectionError, .accountUnavailable)
        }
        XCTAssertThrowsError(try job.prepareSelection([], accountID: 10)) { error in
            XCTAssertEqual(error as? LibraryDownloadSelectionError, .noTracks)
        }
        XCTAssertFalse(job.hasJob)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("10.json").path))
    }

    func testPersistenceFailureDoesNotPublishSelection() throws {
        let directory = tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        // A regular file in place of the directory makes the atomic write fail.
        try Data([1]).write(to: directory)
        let job = LibraryDownloadJob(directory: directory)
        job.configure(accountID: 10)

        XCTAssertThrowsError(try job.prepareSelection([track(1)], accountID: 10))
        XCTAssertFalse(job.hasJob)
        XCTAssertFalse(job.snapshot.isSelection)
        XCTAssertFalse(job.running)
    }

    func testSelectedNetworkPolicyRequiresWiFiOrWiredAndRejectsConstrainedPaths() {
        typealias Policy = LibraryDownloadNetworkPolicy
        XCTAssertNil(Policy.block(state: .online, transport: .wifi, wifiOnly: true, selection: true))
        XCTAssertNil(Policy.block(state: .online, transport: .wired, wifiOnly: true, selection: true))
        XCTAssertEqual(Policy.block(state: .online, transport: .cellular, wifiOnly: false, selection: true), .wifiRequired)
        XCTAssertEqual(Policy.block(state: .constrained, transport: .wifi, wifiOnly: true, selection: true), .constrained)
        XCTAssertEqual(Policy.block(state: .offline, transport: .unavailable, wifiOnly: true, selection: true), .offline)
        XCTAssertNil(Policy.block(state: .constrained, transport: .cellular, wifiOnly: false, selection: false))
    }

    private func tempDirectory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }

    private func track(_ id: Int) -> Track {
        Track(
            trackID: id, ownerID: 10, title: "Synthetic \(id)", artist: "Example",
            duration: 180, streamURL: URL(string: "https://example.invalid/mock")!,
            artworkURL: URL(string: "https://example.invalid/artwork")!, accessKey: "synthetic-track-key"
        )
    }
}
