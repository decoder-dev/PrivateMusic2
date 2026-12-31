import AVFoundation
import MediaPlayer
import XCTest
@testable import PrivateMusic

@MainActor
final class PlaybackSpeedPlayerTests: XCTestCase {
    func testPreferencePersistsAndNormalizesInvalidValues() {
        let suite = "PlaybackSpeedSettings.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        XCTAssertEqual(settings.playbackSpeed, 1)
        XCTAssertTrue(settings.preservesPlaybackPitch)
        settings.playbackSpeed = 5
        settings.preservesPlaybackPitch = false
        XCTAssertEqual(settings.playbackSpeed, 2)
        let restored = AppSettings(defaults: defaults)
        XCTAssertEqual(restored.playbackSpeed, 2)
        XCTAssertFalse(restored.preservesPlaybackPitch)
        restored.playbackSpeed = .nan
        XCTAssertEqual(restored.playbackSpeed, 1)
        XCTAssertEqual(AppSettings(defaults: defaults).playbackSpeed, 1)
    }

    func testPausedRateAndPitchChangeDoNotResumeOrReplaceLocalItem() async throws {
        let suite = "PlaybackSpeedPlayer.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(suite).caf")
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: url)
        }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44_100 * 8))
        buffer.frameLength = buffer.frameCapacity
        buffer.floatChannelData?[0].update(repeating: 0, count: Int(buffer.frameLength))
        var file: AVAudioFile? = try AVAudioFile(forWriting: url, settings: format.settings)
        try file?.write(from: buffer)
        file = nil
        let settings = AppSettings(defaults: defaults)
        settings.equalizerEnabled = false
        settings.loudnessNormalization = false
        settings.dynamicRangeCompression = false
        settings.spatialAudioEnabled = false
        settings.playbackSpeed = 1.5
        let player = AudioPlayer(settings: settings, historyStore: ListeningHistoryStore(defaults: defaults), defaults: defaults)
        defer { player.stop() }
        player.configureOfflinePlayback(lookup: { _ in url }, invalidate: { _ in }, markPlayed: { _ in })
        let tracks = [1, 2].map {
            Track(trackID: $0, ownerID: 1, title: "Silence", artist: "Fixture", duration: 8, streamURL: nil, artworkURL: nil)
        }
        player.play(tracks[0], in: tracks, allowsContinuation: false)
        let original = try XCTUnwrap(player.currentPlaybackItemForDiagnostics)
        XCTAssertEqual(player.defaultPlaybackRateForDiagnostics, 1.5)
        XCTAssertEqual(original.audioTimePitchAlgorithm, .spectral)
        player.pause()
        settings.playbackSpeed = 0.75
        settings.preservesPlaybackPitch = false
        for _ in 0..<100 where player.defaultPlaybackRateForDiagnostics != 0.75 || original.audioTimePitchAlgorithm != .varispeed {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(player.isPlaying)
        XCTAssertEqual(player.currentPlaybackRateForDiagnostics, 0)
        XCTAssertEqual(player.defaultPlaybackRateForDiagnostics, 0.75)
        XCTAssertEqual(original.audioTimePitchAlgorithm, .varispeed)
        XCTAssertTrue(player.currentPlaybackItemForDiagnostics === original)
        player.seek(to: 0.5)
        XCTAssertEqual(player.currentPlaybackRateForDiagnostics, 0)
        player.next()
        let next = try XCTUnwrap(player.currentPlaybackItemForDiagnostics)
        XCTAssertFalse(original === next)
        XCTAssertEqual(next.audioTimePitchAlgorithm, .varispeed)
        XCTAssertEqual(player.defaultPlaybackRateForDiagnostics, 0.75)
    }

    func testDefaultRateReachesNowPlayingWithoutLyingAboutPausedRate() {
        let center = MPNowPlayingInfoCenter.default()
        let oldInfo = center.nowPlayingInfo
        let oldState = center.playbackState
        let controller = NowPlayingController()
        defer { controller.clear(); center.nowPlayingInfo = oldInfo; center.playbackState = oldState }
        let track = Track(trackID: 1, ownerID: 1, title: "Fixture", artist: "Synthetic", duration: 30, streamURL: nil, artworkURL: nil)
        controller.update(track: track, elapsedTime: 2, rate: 0, defaultRate: 1.5, queueCount: 1, queueIndex: 0)
        XCTAssertEqual(center.nowPlayingInfo?[MPNowPlayingInfoPropertyDefaultPlaybackRate] as? Float, 1.5)
        XCTAssertEqual(center.nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] as? Float, 0)
        controller.updatePlayback(elapsedTime: 3, rate: 0.75, intendsPlayback: true, defaultRate: 0.75)
        XCTAssertEqual(center.nowPlayingInfo?[MPNowPlayingInfoPropertyDefaultPlaybackRate] as? Float, 0.75)
        XCTAssertEqual(center.nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] as? Float, 0.75)
    }
}
