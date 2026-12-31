import XCTest
@testable import PrivateMusic

@MainActor
final class AudioPresetLibraryApplicationTests: XCTestCase {
    func testSaveCurrentThenApplyAndDeleteOnlyAffectsSoundEffectsOnApply() async throws {
        try await withSettings { settings, defaults in
            settings.equalizerEnabled = true
            settings.setGain(4, at: 2)
            settings.appVolume = 0.37
            settings.crossfadeDuration = 2.5
            let snapshot = try settings.makeAudioSettingsPreset()
            let library = AudioPresetLibraryStore(defaults: defaults)
            let transfer = AudioPresetTransferState()
            let actions = AudioPresetLibraryActions()
            actions.beginSaveCurrent(settings: settings)
            let request = try XCTUnwrap(actions.nameRequest)
            try actions.commitName(request: request, title: "Mine", library: library, transfer: transfer)
            let saved = try XCTUnwrap(library.presets.first)
            XCTAssertEqual(saved.preset, snapshot)
            settings.setGain(-3, at: 2)
            settings.equalizerEnabled = false
            XCTAssertTrue(actions.apply(id: saved.id, library: library, settings: settings))
            XCTAssertEqual(try settings.makeAudioSettingsPreset(), snapshot)
            XCTAssertEqual(settings.appVolume, 0.37, accuracy: 0.001)
            XCTAssertEqual(settings.crossfadeDuration, 2.5, accuracy: 0.001)
            actions.delete(id: saved.id, library: library)
            XCTAssertTrue(library.presets.isEmpty)
            XCTAssertEqual(try settings.makeAudioSettingsPreset(), snapshot)
        }
    }

    func testImportedNamedSaveDoesNotApplyAndDuplicateKeepsThePendingImport() async throws {
        try await withSettings { settings, defaults in
            let before = try settings.makeAudioSettingsPreset()
            settings.setGain(6, at: 0)
            let incoming = try settings.makeAudioSettingsPreset()
            settings.applyAudioSettingsPreset(before)
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).json")
            defer { try? FileManager.default.removeItem(at: url) }
            try incoming.encoded().write(to: url)
            let library = AudioPresetLibraryStore(defaults: defaults)
            try library.save(title: "Existing", preset: before)
            let transfer = AudioPresetTransferState()
            transfer.finishImport(.success(url))
            try await waitForRead(transfer)
            XCTAssertEqual(transfer.pendingPreset, incoming)
            let actions = AudioPresetLibraryActions()
            actions.beginSave(incoming, imported: true)
            let request = try XCTUnwrap(actions.nameRequest)
            XCTAssertThrowsError(try actions.commitName(request: request, title: "existing", library: library, transfer: transfer))
            XCTAssertEqual(transfer.pendingPreset, incoming)
            XCTAssertEqual(try settings.makeAudioSettingsPreset(), before)
            try actions.commitName(request: request, title: "Imported", library: library, transfer: transfer)
            XCTAssertNil(transfer.pendingPreset)
            XCTAssertEqual(library.presets.first?.preset, incoming)
            XCTAssertEqual(try settings.makeAudioSettingsPreset(), before)
            transfer.beginExport(preset: incoming)
            XCTAssertTrue(transfer.isExporting)
            XCTAssertEqual(transfer.exportDocument?.preset, incoming)
            XCTAssertEqual(try settings.makeAudioSettingsPreset(), before)
        }
    }

    private func waitForRead(_ transfer: AudioPresetTransferState) async throws {
        for _ in 0..<200 where transfer.isReading {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(transfer.isReading, "Preset read did not finish")
    }

    private func withSettings(_ body: (AppSettings, UserDefaults) async throws -> Void) async throws {
        let suite = "AudioPresetLibraryApplicationTests-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        try await body(AppSettings(defaults: defaults), defaults)
    }
}
