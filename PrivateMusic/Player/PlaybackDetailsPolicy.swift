import Foundation

enum PlaybackDetailsSource: Equatable {
    case localFile
    case downloaded
    case onlineStream

    var localizationKey: String {
        switch self {
        case .localFile: return "player.details_local_file"
        case .downloaded: return "player.details_offline"
        case .onlineStream: return "player.details_stream"
        }
    }
}

/// A read-only snapshot for an explicitly opened details sheet. Media values
/// belong to the ready AVPlayer item, not a quality preference or network speed.
struct PlaybackDetailsSnapshot: Equatable {
    let source: PlaybackDetailsSource?
    let measuredDuration: TimeInterval?
    let reportedAudioBitrateKbps: Int?
    let queuePosition: Int
    let loadedQueueCount: Int
}

enum PlaybackDetailsPolicy {
    static func canReadMedia(
        requestedTrackID: String,
        currentTrackID: String?,
        loadedTrackID: String?,
        itemIsReady: Bool
    ) -> Bool {
        itemIsReady && requestedTrackID == currentTrackID && requestedTrackID == loadedTrackID
    }

    static func duration(_ seconds: TimeInterval) -> TimeInterval? {
        guard seconds.isFinite, seconds > 0, seconds < Double(Int.max) else { return nil }
        return seconds
    }

    static func audioBitrateKbps(_ bitsPerSecond: Double) -> Int? {
        let kilobits = (bitsPerSecond / 1_000).rounded()
        guard kilobits.isFinite, kilobits >= 1, kilobits <= Double(Int32.max) else { return nil }
        return Int(kilobits)
    }
}
