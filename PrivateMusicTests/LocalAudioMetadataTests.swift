import XCTest
@testable import PrivateMusic

@MainActor
final class LocalAudioMetadataTests: XCTestCase {
    func testMetadataEditPreservesIdentityBytesOrderAndSurvivesRelaunch() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let library = LocalAudioLibrary(directory: fixture.directory)
        let original = fixture.entries[0]
        let originalTrack = try XCTUnwrap(library.tracks.first)
        let originalURL = try XCTUnwrap(library.localURL(for: originalTrack))
        let originalBytes = try Data(contentsOf: originalURL)
        let artworkURL = LocalAudioPaths.artworkURL(for: original.id, in: fixture.directory)
        let artworkBytes = try Data(contentsOf: artworkURL)

        try library.updateMetadata(id: original.id, draft: .init(
            title: "  Renamed track  ", artist: "  New artist\n", album: " New album "
        ))
        let edited = try XCTUnwrap(library.entries.first)
        let track = try XCTUnwrap(library.tracks.first)
        XCTAssertEqual(library.entries.map(\.id), fixture.entries.map(\.id))
        XCTAssertEqual(edited.id, original.id)
        XCTAssertEqual(edited.filename, original.filename)
        XCTAssertEqual(edited.digest, original.digest)
        XCTAssertEqual(edited.duration, original.duration)
        XCTAssertEqual(edited.importedAt, original.importedAt)
        XCTAssertEqual(edited.hasArtwork, original.hasArtwork)
        XCTAssertEqual(track.id, originalTrack.id)
        XCTAssertEqual(track.title, "Renamed track")
        XCTAssertEqual(track.artist, "New artist")
        XCTAssertEqual(track.albumTitle, "New album")
        XCTAssertNil(track.streamURL)
        XCTAssertTrue(track.isLocal)
        XCTAssertEqual(track.artworkURL, originalTrack.artworkURL)
        XCTAssertEqual(library.localURL(for: track), originalURL)
        XCTAssertEqual(try Data(contentsOf: originalURL), originalBytes)
        XCTAssertEqual(try Data(contentsOf: artworkURL), artworkBytes)
        XCTAssertTrue(library.matchingEntries("original name").isEmpty)
        XCTAssertEqual(library.matchingEntries("new artist").map(\.id), [original.id])
        XCTAssertEqual(library.matchingEntries("  new album ").map(\.id), [original.id])
        // A pre-existing queue value is a snapshot, not mutated in place.
        XCTAssertEqual(originalTrack.title, "Original name")

        let restored = LocalAudioLibrary(directory: fixture.directory)
        XCTAssertEqual(restored.tracks.first?.id, originalTrack.id)
        XCTAssertEqual(restored.tracks.first?.title, "Renamed track")
        XCTAssertEqual(restored.tracks.first?.albumTitle, "New album")
        XCTAssertEqual(restored.entries.map(\.id), fixture.entries.map(\.id))
        try restored.updateMetadata(id: original.id, draft: .init(title: "Renamed track", artist: "New artist", album: " \n "))
        XCTAssertNil(restored.entries.first?.album)
        XCTAssertNil(LocalAudioLibrary(directory: fixture.directory).entries.first?.album)
    }

    func testCancelledDraftAndInvalidValuesDoNotChangeManifest() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let library = LocalAudioLibrary(directory: fixture.directory)
        let original = fixture.entries[0]
        let originalIndex = try Data(contentsOf: fixture.index)
        var cancelled = LocalAudioMetadataDraft(entry: original)
        cancelled.title = "Not saved"
        XCTAssertEqual(library.entries.first?.title, original.title)
        XCTAssertEqual(try Data(contentsOf: fixture.index), originalIndex)
        for draft in [
            LocalAudioMetadataDraft(title: "   ", artist: "Artist"),
            LocalAudioMetadataDraft(title: "Title", artist: " \n ")
        ] {
            XCTAssertThrowsError(try library.updateMetadata(id: original.id, draft: draft)) {
                XCTAssertEqual($0 as? LocalAudioMetadataError, .requiredFields)
            }
        }
        let oversize = String(repeating: "a", count: LocalAudioMetadataDraft.maximumLength + 1)
        let pathologicalGrapheme = "x" + String(repeating: "\u{0301}", count: 4_001)
        for draft in [
            LocalAudioMetadataDraft(title: oversize, artist: "Artist"),
            LocalAudioMetadataDraft(title: "Title", artist: oversize),
            LocalAudioMetadataDraft(title: "Title", artist: "Artist", album: oversize),
            LocalAudioMetadataDraft(title: pathologicalGrapheme, artist: "Artist")
        ] {
            XCTAssertThrowsError(try library.updateMetadata(id: original.id, draft: draft)) {
                XCTAssertEqual($0 as? LocalAudioMetadataError, .tooLong)
            }
        }
        XCTAssertEqual(library.entries.first?.title, original.title)
        XCTAssertEqual(try Data(contentsOf: fixture.index), originalIndex)
        let atLimit = String(repeating: "ю", count: LocalAudioMetadataDraft.maximumLength)
        try library.updateMetadata(id: original.id, draft: .init(title: atLimit, artist: "Artist"))
        XCTAssertEqual(library.entries.first?.title, atLimit)
    }

    func testUnknownAndMissingImportedFilesCannotBeEdited() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let library = LocalAudioLibrary(directory: fixture.directory)
        let original = fixture.entries[0]
        let draft = LocalAudioMetadataDraft(title: "Changed", artist: "Artist")
        let originalIndex = try Data(contentsOf: fixture.index)
        XCTAssertThrowsError(try library.updateMetadata(id: UUID(), draft: draft)) {
            XCTAssertEqual($0 as? LocalAudioMetadataError, .unavailable)
        }
        let path = fixture.directory.appendingPathComponent(original.filename)
        try FileManager.default.removeItem(at: path)
        XCTAssertThrowsError(try library.updateMetadata(id: original.id, draft: draft)) {
            XCTAssertEqual($0 as? LocalAudioMetadataError, .unavailable)
        }
        let target = fixture.directory.appendingPathComponent(fixture.entries[1].filename)
        try FileManager.default.createSymbolicLink(at: path, withDestinationURL: target)
        XCTAssertThrowsError(try library.updateMetadata(id: original.id, draft: draft)) {
            XCTAssertEqual($0 as? LocalAudioMetadataError, .unavailable)
        }
        XCTAssertEqual(library.entries.first?.title, original.title)
        XCTAssertEqual(try Data(contentsOf: fixture.index), originalIndex)
    }

    func testFailedAtomicSaveLeavesVisibleMetadataUnchanged() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let library = LocalAudioLibrary(directory: fixture.directory)
        let original = fixture.entries[0]
        let originalIndex = try Data(contentsOf: fixture.index)
        let backup = fixture.directory.appendingPathComponent("backup.json")
        // A nonempty directory at the manifest path makes atomic replacement
        // fail, even on a runner with broader file permissions.
        try FileManager.default.moveItem(at: fixture.index, to: backup)
        try FileManager.default.createDirectory(at: fixture.index, withIntermediateDirectories: false)
        let sentinel = fixture.index.appendingPathComponent("sentinel")
        try Data("keep".utf8).write(to: sentinel)
        XCTAssertThrowsError(try library.updateMetadata(id: original.id, draft: .init(title: "Changed", artist: "Artist")))
        XCTAssertEqual(library.entries.first?.title, original.title)
        XCTAssertEqual(try Data(contentsOf: backup), originalIndex)
        XCTAssertEqual(try Data(contentsOf: sentinel), Data("keep".utf8))
    }

    private func makeFixture() throws -> (directory: URL, index: URL, entries: [LocalAudioEntry]) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("LocalMetadata-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var committed = false
        defer { if !committed { try? FileManager.default.removeItem(at: directory) } }
        let entries = ["Original name", "Other track"].enumerated().map { index, title in
            let id = UUID()
            return LocalAudioEntry(id: id, filename: id.uuidString + ".wav", title: title, artist: "Original artist",
                album: "Old album", duration: 1, digest: "fixture-\(index)", hasArtwork: index == 0,
                importedAt: Date(timeIntervalSince1970: TimeInterval(1_700_000_000 + index)))
        }
        for entry in entries {
            try silentWAV().write(to: directory.appendingPathComponent(entry.filename))
            if entry.hasArtwork {
                try Data("artwork fixture".utf8).write(to: LocalAudioPaths.artworkURL(for: entry.id, in: directory))
            }
        }
        let index = directory.appendingPathComponent("index.json")
        try JSONEncoder().encode(entries).write(to: index)
        committed = true
        return (directory, index, entries)
    }

    private func silentWAV() -> Data {
        let sampleCount: UInt32 = 8_000
        var data = Data("RIFF".utf8)
        func append<T: FixedWidthInteger>(_ value: T) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }
        append(36 + sampleCount * 2)
        data.append(Data("WAVEfmt ".utf8))
        append(UInt32(16)); append(UInt16(1)); append(UInt16(1)); append(UInt32(8_000))
        append(UInt32(16_000)); append(UInt16(2)); append(UInt16(16))
        data.append(Data("data".utf8)); append(sampleCount * 2)
        data.append(Data(repeating: 0, count: Int(sampleCount * 2)))
        return data
    }
}
