import CoreSpotlight
import MediaPlayer
import UIKit
import UniformTypeIdentifiers

@MainActor
final class NowPlayingController {
    private let center = MPNowPlayingInfoCenter.default()
    private var artworkTask: Task<Void, Never>?
    private var userActivity: NSUserActivity?
    private var userActivityTrackID: String?
    /// Whether a track is in the library, for the system Like button's
    /// on/off state (CarPlay, lock screen, AirPods stem menus).
    var likedState: (@MainActor (Track) -> Bool)?

    func update(
        track: Track,
        elapsedTime: TimeInterval,
        rate: Float,
        defaultRate: Float = 1,
        queueCount: Int,
        queueIndex: Int,
        duration: TimeInterval? = nil,
        intendsPlayback: Bool? = nil
    ) {
        let resolvedDuration = NowPlayingTimelinePolicy.duration(actual: duration, fallback: track.duration)
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: track.title,
            MPMediaItemPropertyArtist: track.artist,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: NowPlayingTimelinePolicy.elapsed(elapsedTime, duration: resolvedDuration),
            MPNowPlayingInfoPropertyPlaybackRate: rate,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: defaultRate,
            MPNowPlayingInfoPropertyMediaType:
                MPNowPlayingInfoMediaType.audio.rawValue,
            MPNowPlayingInfoPropertyExternalContentIdentifier: track.id,
            MPNowPlayingInfoPropertyServiceIdentifier: "Private Music",
            MPNowPlayingInfoPropertyPlaybackQueueCount: max(queueCount, 1),
            MPNowPlayingInfoPropertyPlaybackQueueIndex: min(
                max(queueIndex, 0),
                max(queueCount - 1, 0)
            )
        ]
        if let resolvedDuration { info[MPMediaItemPropertyPlaybackDuration] = resolvedDuration }
        if let albumTitle = track.albumTitle, !albumTitle.isEmpty {
            info[MPMediaItemPropertyAlbumTitle] = albumTitle
        }

        center.nowPlayingInfo = info
        center.playbackState = (intendsPlayback ?? (rate > 0)) ? .playing : .paused
        MPRemoteCommandCenter.shared().likeCommand.isActive =
            likedState?(track) ?? false
        publishUserActivity(for: track)

        artworkTask?.cancel()
        guard let artworkURL = track.artworkURL else {
            return
        }
        artworkTask = Task {
            // Prefer the shared artwork cache — neighbor prefetch usually
            // already warmed the URL — instead of an ephemeral re-download.
            await ArtworkImageCache.shared.prefetch(
                url: artworkURL,
                maxPixelSize: NowPlayingArtworkPolicy.maxPixelSize
            )
            guard !Task.isCancelled,
                  let image = ArtworkImageCache.shared.image(
                    for: artworkURL,
                    maxPixelSize: NowPlayingArtworkPolicy.maxPixelSize
                  ) else {
                return
            }
            let artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in
                image
            }
            guard center.nowPlayingInfo?[
                MPNowPlayingInfoPropertyExternalContentIdentifier
            ] as? String == track.id else {
                return
            }
            var refreshed = center.nowPlayingInfo ?? info
            refreshed[MPMediaItemPropertyArtwork] = artwork
            center.nowPlayingInfo = refreshed
        }
    }

    func updatePlayback(
        elapsedTime: TimeInterval, rate: Float, duration: TimeInterval? = nil,
        intendsPlayback: Bool? = nil, defaultRate: Float? = nil
    ) {
        guard var info = center.nowPlayingInfo else { return }
        let resolvedDuration = NowPlayingTimelinePolicy.duration(
            actual: duration, fallback: info[MPMediaItemPropertyPlaybackDuration] as? Double ?? 0)
        if let resolvedDuration { info[MPMediaItemPropertyPlaybackDuration] = resolvedDuration }
        else { info.removeValue(forKey: MPMediaItemPropertyPlaybackDuration) }
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = NowPlayingTimelinePolicy.elapsed(elapsedTime, duration: resolvedDuration)
        info[MPNowPlayingInfoPropertyPlaybackRate] = rate
        if let defaultRate { info[MPNowPlayingInfoPropertyDefaultPlaybackRate] = defaultRate }
        center.nowPlayingInfo = info
        center.playbackState = (intendsPlayback ?? (rate > 0)) ? .playing : .paused
    }

    func updateQueue(count: Int, index: Int) {
        guard var info = center.nowPlayingInfo, count > 0 else { return }
        info[MPNowPlayingInfoPropertyPlaybackQueueCount] = count
        info[MPNowPlayingInfoPropertyPlaybackQueueIndex] = min(
            max(index, 0),
            count - 1
        )
        center.nowPlayingInfo = info
    }

    func clear() {
        artworkTask?.cancel()
        artworkTask = nil
        center.nowPlayingInfo = nil
        center.playbackState = .stopped
        resignUserActivity()
    }

    private func publishUserActivity(for track: Track) {
        if userActivityTrackID == track.id, let userActivity {
            userActivity.becomeCurrent()
            return
        }
        resignUserActivity()
        let activity = NSUserActivity(
            activityType: NowPlayingUserActivityPolicy.activityType
        )
        activity.title = NowPlayingUserActivityPolicy.activityTitle(for: track)
        activity.isEligibleForHandoff = true
        activity.isEligibleForSearch = true
        activity.isEligibleForPublicIndexing = false
        activity.persistentIdentifier = track.id
        activity.userInfo = NowPlayingUserActivityPolicy.userInfo(for: track)
        activity.requiredUserInfoKeys = [
            NowPlayingUserActivityPolicy.trackIDKey
        ]
        let attributes = CSSearchableItemAttributeSet(
            contentType: UTType.audio
        )
        attributes.title = track.title
        attributes.artist = track.artist
        if let albumTitle = track.albumTitle, !albumTitle.isEmpty {
            attributes.album = albumTitle
        }
        activity.contentAttributeSet = attributes
        activity.becomeCurrent()
        userActivity = activity
        userActivityTrackID = track.id
    }

    private func resignUserActivity() {
        userActivity?.invalidate()
        userActivity = nil
        userActivityTrackID = nil
    }
}

enum NowPlayingArtworkPolicy {
    static let maxPixelSize: CGFloat = 600
}
