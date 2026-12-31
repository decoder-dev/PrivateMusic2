import Foundation

/// Treat long user-imported audio as a spoken-word listening use case without
/// inventing a remote audiobook/podcast entitlement or downloading anything.
enum LocalLongFormSeekPolicy {
    static let minimumDuration: TimeInterval = 10 * 60
    static let step: TimeInterval = 30

    static func offersSkip(isLocal: Bool, duration: TimeInterval) -> Bool {
        isLocal && duration.isFinite && duration >= minimumDuration
    }

    static func target(elapsed: TimeInterval, duration: TimeInterval, delta: TimeInterval) -> TimeInterval? {
        guard elapsed.isFinite, duration.isFinite, duration > 0, delta.isFinite else { return nil }
        return min(max(min(max(elapsed, 0), duration) + min(max(delta, -step), step), 0), duration)
    }
}
