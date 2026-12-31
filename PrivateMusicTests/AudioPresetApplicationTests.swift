import XCTest
@testable import PrivateMusic

@MainActor
final class AudioPresetApplicationTests: XCTestCase {
    func testApplyPersistsCurveAndLeavesUnrelatedPreferencesAlone() throws {
        try withSettings { settings, defaults in
            settings.crossfadeEnabled = true
            settings.crossfadeDuration = 2
            settings.preferHighQuality = false
            settings.appVolume = 0.42
            settings.vkBroadcastEnabled = true
            settings.vkReportingEnabled = false
            settings.resumeOnBluetoothConnection = true
            let preset = try makePreset()
            settings.selectPreset(.bass)
            settings.applyAudioSettingsPreset(preset)
            XCTAssertEqual(try settings.makeAudioSettingsPreset(), preset)
            XCTAssertEqual(settings.equalizerPreset, .custom)
            XCTAssertTrue(settings.crossfadeEnabled)
            XCTAssertEqual(settings.crossfadeDuration, 2, accuracy: 0.001)
            XCTAssertFalse(settings.preferHighQuality)
            XCTAssertEqual(settings.appVolume, 0.42, accuracy: 0.001)
            XCTAssertTrue(settings.vkBroadcastEnabled)
            XCTAssertFalse(settings.vkReportingEnabled)
            XCTAssertTrue(settings.resumeOnBluetoothConnection)
            let restored = AppSettings(defaults: defaults)
            XCTAssertEqual(try restored.makeAudioSettingsPreset(), preset)
            XCTAssertEqual(restored.equalizerPreset, .custom)
        }
    }

    func testImportedCrossfeedPresetDisablesSpatialAndPersists() throws {
        try withSettings { settings, defaults in
            settings.spatialAudioEnabled = true
            let preset = try AudioSettingsPreset(
                equalizerEnabled: false, equalizerGains: Array(repeating: 0, count: 10), equalizerPreamp: 0,
                loudnessNormalization: false, dynamicRangeCompression: false,
                spatialAudioEnabled: false, spatialAudioIntensity: 0.7,
                crossfeedEnabled: true, crossfeedIntensity: 0.6
            )
            settings.applyAudioSettingsPreset(preset)
            XCTAssertTrue(settings.headphoneCrossfeedEnabled)
            XCTAssertFalse(settings.spatialAudioEnabled)
            XCTAssertEqual(try AppSettings(defaults: defaults).makeAudioSettingsPreset(), preset)
        }
    }

    func testFileImportWaitsForExplicitApplyAndCancelDoesNotChangeSettings() async throws {
        try await withSettingsAsync { settings in
            let before = try settings.makeAudioSettingsPreset()
            let preset = try makePreset()
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).json")
            defer { try? FileManager.default.removeItem(at: url) }
            try preset.encoded().write(to: url)
            let transfer = AudioPresetTransferState()
            transfer.finishImport(.success(url))
            try await waitForRead(transfer)
            XCTAssertEqual(transfer.pendingPreset, preset)
            XCTAssertEqual(try settings.makeAudioSettingsPreset(), before)
            transfer.cancelPending()
            XCTAssertNil(transfer.pendingPreset)
            XCTAssertEqual(try settings.makeAudioSettingsPreset(), before)
            transfer.finishImport(.success(url))
            try await waitForRead(transfer)
            transfer.applyPending(to: settings)
            XCTAssertEqual(try settings.makeAudioSettingsPreset(), preset)
            XCTAssertNil(transfer.pendingPreset)
        }
    }

    func testInvalidImportDoesNotExposeApplyOrChangeSettings() async throws {
        try await withSettingsAsync { settings in
            let before = try settings.makeAudioSettingsPreset()
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).json")
            defer { try? FileManager.default.removeItem(at: url) }
            try Data("{}".utf8).write(to: url)
            let transfer = AudioPresetTransferState()
            transfer.finishImport(.success(url))
            try await waitForRead(transfer)
            XCTAssertNil(transfer.pendingPreset)
            XCTAssertEqual(transfer.statusKey, "audio_preset.read_error")
            transfer.applyPending(to: settings)
            XCTAssertEqual(try settings.makeAudioSettingsPreset(), before)
        }
    }

    private func makePreset() throws -> AudioSettingsPreset {
        try AudioSettingsPreset(
            equalizerEnabled: true,
            equalizerGains: [-4, 1, 2, 3, 0, 0, 0, -2, 4, 5],
            equalizerPreamp: -4,
            loudnessNormalization: true,
            dynamicRangeCompression: true,
            spatialAudioEnabled: true,
            spatialAudioIntensity: 0.5
        )
    }

    private func waitForRead(_ transfer: AudioPresetTransferState) async throws {
        for _ in 0..<200 where transfer.isReading {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(transfer.isReading, "Preset read did not finish")
    }

    private func withSettings(_ body: (AppSettings, UserDefaults) throws -> Void) throws {
        let suite = "AudioPresetApplicationTests-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        try body(AppSettings(defaults: defaults), defaults)
    }

    private func withSettingsAsync(_ body: (AppSettings) async throws -> Void) async throws {
        let suite = "AudioPresetApplicationTests-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        try await body(AppSettings(defaults: defaults))
    }
}
