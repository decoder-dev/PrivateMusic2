import Foundation

/// Positive, discrete audio rates supported by the client. A stored preference
/// is always normalized; a system remote command must request a supported rate.
enum PlaybackSpeedPolicy {
    static let rates: [Double] = [0.5, 0.75, 1, 1.25, 1.5, 1.75, 2]
    static let normal = 1.0

    static func normalize(_ value: Double) -> Double {
        guard value.isFinite else { return normal }
        let bounded = min(max(value, 0.5), 2)
        return rates.min { abs($0 - bounded) < abs($1 - bounded) } ?? normal
    }

    static func acceptsRemoteRate(_ value: Double) -> Bool {
        rates.contains(value)
    }

    /// The existing overlap transition advances two tracks using a wall-clock
    /// fade. At another speed we retain the user's preference, but do not fade.
    static func allowsCrossfade(userEnabled: Bool, speed: Double) -> Bool {
        userEnabled && normalize(speed) == normal
    }

    /// Setting a positive AVPlayer.rate can start playback. Only change the
    /// active engine rate if playback is already underway or legitimately
    /// buffering, with the current item and automatic route gate intact.
    static func canApplyLiveRate(
        isPlaying: Bool,
        playbackIntended: Bool,
        engineIsActive: Bool,
        currentItemMatches: Bool,
        isInterrupted: Bool,
        automaticPlaybackAllowed: Bool
    ) -> Bool {
        isPlaying && playbackIntended && engineIsActive && currentItemMatches
            && !isInterrupted && automaticPlaybackAllowed
    }

    /// Listening minutes are real time, whereas the listened-track threshold
    /// measures the fraction of the audio traversed. Use the actual positive
    /// media engine rate, not the user's selected preference.
    static func listeningSeconds(mediaDelta: TimeInterval, actualRate: Double) -> TimeInterval? {
        guard mediaDelta.isFinite, mediaDelta > 0, actualRate.isFinite, (0.5...2).contains(actualRate) else { return nil }
        let seconds = mediaDelta / actualRate
        return seconds.isFinite ? seconds : nil
    }
}
