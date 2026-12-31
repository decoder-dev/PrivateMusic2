import XCTest
@testable import PrivateMusic

@MainActor
final class AudioPresetLibraryStoreTests: XCTestCase {
    func testSaveRenameApplySnapshotAndDeletePersistAcrossStoreInstances() async throws {
        try withDefaults { defaults in
            let source = try examplePreset()
            let first = AudioPresetLibraryStore(defaults: defaults)
            let saved = try first.save(title: "  Night 🎧  ", preset: source)
            XCTAssertEqual(saved.title, "Night 🎧")
            XCTAssertEqual(saved.preset, source)
            let second = AudioPresetLibraryStore(defaults: defaults)
            XCTAssertEqual(second.presets, [saved])
            XCTAssertEqual(second.preset(id: saved.id)?.preset, source)
            XCTAssertFalse(second.loadFailed)

            try second.rename(id: saved.id, title: "Night drive")
            let third = AudioPresetLibraryStore(defaults: defaults)
            XCTAssertEqual(third.presets.first?.title, "Night drive")
            XCTAssertEqual(third.presets.first?.id, saved.id)
            XCTAssertEqual(third.presets.first?.preset, source)
            try third.delete(id: saved.id)
            XCTAssertTrue(AudioPresetLibraryStore(defaults: defaults).presets.isEmpty)
        }
    }

    func testNamesAreBoundedUniqueAndFailuresNeverOverwrite() async throws {
        try withDefaults { defaults in
            let store = AudioPresetLibraryStore(defaults: defaults)
            let source = try examplePreset()
            let first = try store.save(title: "Rock", preset: source)
            let second = try store.save(title: "Jazz", preset: source)
            XCTAssertEqual(store.presets.map(\.id), [second.id, first.id])
            let originalData = defaults.data(forKey: AudioPresetLibraryStore.storageKey)
            for duplicate in ["rock", " Rock ", "ＲＯＣＫ"] {
                XCTAssertThrowsError(try store.save(title: duplicate, preset: source)) {
                    XCTAssertEqual($0 as? AudioPresetLibraryStore.Failure, .duplicateTitle)
                }
            }
            XCTAssertThrowsError(try store.rename(id: second.id, title: "ROCK")) {
                XCTAssertEqual($0 as? AudioPresetLibraryStore.Failure, .duplicateTitle)
            }
            for invalid in ["", "  ", "one\ntwo", "one\u{0000}two", String(repeating: "A", count: 65), String(repeating: "👩‍🚀", count: 64)] {
                XCTAssertThrowsError(try store.save(title: invalid, preset: source)) {
                    XCTAssertEqual($0 as? AudioPresetLibraryStore.Failure, .invalidTitle)
                }
            }
            XCTAssertEqual(defaults.data(forKey: AudioPresetLibraryStore.storageKey), originalData)
            XCTAssertEqual(store.presets, [second, first])
            // Renaming to a different capitalization of one's own name is valid.
            try store.rename(id: first.id, title: "ROCK")
            XCTAssertEqual(store.preset(id: first.id)?.title, "ROCK")
            XCTAssertEqual(store.preset(id: first.id)?.preset, source)
        }
    }

    func testCapacityIsBoundedAndDeletionFreesASlot() async throws {
        try withDefaults { defaults in
            let store = AudioPresetLibraryStore(defaults: defaults)
            let preset = try examplePreset()
            for index in 0..<AudioPresetLibraryStore.maximumPresets {
                try store.save(title: "Preset \(index)", preset: preset)
            }
            XCTAssertTrue(store.isFull)
            let before = defaults.data(forKey: AudioPresetLibraryStore.storageKey)
            XCTAssertThrowsError(try store.save(title: "extra", preset: preset)) {
                XCTAssertEqual($0 as? AudioPresetLibraryStore.Failure, .libraryFull)
            }
            XCTAssertEqual(defaults.data(forKey: AudioPresetLibraryStore.storageKey), before)
            XCTAssertLessThanOrEqual(try XCTUnwrap(before).count, AudioPresetLibraryStore.maximumStorageBytes)
            let last = try XCTUnwrap(store.presets.last)
            try store.delete(id: last.id)
            XCTAssertFalse(store.isFull)
            try store.save(title: "extra", preset: preset)
            XCTAssertEqual(AudioPresetLibraryStore(defaults: defaults).presets.count, AudioPresetLibraryStore.maximumPresets)
        }
    }

    func testCorruptOrNewerStorageIsNotOverwritten() async throws {
        try withDefaults { defaults in
            let values = [
                Data("not JSON".utf8),
                Data("{\"version\":2,\"presets\":[]}".utf8),
                Data(repeating: 0x20, count: AudioPresetLibraryStore.maximumStorageBytes + 1)
            ]
            for data in values {
                defaults.set(data, forKey: AudioPresetLibraryStore.storageKey)
                let store = AudioPresetLibraryStore(defaults: defaults)
                XCTAssertTrue(store.loadFailed)
                XCTAssertTrue(store.presets.isEmpty)
                XCTAssertThrowsError(try store.save(title: "Never overwrite", preset: examplePreset())) {
                    XCTAssertEqual($0 as? AudioPresetLibraryStore.Failure, .unreadableLibrary)
                }
                XCTAssertThrowsError(try store.rename(id: UUID(), title: "No"))
                XCTAssertThrowsError(try store.delete(id: UUID()))
                XCTAssertEqual(defaults.data(forKey: AudioPresetLibraryStore.storageKey), data)
            }
        }
    }

    func testDuplicateIdentityOrInvalidEmbeddedPresetRejectsEntireStoredSnapshot() async throws {
        try withDefaults { defaults in
            let store = AudioPresetLibraryStore(defaults: defaults)
            try store.save(title: "First", preset: examplePreset())
            try store.save(title: "Second", preset: examplePreset())
            let valid = try XCTUnwrap(defaults.data(forKey: AudioPresetLibraryStore.storageKey))
            let root = try XCTUnwrap(JSONSerialization.jsonObject(with: valid) as? [String: Any])
            let records = try XCTUnwrap(root["presets"] as? [[String: Any]])
            var duplicateID = records
            duplicateID[1]["id"] = duplicateID[0]["id"]
            var duplicateTitle = records
            duplicateTitle[1]["title"] = duplicateTitle[0]["title"]
            var invalidPreset = records
            var invalid = try XCTUnwrap(invalidPreset[0]["preset"] as? [String: Any])
            invalid["equalizerGains"] = [99]
            invalidPreset[0]["preset"] = invalid
            for modified in [duplicateID, duplicateTitle, invalidPreset] {
                var malformed = root
                malformed["presets"] = modified
                let data = try JSONSerialization.data(withJSONObject: malformed)
                defaults.set(data, forKey: AudioPresetLibraryStore.storageKey)
                let restored = AudioPresetLibraryStore(defaults: defaults)
                XCTAssertTrue(restored.loadFailed)
                XCTAssertTrue(restored.presets.isEmpty)
                XCTAssertEqual(defaults.data(forKey: AudioPresetLibraryStore.storageKey), data)
            }
        }
    }

    func testPortablePresetCanBeSavedWithoutAdditionalAccountOrPlaybackFields() async throws {
        try withDefaults { defaults in
            let source = try examplePreset()
            let decoded = try AudioSettingsPreset.decode(source.encoded())
            let store = AudioPresetLibraryStore(defaults: defaults)
            _ = try store.save(title: "Imported", preset: decoded)
            let data = try XCTUnwrap(defaults.data(forKey: AudioPresetLibraryStore.storageKey))
            let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(Set(root.keys), ["version", "presets"])
            let entries = try XCTUnwrap(root["presets"] as? [[String: Any]])
            XCTAssertEqual(Set(try XCTUnwrap(entries.first).keys), ["id", "title", "preset"])
            XCTAssertEqual(AudioPresetLibraryStore(defaults: defaults).presets.first?.preset, source)
        }
    }

    func testNamedLibraryMigratesVersionOnePortablePresetWithoutEnablingCrossfeed() async throws {
        try withDefaults { defaults in
            let source = try examplePreset()
            var oldPreset = try XCTUnwrap(JSONSerialization.jsonObject(with: source.encoded()) as? [String: Any])
            oldPreset["version"] = 1
            oldPreset.removeValue(forKey: "crossfeedEnabled")
            oldPreset.removeValue(forKey: "crossfeedIntensity")
            let id = UUID()
            let snapshot: [String: Any] = ["version": 1, "presets": [["id": id.uuidString, "title": "Legacy", "preset": oldPreset]]]
            defaults.set(try JSONSerialization.data(withJSONObject: snapshot), forKey: AudioPresetLibraryStore.storageKey)
            let store = AudioPresetLibraryStore(defaults: defaults)
            XCTAssertFalse(store.loadFailed)
            let migrated = try XCTUnwrap(store.preset(id: id)?.preset)
            XCTAssertEqual(migrated.version, AudioSettingsPreset.currentVersion)
            XCTAssertFalse(migrated.crossfeedEnabled)
            XCTAssertEqual(migrated.equalizerGains, source.equalizerGains)
            try store.rename(id: id, title: "Migrated")
            XCTAssertEqual(AudioPresetLibraryStore(defaults: defaults).preset(id: id)?.preset, migrated)
        }
    }

    private func examplePreset() throws -> AudioSettingsPreset {
        try AudioSettingsPreset(
            equalizerEnabled: true,
            equalizerGains: [0, 0, 1, 2, 1, 0, 0, 0, 0, 0],
            equalizerPreamp: -2,
            loudnessNormalization: false,
            dynamicRangeCompression: true,
            spatialAudioEnabled: false,
            spatialAudioIntensity: 0.3
        )
    }

    private func withDefaults(_ body: (UserDefaults) throws -> Void) throws {
        let suite = "AudioPresetLibraryStoreTests-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        try body(defaults)
    }
}
