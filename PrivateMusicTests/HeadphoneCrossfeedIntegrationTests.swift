import AVFoundation
import XCTest
@testable import PrivateMusic

@MainActor
final class HeadphoneCrossfeedIntegrationTests: XCTestCase {
    func testOnlyRecognizedSingleHeadphoneRouteQualifies() {
        XCTAssertTrue(PlaybackOutputToneProfile.allowsHeadphoneCrossfeed(outputs: [(.headphones, "Wired")]))
        XCTAssertTrue(PlaybackOutputToneProfile.allowsHeadphoneCrossfeed(outputs: [(.bluetoothA2DP, "AirPods Pro")]))
        XCTAssertTrue(PlaybackOutputToneProfile.allowsHeadphoneCrossfeed(outputs: [(.bluetoothLE, "Headphones")]))
        let unsupportedRoutes: [[(port: AVAudioSession.Port, name: String)]] = [
            [], [(.bluetoothA2DP, "Living room")], [(.bluetoothHFP, "Headset")], [(.usbAudio, "DAC")],
            [(.builtInSpeaker, "iPhone")], [(.airPlay, "AirPods")], [(.carAudio, "Car")],
            [(.headphones, "Wired"), (.builtInSpeaker, "iPhone")], [(.bluetoothA2DP, "Beats speaker")]
        ]
        for unsupported in unsupportedRoutes {
            XCTAssertFalse(PlaybackOutputToneProfile.allowsHeadphoneCrossfeed(outputs: unsupported))
        }
    }

    func testCrossfeedOnlyTapFollowsRouteAndDoesNotStackWithSpatial() {
        let processor = EqualizerDSP()
        let gains = Array(repeating: 0.0, count: 10)
        processor.update(enabled: false, gains: gains, preamp: 0, crossfeed: true, crossfeedIntensity: 1)
        XCTAssertFalse(processor.requiresAudioTap)
        processor.setOutputProfile(.intimate, allowsHeadphoneCrossfeed: true)
        XCTAssertTrue(processor.requiresAudioTap)
        processor.setOutputProfile(.intimate, allowsHeadphoneCrossfeed: false)
        XCTAssertFalse(processor.requiresAudioTap)
        processor.setOutputProfile(.intimate, allowsHeadphoneCrossfeed: true)
        processor.update(
            enabled: false, gains: gains, preamp: 0, spatialAudio: true, spatialIntensity: 0,
            crossfeed: true, crossfeedIntensity: 1
        )
        XCTAssertFalse(processor.requiresAudioTap, "Spatial selection takes precedence even at zero intensity")
        processor.update(enabled: false, gains: gains, preamp: 0, crossfeed: true, crossfeedIntensity: 0)
        XCTAssertFalse(processor.requiresAudioTap)
    }

    func testSettingsMutualExclusionAndPersistence() throws {
        let suite = "CrossfeedIntegration-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        XCTAssertFalse(settings.headphoneCrossfeedEnabled)
        settings.spatialAudioEnabled = true
        settings.headphoneCrossfeedEnabled = true
        XCTAssertFalse(settings.spatialAudioEnabled)
        settings.headphoneCrossfeedIntensity = 3
        XCTAssertEqual(settings.headphoneCrossfeedIntensity, 1)
        let restored = AppSettings(defaults: defaults)
        XCTAssertTrue(restored.headphoneCrossfeedEnabled)
        XCTAssertEqual(restored.headphoneCrossfeedIntensity, 1)
        restored.spatialAudioEnabled = true
        XCTAssertFalse(restored.headphoneCrossfeedEnabled)
        // Defensive old/corrupt settings migration picks spatial only.
        defaults.set(true, forKey: "audio.spatial.enabled")
        defaults.set(true, forKey: "audio.headphoneCrossfeed.enabled")
        let migrated = AppSettings(defaults: defaults)
        XCTAssertTrue(migrated.spatialAudioEnabled)
        XCTAssertFalse(migrated.headphoneCrossfeedEnabled)
        XCTAssertFalse(defaults.bool(forKey: "audio.headphoneCrossfeed.enabled"))
    }
}
