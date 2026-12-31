import AVFoundation
import MediaPlayer

/// How `loadCurrent` picks between VK progressive MP3 and the original HLS URL.
private enum PlaybackURLStrategy {
    case automatic
    case originalOnly
}

private struct IsolatedNotification: @unchecked Sendable {
    let raw: Notification
}

private struct IsolatedPlayerItem: @unchecked Sendable {
    let item: AVPlayerItem?
    let error: Error?
}

/// Everything the player hands to a process-wide singleton and therefore
/// has to hand back: `NotificationCenter` observers, `MPRemoteCommandCenter`
/// targets and `AVPlayer`'s periodic time observer all outlive the player
/// unless they are explicitly removed.
///
/// They live outside `AudioPlayer` because `deinit` on a `@MainActor` class
/// is nonisolated and so cannot touch the player's isolated state. This box
/// is only ever mutated from the main actor, and its `deinit` runs when the
/// last (main-actor) reference goes away — hence `@unchecked Sendable`.
///
/// The app keeps a single player for its whole lifetime, but the tests build
/// and drop one per case. Every instance used to leave five notification
/// observers, six remote-command targets and a periodic time observer behind,
/// so dead players kept waking up on every route change and interruption.
private final class PlaybackRegistrations: @unchecked Sendable {
    var notifications: [NSObjectProtocol] = []
    var remoteCommands: [(command: MPRemoteCommand, token: Any)] = []
    var periodicTime: (player: AVPlayer, token: Any)?

    func removeNotifications() {
        let center = NotificationCenter.default
        for observer in notifications {
            center.removeObserver(observer)
        }
        notifications = []
    }

    func removeRemoteCommands() {
        for entry in remoteCommands {
            entry.command.removeTarget(entry.token)
        }
        remoteCommands = []
    }

    func removePeriodicTime() {
        guard let periodicTime else { return }
        periodicTime.player.removeTimeObserver(periodicTime.token)
        self.periodicTime = nil
    }

    deinit {
        removeNotifications()
        removeRemoteCommands()
        removePeriodicTime()
    }
}

@MainActor
@Observable
final class AudioPlayer {
    private final class PreloadedPlayback {
        let trackID: String
        let url: URL
        let asset: AVURLAsset
        /// Created eagerly — not lazily inside `takePreloadedPlayback` —
        /// so AVFoundation starts fetching data for the upcoming track
        /// while it still just sits in the preload slot. Its
        /// `preferredForwardBufferDuration` is capped to
        /// `PlaybackPreloadPolicy.preferredForwardBufferDuration`
        /// (~10s), mirroring how streaming apps warm only the start of
        /// the next track instead of prefetching it end-to-end.
        let item: AVPlayerItem
        let preparedAt: Date
        var isReady = false

        init(
            trackID: String,
            url: URL,
            asset: AVURLAsset,
            item: AVPlayerItem,
            preparedAt: Date = Date()
        ) {
            self.trackID = trackID
            self.url = url
            self.asset = asset
            self.item = item
            self.preparedAt = preparedAt
        }
    }

    /// Observers mirror track identity / source / play state into `highlight`
    /// so list rows never have to observe the player itself (see
    /// `syncHighlight`).
    private(set) var queue: [Track] = [] {
        didSet {
            syncHighlight()
            if PlaybackPreloadPolicy.shouldInvalidateNeighbor(oldQueue: oldValue, newQueue: queue,
                                                             currentIndex: currentIndex, repeatMode: repeatMode) {
                invalidatePreloadedPlayback()
            }
        }
    }
    private(set) var currentIndex: Int? {
        didSet { syncHighlight() }
    }
    private(set) var queueSource: QueueSource? {
        didSet { syncHighlight() }
    }
    private(set) var queueSeedTrackTitle: String? {
        didSet { syncHighlight() }
    }
    /// Active mix radio ordering. Owned here because it describes the
    /// live queue: every surface offering the control (mix hub, queue
    /// sheet) reads one value instead of keeping its own `@State`, which
    /// let two pickers disagree about the current ordering.
    private(set) var mixRadioMode: MixRadioMode = .balanced

    /// Identity for mix-aware UI (filters, radio mode, open-queue). Prefer
    /// this over comparing display titles.
    func isPlayingMix(id: String) -> Bool {
        queueSource?.mixID == id
    }

    func isPlaying(_ mix: MusicMix) -> Bool {
        isPlayingMix(id: mix.id)
    }
    private(set) var isPlaying = false {
        didSet { syncHighlight() }
    }
    @ObservationIgnored private var isInterfaceActive = true
    @ObservationIgnored private var lastListeningClockInterval = PlaybackClockPolicy.activeInterval
    private var playbackBackgroundTask: UIBackgroundTaskIdentifier = .invalid

    private(set) var isBuffering = false {
        didSet {
            if isBuffering {
                if playbackBackgroundTask == .invalid {
                    playbackBackgroundTask = UIApplication.shared.beginBackgroundTask(withName: "AudioPlaybackBuffering") { [weak self] in
                        guard let self else { return }
                        if self.playbackBackgroundTask != .invalid {
                            UIApplication.shared.endBackgroundTask(self.playbackBackgroundTask)
                            self.playbackBackgroundTask = .invalid
                        }
                    }
                }
            } else {
                if playbackBackgroundTask != .invalid {
                    UIApplication.shared.endBackgroundTask(playbackBackgroundTask)
                    playbackBackgroundTask = .invalid
                }
            }
        }
    }
    /// Exact transport clock. Not observed by list rows — UI reads
    /// `progress` instead so catalog/library surfaces are not invalidated
    /// at ~4 Hz.
    @ObservationIgnored
    private(set) var elapsedTime: TimeInterval = 0
    private(set) var duration: TimeInterval = 0
    /// Actual advancing media rate (zero while paused or waiting), published
    /// alongside playback metadata for Watch interpolation.
    private(set) var playbackTimelineRate: Float = 0
    /// Shuffle mode of the queue that is playing right now.
    private(set) var shuffleEnabled: Bool
    private(set) var repeatMode: RepeatMode
    private(set) var sleepTimerEndDate: Date?
    /// Active sleep-timer mode. Minutes keep `sleepTimerEndDate` for the
    /// countdown UI; end-of-track / end-of-queue are event-driven and
    /// leave the date nil.
    private(set) var sleepTimerMode: SleepTimerMode?
    var isPlayerPresented = false
    /// One-shot sheet request honored by `PlayerView` after presentation.
    var pendingPlayerSheet: PendingPlayerSheet?
    var errorMessage: String? {
        didSet { errorOffersVPNHelp = false }
    }
    private(set) var errorOffersVPNHelp = false

    /// Scrubber / mini-player / lyrics clock (see `PlaybackProgressModel`).
    let progress = PlaybackProgressModel()
    /// Row highlight state for catalog / library lists
    /// (see `PlaybackHighlightModel`).
    let highlight = PlaybackHighlightModel()

    /// The queue as its source handed it over, before shuffle reordered it.
    /// Turning shuffle off replays this order (see `PlaybackShuffleOrder`).
    private var sourceOrderedQueue: [Track] = []
    private var continuationSuppressedByUser = false
    var hasAutomaticContinuation: Bool {
        activeContinuationProvider != nil || activeContinuationPrefetchProvider != nil
    }

    /// What the player's shuffle control is set to, which is not the same
    /// thing as `shuffleEnabled`: per-collection «Перемешать» shuffles the
    /// queue it starts without changing the preference, so the next queue
    /// built from a visible list still plays in that list's order.
    private var shufflePreference: Bool

    private var player = AVPlayer()
    #if DEBUG
    /// Read-only engine identity for native regression tests.
    var currentPlaybackItemForDiagnostics: AVPlayerItem? { player.currentItem }
    var currentPlaybackRateForDiagnostics: Float { player.rate }
    var defaultPlaybackRateForDiagnostics: Float { player.defaultRate }
    var hasSpeculativeWorkForDiagnostics: Bool {
        preloadedPlayback != nil || preloadAssetTask != nil
            || preloadStreamRefreshTask != nil || artworkPrefetchTask != nil
    }
    #endif
    private let nowPlaying = NowPlayingController()
    /// Library actions behind the system Like button; the app environment
    /// owns the VK session, so it wires these in.
    @ObservationIgnored var remoteIsLiked: (@MainActor (Track) -> Bool)? {
        didSet { nowPlaying.likedState = remoteIsLiked }
    }
    @ObservationIgnored var remoteSetLiked:
        (@MainActor (Track, Bool) async -> Bool)?
    private let equalizer = EqualizerDSP()
    /// Established output identity, not a claim that the current item supports
    /// an audio tap or that the negotiated PCM format is stereo.
    private(set) var crossfeedRouteAvailable = false
    private let historyStore: ListeningHistoryStore
    @ObservationIgnored
    private let settings: AppSettings
    /// `let` of a `Sendable` type, so `deinit` — which is nonisolated on a
    /// `@MainActor` class — can still reach it to tear the registrations down.
    @ObservationIgnored
    private let registrations = PlaybackRegistrations()
    private let defaults: UserDefaults
    private var settingsObservation: ObservationLoop.Token?
    private var playbackSpeedObservation: ObservationLoop.Token?
    private var equalizerApplyTask: Task<Void, Never>?
    private var sleepTask: Task<Void, Never>?
    private var streamUserAgent: String?
    private var itemStatusObservation: NSKeyValueObservation?
    private var timeControlObservation: NSKeyValueObservation?
    private var durationObservation: NSKeyValueObservation?
    /// The item a `.failed` transition has already been reported for.
    ///
    /// AVFoundation can deliver the `.status == .failed` KVO change and the
    /// `AVPlayerItemFailedToPlayToEndTime` notification for the very same
    /// underlying error on the very same item. Without this guard both
    /// call `handleItemFailure`, double-spending the same-track retry
    /// budget on a single real failure and advancing the queue twice as
    /// eagerly as `StreamFailureRetryPolicy` intends.
    private var lastFailedItemIdentifier: ObjectIdentifier?
    private var outputVolumeObservation: NSKeyValueObservation?
    private var defaultContinuationProvider: (() async throws -> [Track])?
    private var activeContinuationProvider: (() async throws -> [Track])?
    private var activeContinuationPrefetchProvider:
        (() async throws -> [Track])?
    private var streamRefreshProvider: ((Track) async throws -> Track)?
    private var offlineURLProvider: ((Track) -> URL?)?
    private var offlineInvalidationHandler: ((Track) -> Void)?
    private var offlinePlayedHandler: ((Track) -> Void)?
    private var playbackReadyHandler: ((Track, Bool) -> Void)?
    private var loadedOfflineTrackID: String?
    private var listenedTrackID: String?
    private var listenedPlaybackDuration: TimeInterval = 0
    private var lastListeningElapsedTime: TimeInterval?
    private var continuationTask: Task<Void, Never>?
    private var continuationPrefetchTask: Task<Void, Never>?
    private var advanceAfterContinuationPrefetch = false
    /// Tracks whether the queue is inside the near-end window for cancellation
    /// bookkeeping. Refills are allowed to chain while the upcoming window is
    /// still short so tiny VK pages do not leave radio dry.
    private var continuationPrefetchInThreshold = false
    private var streamRefreshTask: Task<Void, Never>?
    private var lastPersistedSecond = -1
    private var playbackGeneration = 0
    private var continuationGeneration = 0
    private var streamRefreshGeneration = 0
    private var requiresStreamRefresh = false
    private var didAttemptStreamRefresh = false
    /// Queued tracks whose stream URL was minted under a session that has
    /// since been replaced. See `StreamCredentialPolicy`.
    private var staleCredentialTrackIDs = Set<String>()
    private var streamCredentialRevision: Int?
    private var audioSessionConfigured = false
    private var restoredTrackIDs = Set<String>()
    @ObservationIgnored private var queueUndoID: UUID?
    private var loadedTrackID: String?
    private var resumeOnBluetoothConnection = true
    private var pauseAtMinimumVolume = true
    private var advanceOnPlaybackError = true
    private var preferHighQuality = true
    private var crossfadeEnabled: Bool {
        PlaybackSpeedPolicy.allowsCrossfade(userEnabled: settings.crossfadeEnabled, speed: settings.playbackSpeed)
    }
    /// After a progressive MP3 upgrade fails, replay the original HLS URL once.
    private var playbackURLStrategy: PlaybackURLStrategy = .automatic
    private var playbackURLStrategyTrackID: String?
    /// CDNs that answered the `…/HASH.mp3` rewrite with 404. The refusal is
    /// a property of the host, not of one track, so it is remembered for the
    /// session instead of being rediscovered on every load.
    private var cdnsRefusingProgressiveUpgrade = Set<String>()
    /// Consecutive stream refreshes that came back HLS after being asked for
    /// a progressive file. Past `hlsRefreshPatience` the hunt is called off.
    private var hlsOnlyStreamRefreshes = 0
    private var activePlaybackURL: URL?
    private var incomingPlayer: AVPlayer?
    private var crossfadeTask: Task<Void, Never>?
    private var isCrossfading = false
    private var outgoingCompletedDuringCrossfade = false
    private var pendingSoftPauseCompletionTrackID: String?
    private var incomingPreparedTrackID: String?
    /// Optional filter applied to mix queue fills (local dislike memory).
    private var mixTrackFilter: (([Track]) -> [Track])?
    /// Optional server-backed refill for closerToSeed / moreNovel modes.
    private var mixRadioRefillProvider:
        ((Track, MixRadioMode) async throws -> [Track])?
    private var mixRadioRefillTask: Task<Void, Never>?
    private var mixRadioRefillGeneration = 0
    /// Track IDs inserted via `playNext` — preserved across radio refills.
    private var pinnedPlayNextIDs = Set<String>()
    private var lastNowPlayingSecond = -1
    private var lastNowPlayingRate: Float?
    private var lastNowPlayingDuration: TimeInterval?
    /// The latest seek still in flight. The periodic time observer can
    /// report a time from before the seek lands, which would drag the
    /// scrubber back to where the finger just left it.
    private var seekGeneration = 0
    private var pendingSeekGeneration: Int?
    private var playbackIntended = false
    private var pausedForMinimumVolume = false
    private var pausedForAppVolumeZero = false
    private var minimumVolumeResumeSuppressed = false
    private var wasPlayingBeforeInterruption = false
    private var isAudioInterrupted = false
    private var resumeAfterRouteTransfer = false
    private var routeDisconnectPending = false
    private var outputsAtInterruptionBegan: [AVAudioSession.Port] = []
    private var interruptionBeganAt: Date?
    /// iOS 17 tells us an interruption *is* the route disconnecting, which
    /// is how Automatic Ear Detection arrives while the AirPods stay the
    /// current route.
    private var interruptionBeganAsRouteDisconnect = false
    /// Whether a call, Siri or another app owned the output when the
    /// interruption began — the one thing ear detection never looks like.
    private var otherAudioAtInterruptionBegan = false
    /// When recent interruptions that began with other audio playing ended;
    /// see `InterruptionContestPolicy`.
    private var contestedInterruptionEnds: [Date] = []
    private var interruptionResumeTask: Task<Void, Never>?
    private var routeSettleTask: Task<Void, Never>?
    private var pendingRemoteCommand: RemoteCommandCoalescing.Command?
    private var remoteCommandFlushTask: Task<Void, Never>?
    private var lastPersistedQueueSignature = ""
    private var suppressAdvanceUntil: Date?
    private var streamRecoveryAttempts = 0
    private var streamRecoveryTask: Task<Void, Never>?
    /// Identifies the task currently occupying `streamRecoveryTask`, allowing
    /// its completion path to clear only its own slot.
    private var streamRecoveryID: UUID?
    private var stallStartedAt: Date?
    /// When `recoverFromExtendedStall` first found an existing
    /// recovery/refresh task blocking it. Cleared once no task is in the
    /// way; used to detect a task orphaned by an early-return guard clause
    /// elsewhere so the stall guard cannot wedge shut forever.
    private var extendedStallGuardBlockedSince: Date?
    private var sessionActivationRetryTask: Task<Void, Never>?
    private var sessionActivationRetryAttempts = 0
    private var preloadedPlayback: PreloadedPlayback?
    private var preloadAssetTask: Task<Void, Never>?
    private var preloadGeneration = 0
    private var preloadStreamRefreshTask: Task<Void, Never>?
    private var preloadStreamRefreshTrackID: String?
    private var preloadStreamRefreshID: UUID?
    private var attemptedPreloadRefreshes = Set<String>()
    private var canPreloadPlayback: () -> Bool = { true }
    private var artworkPrefetchHandler: (([Track]) async -> Void)?
    private var artworkPrefetchTask: Task<Void, Never>?
    /// Last condition `AppEnvironment` pushed from `NetworkMonitor`.
    /// Read by `makePlaybackItem`/`takePreloadedPlayback` when sizing a
    /// new `AVPlayerItem`'s forward buffer, and by the same-track
    /// retry path when sizing its connectivity budget/backoff — never
    /// by an item already playing, which keeps whatever buffer
    /// AVFoundation already negotiated.
    private var currentNetworkCondition: NetworkCondition = .nominal

    var currentTrack: Track? {
        guard let currentIndex, queue.indices.contains(currentIndex) else {
            return nil
        }
        return queue[currentIndex]
    }

    /// Single place that pushes track identity / source / play state to
    /// `highlight`. Driven by the `queue`, `currentIndex`, `queueSource` and
    /// `isPlaying` observers, so every path (play, skip, queue edits, restore,
    /// stop) stays in sync.
    private func syncHighlight() {
        highlight.update(
            currentTrackID: currentTrack?.id,
            isPlaying: isPlaying,
            queueSource: queueSource,
            currentArtist: currentTrack?.artist,
            currentTrackTitle: currentTrack?.title,
            currentTrackArtworkURL: currentTrack?.artworkURL,
            queueContextTitle: QueueContextTitlePolicy.resolve(
                queueSource: queueSource,
                queueSeedTrackTitle: queueSeedTrackTitle
            )
        )
    }

    /// Human-readable label for what's currently queued, shown under
    /// "player.now_playing_kicker" in the full-screen player in place of a bare
    /// "N of M" position (that position now lives in the queue screen).
    var queueContextTitle: String {
        QueueContextTitlePolicy.resolve(
            queueSource: queueSource,
            queueSeedTrackTitle: queueSeedTrackTitle
        )
    }

    /// Read only the current, ready item when the user asks for playback
    /// details. Never expose media URLs, access-log identifiers or credentials.
    func playbackDetailsSnapshot(for trackID: String) -> PlaybackDetailsSnapshot? {
        guard let track = currentTrack, track.id == trackID, let currentIndex else { return nil }
        let item = player.currentItem
        let canReadMedia = PlaybackDetailsPolicy.canReadMedia(
            requestedTrackID: trackID, currentTrackID: track.id,
            loadedTrackID: loadedTrackID, itemIsReady: item?.status == .readyToPlay
        )
        var source: PlaybackDetailsSource?
        var measuredDuration: TimeInterval?
        var bitrate: Int?
        if canReadMedia, let item {
            source = track.isLocal ? .localFile : (loadedOfflineTrackID == trackID ? .downloaded : .onlineStream)
            measuredDuration = PlaybackDetailsPolicy.duration(item.duration.seconds)
            if source == .onlineStream, let lastEvent = item.accessLog()?.events.last {
                // AVFoundation's averageAudioBitrate is the audio media rate;
                // observedBitrate is network throughput and would be misleading.
                bitrate = PlaybackDetailsPolicy.audioBitrateKbps(lastEvent.averageAudioBitrate)
            }
        }
        return PlaybackDetailsSnapshot(
            source: source, measuredDuration: measuredDuration,
            reportedAudioBitrateKbps: bitrate, queuePosition: currentIndex + 1,
            loadedQueueCount: queue.count
        )
    }

    /// Only expose an in-use local asset to the private format reader. Remote
    /// streaming URLs and identifiers never reach the technical details UI.
    func localPlaybackFileURL(for trackID: String) -> URL? {
        guard currentTrack?.id == trackID, loadedTrackID == trackID,
              let item = player.currentItem, item.status == .readyToPlay,
              let asset = item.asset as? AVURLAsset, asset.url.isFileURL else { return nil }
        return asset.url
    }

    func presentPlayer() {
        guard !isPlayerPresented else { return }
        isPlayerPresented = true
    }

    func handleNowPlayingUserActivity(_ activity: NSUserActivity) {
        let trackID = NowPlayingUserActivityPolicy.trackID(
            fromUserInfo: activity.userInfo
        )
        if let index = NowPlayingUserActivityPolicy.queueIndexToResume(
            activityTrackID: trackID,
            queueIDs: queue.map(\.id),
            currentIndex: currentIndex
        ) {
            jump(to: index)
        }
        guard NowPlayingUserActivityPolicy.shouldPresentPlayer(
            currentTrackID: currentTrack?.id
        ) else {
            return
        }
        presentPlayer()
    }

    /// Present the full-screen player and open the queue sheet.
    func presentQueue() {
        pendingPlayerSheet = .queue
        isPlayerPresented = true
    }

    func consumePendingPlayerSheet() -> PendingPlayerSheet? {
        let sheet = pendingPlayerSheet
        pendingPlayerSheet = nil
        return sheet
    }

    func dismissPlayer() {
        guard isPlayerPresented else { return }
        isPlayerPresented = false
        pendingPlayerSheet = nil
    }

    init(
        settings: AppSettings,
        historyStore: ListeningHistoryStore,
        userAgent: String? = nil,
        defaults: UserDefaults = .standard
    ) {
        self.defaults = defaults
        cdnsRefusingProgressiveUpgrade = ProgressiveUpgradePolicy.rememberedRefusals(defaults: defaults)
        self.historyStore = historyStore
        self.settings = settings
        self.streamUserAgent = userAgent
        resumeOnBluetoothConnection = settings.resumeOnBluetoothConnection
        pauseAtMinimumVolume = settings.pauseAtMinimumVolume
        // Playback level follows hardware / CarKit volume. Keep AVPlayer at
        // unity so the system volume slider is the only attenuation.
        advanceOnPlaybackError = settings.advanceOnPlaybackError
        preferHighQuality = settings.preferHighQuality
        let initialShuffle = PlaybackShufflePreference.resolve(
            defaults: defaults
        )
        shufflePreference = initialShuffle
        shuffleEnabled = initialShuffle
        repeatMode = RepeatMode(
            rawValue: defaults.string(forKey: "player.repeat") ?? ""
        ) ?? .off
        configurePlayerInstance()
        _ = configureAudioSession()
        updateOutputToneProfile(reloadIfNeeded: false)
        configureRemoteCommands()
        observePlayer()
        observeSettings()
        observePlaybackSpeed()
        restorePlayback()
    }

    func configureContinuation(
        _ provider: @escaping () async throws -> [Track]
    ) {
        cancelContinuation()
        defaultContinuationProvider = provider
        activeContinuationProvider = continuationSuppressedByUser ? nil : provider
        activeContinuationPrefetchProvider = nil
    }

    func configureMixTrackFilter(
        _ filter: @escaping ([Track]) -> [Track]
    ) {
        mixTrackFilter = filter
    }

    func configureMixRadioRefill(
        _ provider: @escaping (Track, MixRadioMode) async throws -> [Track]
    ) {
        mixRadioRefillProvider = provider
    }

    func configureStreamRefresh(
        _ provider: @escaping (Track) async throws -> Track
    ) {
        streamRefreshProvider = provider
    }

    /// Tells the player the VK session was replaced, so every stream URL
    /// already in the queue was minted against a session that is gone.
    ///
    /// The first revision seen is only recorded: URLs fetched under the
    /// session the app started with are not stale, and marking them so
    /// would put a refresh in front of the very first track for no reason.
    func noteSessionRotated(revision: Int) {
        defer { streamCredentialRevision = revision }
        guard let known = streamCredentialRevision, known != revision else {
            return
        }
        staleCredentialTrackIDs = Set(queue.map(\.id))
    }

    func configurePreloading(
        isAllowed: @escaping () -> Bool,
        artworkPrefetch: @escaping ([Track]) async -> Void
    ) {
        canPreloadPlayback = isAllowed
        artworkPrefetchHandler = artworkPrefetch
        scheduleNeighborPreloads()
    }

    func cancelPreloading() {
        invalidatePreloadedPlayback()
        preloadStreamRefreshTask?.cancel()
        preloadStreamRefreshTask = nil
        preloadStreamRefreshTrackID = nil
        preloadStreamRefreshID = nil
        artworkPrefetchTask?.cancel()
        artworkPrefetchTask = nil
    }

    func resumePreloading() {
        scheduleNeighborPreloads()
    }

    func configureOfflinePlayback(
        lookup: @escaping (Track) -> URL?,
        invalidate: @escaping (Track) -> Void,
        markPlayed: @escaping (Track) -> Void
    ) {
        offlineURLProvider = lookup
        offlineInvalidationHandler = invalidate
        offlinePlayedHandler = markPlayed
    }

    func configurePlaybackReady(
        _ handler: @escaping (Track, Bool) -> Void
    ) {
        playbackReadyHandler = handler
    }

    func configureNetwork(userAgent: String?) {
        let cleaned = userAgent?.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        streamUserAgent = cleaned?.isEmpty == false ? cleaned : nil
        invalidatePreloadedPlayback()
        scheduleNeighborPreloads()
    }

    /// Pushed by `AppEnvironment` whenever `NetworkMonitor` reports a new
    /// state/transport, so a 4G→3G collapse widens the buffer/retry
    /// budget the *next* item created requests instead of leaving the
    /// player pinned to the wifi numbers.
    ///
    /// - Parameter throughputHint: reserved for a future C-computed
    ///   buffer-health estimate (see `BufferHealthEstimator`). Unused today
    ///   and safe to leave `nil` indefinitely.
    func updateNetworkCondition(
        _ condition: NetworkCondition,
        throughputHint: Double? = nil
    ) {
        let previous = currentNetworkCondition
        currentNetworkCondition = condition
        player.currentItem?.preferredForwardBufferDuration =
            NetworkAdaptiveBufferPolicy.preferredForwardBuffer(
                for: condition
            )
        switch StreamRecoveryNetworkTransitionPolicy.action(
            from: previous,
            to: condition
        ) {
        case .suspend:
            // Do not let a timer created for the dead path wake up, make an
            // API request and consume another same-track attempt while offline.
            cancelStreamRefresh()
            stallStartedAt = nil
        case .recover:
            if NetworkReturnKickPolicy.shouldCancelFailureBackoff(
                from: previous,
                to: condition
            ) {
                streamRecoveryAttempts = 0
            }
            kickRecoveryAfterNetworkReturn()
        case .none:
            break
        }
        _ = throughputHint
    }

    /// Recover a failed or visibly stalled current item when reachability
    /// returns. Healthy buffered playback is left alone.
    func kickRecoveryAfterNetworkReturn() {
        guard NetworkReturnKickPolicy.shouldKick(
            condition: currentNetworkCondition,
            playbackIntended: playbackIntended,
            hasCurrentTrack: currentTrack != nil,
            isAudioInterrupted: isAudioInterrupted,
            isPlaying: isPlaying,
            isBuffering: isBuffering
        ) else {
            return
        }
        cancelStreamRecovery()
        if streamRefreshTask != nil {
            return
        }
        if streamRecoveryAttempts == 0 {
            streamRecoveryAttempts = 1
        }
        scheduleSameTrackRecovery(
            autoplay: true,
            automatic: true,
            trigger: .networkReturn
        )
    }

    /// Starts `tracks` at `track`.
    ///
    /// With shuffle off the queue *is* the collection, in the order it was
    /// handed over, positioned on the tapped track — that is the contract
    /// Медиатека depends on.
    func play(
        _ track: Track,
        in tracks: [Track],
        continuation: (() async throws -> [Track])? = nil,
        prefetchContinuation: (() async throws -> [Track])? = nil,
        source: QueueSource? = nil,
        allowsContinuation: Bool = true,
        shuffle intent: PlaybackShuffleIntent = .followPreference
    ) {
        queueUndoID = nil
        resumeAfterRouteTransfer = false
        routeDisconnectPending = false
        playbackIntended = true
        cancelContinuation()
        cancelMixRadioRefill()
        pinnedPlayNextIDs.removeAll()
        cancelStreamRefresh()
        cancelStreamRecovery()
        requiresStreamRefresh = false
        didAttemptStreamRefresh = false
        streamRecoveryAttempts = 0
        stallStartedAt = nil
        restoredTrackIDs.removeAll()
        staleCredentialTrackIDs.removeAll()
        attemptedPreloadRefreshes.removeAll()
        continuationSuppressedByUser = !allowsContinuation
        defaults.set(!allowsContinuation, forKey: "player.continuationSuppressed")
        activeContinuationProvider = allowsContinuation
            ? (continuation ?? defaultContinuationProvider) : nil
        activeContinuationPrefetchProvider = allowsContinuation ? prefetchContinuation : nil
        queueSource = source
        queueSeedTrackTitle = track.title
        // A fresh queue arrives in source order, so a previous radio
        // ranking no longer describes it — reset so the control never
        // advertises an ordering the queue does not have.
        mixRadioMode = .balanced
        let prepared = PlaybackQueueBuilder.normalized(
            selected: track,
            tracks: tracks
        )
        // A new queue starts in the mode its caller asked for. Without this
        // one «Перемешать» on an album left every later library tap
        // shuffled for the rest of the session.
        shuffleEnabled = intent == .shuffleCollection || shufflePreference
        publishRemoteModes()
        // Snapshot the order the collection arrived in before anything
        // reorders it, so switching shuffle off restores «по очереди».
        sourceOrderedQueue = prepared
        if shuffleEnabled {
            queue = PlaybackShuffleOrder.shuffled(prepared, keeping: track)
            currentIndex = 0
        } else {
            queue = prepared
            currentIndex = prepared.firstIndex {
                $0.id == track.id
            } ?? 0
        }
        // Drop locally disliked mix tracks before ranking so bans survive
        // a fresh play() of the same stream.
        if case .mix = source, let filter = mixTrackFilter {
            let seedID = track.id
            let cleaned = filter(queue)
            if cleaned.contains(where: { $0.id == seedID }) {
                queue = cleaned
            } else {
                queue = [track] + cleaned.filter { $0.id != seedID }
            }
            currentIndex = queue.firstIndex { $0.id == seedID } ?? 0
        }
        // Mix queues from VK often cluster the same artists. Apply
        // balanced radio diversity up front so «Баланс» is not a no-op
        // that leaves the original clustered order.
        if case .mix = source, !shuffleEnabled,
           let index = currentIndex {
            let historyArtists = Set(
                historyStore.entries.prefix(MixListeningHistoryWindow.ranking).map(\.track.artist)
            )
            queue = MixQueueRanker.rerank(
                queue: queue,
                currentIndex: index,
                seed: track,
                mode: .balanced,
                historyArtists: historyArtists
            )
        }
        resetProgressForTrackTransition()
        persistPlayback(forceFullSnapshot: true)
        continuationPrefetchInThreshold = false
        logPlayback(
            "play trackID=\(track.id) title=\"\(track.title)\" artist=\"\(track.artist)\" queue=\(queue.count) index=\(currentIndex ?? -1) source=\(String(describing: source)) shuffle=\(shuffleEnabled)"
        )
        loadCurrentAndPlay()
        maybeStartContinuationPrefetch()
    }

    /// Starts a collection with shuffle on — for album/playlist detail
    /// «Перемешать» without opening the full-screen player first.
    ///
    /// Deliberately touches neither `player.shuffle` nor the in-memory
    /// preference: this is a per-collection entry point, and letting it set
    /// the preference latched shuffle on for every later queue, including
    /// Медиатека. The queue it starts still reports itself as shuffled, so
    /// the control is honest and one tap turns it off.
    func playShuffled(
        in tracks: [Track],
        continuation: (() async throws -> [Track])? = nil,
        prefetchContinuation: (() async throws -> [Track])? = nil,
        source: QueueSource? = nil,
        allowsContinuation: Bool = true
    ) {
        guard let seed = tracks.randomElement() ?? tracks.first else {
            return
        }
        play(
            seed,
            in: tracks,
            continuation: continuation,
            prefetchContinuation: prefetchContinuation,
            source: source,
            allowsContinuation: allowsContinuation,
            shuffle: .shuffleCollection
        )
    }

    func playNext(_ track: Track) {
        queueUndoID = nil
        guard let currentIndex, let currentTrack else {
            play(track, in: [track])
            return
        }
        guard track.id != currentTrack.id else { return }
        cancelContinuation()
        cancelMixRadioRefill()
        queue.removeAll { $0.id == track.id }
        let adjustedCurrentIndex = queue.firstIndex {
            $0.id == currentTrack.id
        } ?? min(currentIndex, max(queue.count - 1, 0))
        self.currentIndex = adjustedCurrentIndex
        queue.insert(
            track,
            at: min(adjustedCurrentIndex + 1, queue.count)
        )
        pinnedPlayNextIDs.insert(track.id)
        persistPlayback()
        publishNowPlayingQueue()
        scheduleNeighborPreloads()
    }

    /// Batch play-next is one edit, not a series of single-track actions
    /// that reverse the order or start playback when no queue exists.
    @discardableResult
    func enqueueCollectionNext(_ tracks: [Track]) -> Int {
        guard let currentIndex, queue.indices.contains(currentIndex),
              let currentTrack else { return 0 }
        let eligible = mixTrackFilter?(tracks) ?? tracks
        let plan = CollectionSelectionQueuePolicy.planNext(
            queue: queue,
            currentIndex: currentIndex,
            selected: eligible,
            upcomingLimit: LibraryQueuePolicy.upcomingLimit(for: queueSource)
        )
        guard !plan.promoted.isEmpty else { return 0 }
        let changesOrder = plan.queue.map(\.id) != queue.map(\.id)
        let shouldAdvance = changesOrder && cancelCrossfadePreservingCompletion()
        queueUndoID = nil
        cancelContinuation()
        cancelMixRadioRefill()
        if plan.queue != queue { queue = plan.queue }
        sourceOrderedQueue = shuffleEnabled
            ? CollectionSelectionQueuePolicy.restoringSourceOrder(
                liveQueue: queue,
                sourceOrder: sourceOrderedQueue,
                currentID: currentTrack.id,
                promoted: plan.promoted
            )
            : queue
        pinnedPlayNextIDs.formUnion(plan.promoted.map(\.id))
        prunePinnedPlayNextIDs()
        persistPlayback()
        publishNowPlayingQueue()
        if shouldAdvance { advanceAfterCompletion() }
        else { scheduleNeighborPreloads() }
        return plan.promoted.count
    }

    /// Appends `track` at the end of the queue (Play Last). Starts playback
    /// when nothing is queued yet.
    func playLast(_ track: Track) {
        queueUndoID = nil
        guard let currentIndex, let currentTrack else {
            play(track, in: [track])
            return
        }
        guard track.id != currentTrack.id else { return }
        cancelContinuation()
        cancelMixRadioRefill()
        queue.removeAll { $0.id == track.id }
        let adjustedCurrentIndex = queue.firstIndex {
            $0.id == currentTrack.id
        } ?? min(currentIndex, max(queue.count - 1, 0))
        self.currentIndex = adjustedCurrentIndex
        queue.append(track)
        persistPlayback()
        publishNowPlayingQueue()
        scheduleNeighborPreloads()
    }

    func removeFromQueueUndoable(at index: Int, expectedTrackID: String? = nil) -> QueueRemovalUndo? {
        guard queue.indices.contains(index),
              expectedTrackID == nil || queue[index].id == expectedTrackID,
              let oldIndex = currentIndex,
              queue.indices.contains(oldIndex) else { return nil }
        let oldQueue = queue
        let oldOrder = sourceOrderedQueue
        let oldElapsed = elapsedTime
        let wasPlaying = isPlaying
        let oldSource = queueSource
        let shuffled = shuffleEnabled
        let suppressed = continuationSuppressedByUser
        let oldPinned = pinnedPlayNextIDs
        let oldRestored = restoredTrackIDs
        removeFromQueue(at: index)
        let id = UUID()
        queueUndoID = id
        return QueueRemovalUndo(id: id, queue: oldQueue, sourceOrder: oldOrder,
                                index: oldIndex, elapsed: oldElapsed, wasPlaying: wasPlaying,
                                source: oldSource, shuffled: shuffled, continuationSuppressed: suppressed, pinnedNextIDs: oldPinned,
                                restoredIDs: oldRestored, expectedQueueIDs: queue.map(\.id),
                                expectedCurrentID: currentTrack?.id)
    }

    func canUndoQueueRemoval(_ undo: QueueRemovalUndo) -> Bool {
        queueUndoID == undo.id && queue.map(\.id) == undo.expectedQueueIDs
            && currentTrack?.id == undo.expectedCurrentID
    }

    @discardableResult
    func undoQueueRemoval(_ undo: QueueRemovalUndo) -> Bool {
        guard canUndoQueueRemoval(undo) else { return false }
        queueUndoID = nil
        let needsReload = currentTrack?.id != undo.queue[undo.index].id
        cancelCrossfade()
        cancelContinuation()
        cancelMixRadioRefill()
        invalidatePreloadedPlayback()
        queue = undo.queue
        sourceOrderedQueue = undo.sourceOrder
        currentIndex = undo.index
        queueSource = undo.source
        shuffleEnabled = undo.shuffled
        continuationSuppressedByUser = undo.continuationSuppressed
        defaults.set(undo.continuationSuppressed, forKey: "player.continuationSuppressed")
        pinnedPlayNextIDs = undo.pinnedNextIDs
        restoredTrackIDs = undo.restoredIDs
        if needsReload {
            playbackIntended = undo.wasPlaying
            resumeAfterRouteTransfer = false
            routeDisconnectPending = false
            cancelStreamRefresh()
            requiresStreamRefresh = false
            didAttemptStreamRefresh = false
            resetProgressForTrackTransition()
            loadCurrent(autoplay: undo.wasPlaying, startAt: undo.elapsed)
        }
        publishRemoteModes()
        persistPlayback()
        publishNowPlayingQueue()
        scheduleNeighborPreloads()
        return true
    }

    func removeFromQueue(at index: Int) {
        queueUndoID = nil
        guard queue.indices.contains(index),
              let currentIndex,
              queue.indices.contains(currentIndex) else {
            return
        }
        cancelContinuation()
        cancelMixRadioRefill()
        let removesCurrentTrack = index == currentIndex
        let shouldResume = isPlaying
        let removedTrack = queue[index]
        queue.remove(at: index)
        restoredTrackIDs.remove(removedTrack.id)
        pinnedPlayNextIDs.remove(removedTrack.id)

        guard !queue.isEmpty else {
            stop()
            return
        }

        if index < currentIndex {
            self.currentIndex = currentIndex - 1
        } else if removesCurrentTrack {
            self.currentIndex = min(currentIndex, queue.count - 1)
        }

        if removesCurrentTrack {
            cancelStreamRefresh()
            requiresStreamRefresh = false
            didAttemptStreamRefresh = false
            resetProgressForTrackTransition()
            persistPlayback()
            loadCurrent(autoplay: shouldResume, startAt: 0)
        } else {
            persistPlayback()
            publishNowPlayingQueue()
            scheduleNeighborPreloads()
        }
    }

    func moveUpcoming(
        from offsets: IndexSet,
        to destination: Int,
        after expectedTrackID: String?
    ) {
        guard currentTrack?.id == expectedTrackID else { return }
        let reordered = PlaybackQueueEditing.movingUpcoming(
            in: queue, currentIndex: currentIndex, from: offsets, to: destination
        )
        guard reordered.map(\.id) != queue.map(\.id) else { return }
        cancelContinuation()
        cancelMixRadioRefill()
        queue = reordered
        sourceOrderedQueue = reordered
        shuffleEnabled = false
        publishRemoteModes()
        if let currentIndex {
            pinnedPlayNextIDs.formUnion(queue.dropFirst(currentIndex + 1).map(\.id))
        }
        invalidatePreloadedPlayback()
        persistPlayback()
        publishNowPlayingQueue()
        scheduleNeighborPreloads()
    }

    func clearUpcoming() {
        queueUndoID = nil
        guard let currentIndex, queue.indices.contains(currentIndex) else { return }
        cancelContinuation()
        cancelMixRadioRefill()
        activeContinuationProvider = nil
        activeContinuationPrefetchProvider = nil
        continuationSuppressedByUser = true
        defaults.set(true, forKey: "player.continuationSuppressed")
        queue = Array(queue.prefix(currentIndex + 1))
        sourceOrderedQueue = queue
        restoredTrackIDs.formIntersection(Set(queue.map(\.id)))
        pinnedPlayNextIDs.removeAll()
        invalidatePreloadedPlayback()
        persistPlayback()
        publishNowPlayingQueue()
        scheduleNeighborPreloads()
    }

    func jump(to index: Int) {
        queueUndoID = nil
        guard queue.indices.contains(index) else { return }
        resumeAfterRouteTransfer = false
        routeDisconnectPending = false
        playbackIntended = true
        cancelContinuation()
        cancelMixRadioRefill()
        cancelStreamRefresh()
        requiresStreamRefresh = false
        didAttemptStreamRefresh = false
        currentIndex = index
        prunePinnedPlayNextIDs()
        resetProgressForTrackTransition()
        persistPlayback()
        loadCurrentAndPlay()
    }

    func toggleShuffle() {
        queueUndoID = nil
        cancelContinuation()
        cancelMixRadioRefill()
        shuffleEnabled.toggle()
        // The control is the only thing that may change the preference.
        shufflePreference = shuffleEnabled
        PlaybackShufflePreference.store(shuffleEnabled, in: defaults)
        guard let currentTrack else { return }
        if shuffleEnabled {
            // Remember what the queue looked like before this shuffle, not
            // just what `play()` started with: turning shuffle off has to
            // undo exactly this reorder.
            sourceOrderedQueue = queue
            queue = PlaybackShuffleOrder.shuffled(
                queue,
                keeping: currentTrack
            )
            currentIndex = 0
        } else {
            queue = PlaybackShuffleOrder.restored(
                queue: queue,
                sourceOrder: sourceOrderedQueue
            )
            currentIndex = queue.firstIndex { $0.id == currentTrack.id } ?? 0
        }
        pinnedPlayNextIDs.removeAll()
        persistPlayback()
        publishNowPlayingQueue()
        scheduleNeighborPreloads()
        publishRemoteModes()
    }

    func cycleRepeatMode() {
        switch repeatMode {
        case .off: setRepeatMode(.all)
        case .all: setRepeatMode(.one)
        case .one: setRepeatMode(.off)
        }
    }

    func setRepeatMode(_ mode: RepeatMode) {
        guard repeatMode != mode else { return }
        repeatMode = mode
        defaults.set(repeatMode.rawValue, forKey: "player.repeat")
        scheduleNeighborPreloads()
        publishRemoteModes()
    }

    func scheduleSleepTimer(minutes: Int) {
        scheduleSleepTimer(.afterMinutes(minutes))
    }

    func scheduleSleepTimer(_ mode: SleepTimerMode) {
        switch mode {
        case let .afterMinutes(minutes):
            let now = Date()
            startSleepCountdown(deadline: SleepTimerDeadlinePolicy.deadline(afterMinutes: minutes, now: now), now: now)
        case .endOfTrack, .endOfQueue:
            sleepTask?.cancel()
            sleepTask = nil
            sleepTimerMode = mode
            sleepTimerEndDate = nil
            if mode == .endOfTrack || shouldStopForEndOfQueueTimer {
                if cancelCrossfadePreservingCompletion() { advanceAfterCompletion() }
            }
        }
    }

    /// Add to the remaining time without changing an end-of-track/queue stop.
    @discardableResult
    func extendSleepTimer(byMinutes minutes: Int) -> Bool {
        guard case .afterMinutes = sleepTimerMode else { return false }
        let now = Date()
        guard let deadline = SleepTimerDeadlinePolicy.extendedDeadline(
            current: sleepTimerEndDate, now: now, addingMinutes: minutes
        ) else { return false }
        startSleepCountdown(deadline: deadline, now: now)
        return true
    }

    private func startSleepCountdown(deadline: Date, now: Date) {
        sleepTask?.cancel()
        let seconds = deadline.timeIntervalSince(now)
        sleepTimerEndDate = deadline
        sleepTimerMode = .afterMinutes(SleepTimerDeadlinePolicy.displayMinutes(seconds: seconds))
        sleepTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) }
            catch { return }
            guard !Task.isCancelled, let self, self.sleepTimerEndDate == deadline else { return }
            self.pause()
            self.clearSleepTimerState()
        }
    }

    func cancelSleepTimer() {
        sleepTask?.cancel()
        sleepTask = nil
        clearSleepTimerState()
    }

    private func clearSleepTimerState() {
        sleepTimerEndDate = nil
        sleepTimerMode = nil
    }

    /// Whether an active end-of-queue timer should stop instead of
    /// advancing (or fetching a continuation) past the last track.
    private var shouldStopForEndOfQueueTimer: Bool {
        guard sleepTimerMode == .endOfQueue else { return false }
        guard let currentIndex, !queue.isEmpty else { return true }
        if repeatMode == .all { return false }
        return queue.index(after: currentIndex) >= queue.endIndex
    }

    func playPause() {
        if isPlaying || (isBuffering && playbackIntended) {
            pause()
        } else {
            resume()
        }
    }

    func resume() {
        resume(
            preservingMinimumVolumePause: false,
            preservingAppVolumePause: false
        )
    }

    private func resume(
        preservingMinimumVolumePause: Bool,
        preservingAppVolumePause: Bool
    ) {
        if !preservingMinimumVolumePause {
            pausedForMinimumVolume = false
            minimumVolumeResumeSuppressed = false
        }
        if !preservingAppVolumePause {
            pausedForAppVolumeZero = false
        }
        playbackIntended = true
        interruptionResumeTask?.cancel()
        interruptionResumeTask = nil
        // While another app still owns the session, keep transfer intent so a
        // later interruption-end / route settle can resume. Clearing the flags
        // here used to drop CarKit / BT reconnect resumes permanently.
        guard !isAudioInterrupted else {
            resumeAfterRouteTransfer = true
            return
        }
        resumeAfterRouteTransfer = false
        routeDisconnectPending = false
        if let pendingID = pendingSoftPauseCompletionTrackID, pendingID == currentTrack?.id {
            guard activateAudioSession() else { return }
            updateOutputToneProfile(reloadIfNeeded: false)
            pendingSoftPauseCompletionTrackID = nil
            advanceAfterCompletion()
            return
        }
        pendingSoftPauseCompletionTrackID = nil
        switch PlaybackResumePolicy.action(
            requiresStreamRefresh: requiresStreamRefresh,
            hasPlayableStream: currentTrack.map { track in
                offlineURLProvider?(track) != nil
                    || StreamURLLoadPolicy.isPlayableRemoteURL(track.streamURL)
            } ?? false,
            canRefreshStream: streamRefreshProvider != nil,
            hasCurrentItem: player.currentItem != nil,
            itemFailed: player.currentItem?.status == .failed,
            loadedTrackMatchesCurrent: loadedTrackID == currentTrack?.id
        ) {
        case .refreshStream:
            if streamRefreshTask != nil {
                cancelStreamRefresh()
                requiresStreamRefresh = true
            }
            refreshCurrentStream(autoplay: true)
            return
        case .reload:
            lastFailedItemIdentifier = nil
            loadCurrentAndPlay()
            return
        case .playExisting:
            break
        }
        guard activateAudioSession() else { return }
        pausedForMinimumVolume = false
        pausedForAppVolumeZero = false
        let shouldRestart = duration > 0 && elapsedTime >= duration - 0.25
        // The disconnect gate prevented a paused route-loss reload. Before
        // an explicit/gate-approved resume, reconcile the actual audio mix
        // against the newly settled route and power requirements.
        updateOutputToneProfile(reloadIfNeeded: false)
        if let item = player.currentItem, let url = (item.asset as? AVURLAsset)?.url {
            let needsTap = shouldAttachAudioProcessing(url: url, isOffline: loadedOfflineTrackID == currentTrack?.id)
            let hasTap = itemHasProcessingTap(item)
            if hasTap && !needsTap {
                // Clearing a tap on an existing AVPlayerItem can permanently
                // mute it; replace at the same position before resuming.
                loadCurrent(autoplay: true, startAt: shouldRestart ? 0 : elapsedTime, automatic: true)
                return
            }
            if needsTap && !hasTap && item.status == .readyToPlay {
                attachAudioProcessing(to: item)
            }
        }
        if shouldRestart { seek(to: 0) }
        player.volume = 1
        configurePlaybackRate()
        player.play()
        isPlaying = true
        publishPlaybackState(force: true)
        scheduleNeighborPreloads()
        handleOutputVolume(
            AVAudioSession.sharedInstance().outputVolume
        )
    }

    func pause() {
        cancelCrossfade()
        pausedForMinimumVolume = false
        pausedForAppVolumeZero = false
        advanceAfterContinuationPrefetch = false
        minimumVolumeResumeSuppressed = false
        resumeAfterRouteTransfer = false
        routeDisconnectPending = false
        playbackIntended = false
        // A pause from the user, the buds or the lock screen outranks any
        // resume still waiting on a route to settle.
        interruptionResumeTask?.cancel()
        interruptionResumeTask = nil
        routeSettleTask?.cancel()
        routeSettleTask = nil
        // A deliberate pause outranks in-flight same-track recovery: otherwise
        // the timer still fires with captured `autoplay: true` and starts the
        // track the user just stopped.
        cancelStreamRefresh()
        isBuffering = false
        logPlayback("pause trackID=\(currentTrack?.id ?? "nil") elapsed=\(String(format: "%.1f", elapsedTime))")
        pausePreservingIntent()
    }

    /// Soft pause used while preparing a share export so AVFoundation media
    /// services are free for `AVAssetReader` without clearing the user's
    /// intent to keep listening afterwards.
    func pauseForShareExport() {
        pausePreservingIntent()
    }

    /// Whether playback the app starts on its own may begin right now —
    /// see `AudioAutoplayGatePolicy`.
    private var allowsAutomaticPlayback: Bool {
        AudioAutoplayGatePolicy.allowsAutomaticPlayback(
            routeDisconnectPending: routeDisconnectPending,
            currentOutputPortTypes: AVAudioSession.sharedInstance()
                .currentRoute.outputs.map(\.portType)
        )
    }

    private func pausePreservingIntent() {
        // Both players must stop during a disconnect/interruption. If the
        // outgoing item ended during overlap, remember the completion only
        // while intent remains and consume it on the next approved resume.
        let pendingID = CrossfadeQueueGuard.pendingCompletionOnSoftPause(
            currentID: currentTrack?.id, previousPendingID: pendingSoftPauseCompletionTrackID,
            outgoingEnded: outgoingCompletedDuringCrossfade, playbackIntended: playbackIntended
        )
        cancelCrossfade(clearPendingCompletion: false)
        pendingSoftPauseCompletionTrackID = pendingID
        player.pause()
        isPlaying = false
        cancelPreloading()
        cancelContinuation()
        historyStore.stats.commitPending()
        // Pausing at 0:44 and being killed must not resume from 0:30.
        persistPlayback()
        publishPlaybackState(force: true)
    }

    func next() {
        queueUndoID = nil
        cancelCrossfade()
        guard let currentIndex, !queue.isEmpty else { return }
        let nextIndex = queue.index(after: currentIndex)
        // Repeat-one only repeats a track that ends by itself. Pressing Next on
        // the last track must continue (or stop) like repeat-off does, not jump
        // back to the first track as repeat-all does.
        if nextIndex >= queue.endIndex, repeatMode != .all {
            if sleepTimerMode == .endOfQueue {
                cancelSleepTimer()
                pause()
                return
            }
            if continuationPrefetchTask != nil {
                advanceAfterContinuationPrefetch = true
                isBuffering = true
                return
            }
            startContinuationIfNeeded()
            return
        }
        cancelContinuation()
        cancelMixRadioRefill()
        cancelStreamRefresh()
        requiresStreamRefresh = false
        didAttemptStreamRefresh = false
        self.currentIndex = nextIndex < queue.endIndex ? nextIndex : 0
        prunePinnedPlayNextIDs()
        resetProgressForTrackTransition()
        persistPlayback()
        loadCurrentAndPlay()
    }

    func previous(restartCurrentIfPlayed: Bool = true) {
        queueUndoID = nil
        cancelCrossfade()
        if restartCurrentIfPlayed, elapsedTime > 4 {
            seek(to: 0)
            return
        }
        guard let currentIndex, !queue.isEmpty else { return }
        cancelContinuation()
        cancelMixRadioRefill()
        cancelStreamRefresh()
        requiresStreamRefresh = false
        didAttemptStreamRefresh = false
        if currentIndex > 0 {
            self.currentIndex = currentIndex - 1
        } else {
            self.currentIndex = repeatMode == .all ? queue.count - 1 : 0
        }
        prunePinnedPlayNextIDs()
        resetProgressForTrackTransition()
        persistPlayback()
        loadCurrentAndPlay()
    }

    func seek(to seconds: TimeInterval) {
        guard seconds.isFinite else { return }
        cancelCrossfade()
        let upperBound = duration.isFinite && duration > 0 ? duration : max(0, seconds)
        let targetSeconds = min(max(0, seconds), upperBound)
        lastListeningElapsedTime = targetSeconds
        let target = CMTime(
            seconds: targetSeconds,
            preferredTimescale: 600
        )
        let isOffline = loadedOfflineTrackID != nil
            && loadedOfflineTrackID == currentTrack?.id
        let tolerance = PlaybackSeekTolerancePolicy.tolerance(
            isOffline: isOffline
        )
        seekGeneration += 1
        let generation = seekGeneration
        let requestedAt = Date()
        let seekingPlayer = player
        let seekingItem = player.currentItem
        let speedAtSeek = settings.playbackSpeed
        pendingSeekGeneration = seekingItem == nil ? nil : generation
        let trackID = currentTrack?.id ?? "-"
        AppLog.shared.info(
            .player,
            "seek requested track=\(trackID) to=\(String(format: "%.1f", targetSeconds)) duration=\(String(format: "%.1f", duration)) offline=\(isOffline) itemStatus=\(player.currentItem?.status.rawValue ?? -1)"
        )
        player.seek(
            to: target,
            toleranceBefore: tolerance,
            toleranceAfter: tolerance
        ) { [weak self] finished in
            Task { @MainActor [weak self] in
                guard let self, self.seekGeneration == generation,
                      self.player === seekingPlayer,
                      self.player.currentItem === seekingItem else { return }
                self.pendingSeekGeneration = nil
                let landed = self.player.currentTime().seconds
                AppLog.shared.info(
                    .player,
                    "seek done track=\(trackID) finished=\(finished) took=\(String(format: "%.2f", Date().timeIntervalSince(requestedAt)))s now=\(landed.isFinite ? String(format: "%.1f", landed) : "nan")"
                )
                if landed.isFinite {
                    self.updateElapsedTime(landed, forceProgressPublish: true)
                    // A seek can finish after a rate change. Reconcile only an
                    // active engine; a concurrent pause still wins.
                    if self.settings.playbackSpeed != speedAtSeek {
                        self.applyPlaybackSpeedPreference(reconcileAfterSeek: true)
                    } else {
                        self.publishPlaybackState(force: true)
                    }
                }
            }
        }
        updateElapsedTime(targetSeconds, forceProgressPublish: true)
        persistPlayback()
        publishPlaybackState(force: true)
    }

    func stop() {
        seekGeneration += 1
        pendingSeekGeneration = nil
        queueUndoID = nil
        cancelCrossfade()
        errorMessage = nil
        pausedForMinimumVolume = false
        pausedForAppVolumeZero = false
        minimumVolumeResumeSuppressed = false
        resumeAfterRouteTransfer = false
        routeDisconnectPending = false
        playbackIntended = false
        playbackGeneration += 1
        dismissPlayer()
        interruptionResumeTask?.cancel()
        interruptionResumeTask = nil
        routeSettleTask?.cancel()
        routeSettleTask = nil
        sessionActivationRetryTask?.cancel()
        sessionActivationRetryTask = nil
        sessionActivationRetryAttempts = 0
        extendedStallGuardBlockedSince = nil
        sleepTask?.cancel()
        sleepTask = nil
        sleepTimerEndDate = nil
        sleepTimerMode = nil
        cancelContinuation()
        cancelMixRadioRefill()
        pinnedPlayNextIDs.removeAll()
        cancelStreamRefresh()
        cancelPreloading()
        player.pause()
        player.replaceCurrentItem(with: nil)
        itemStatusObservation?.invalidate()
        itemStatusObservation = nil
        durationObservation?.invalidate()
        durationObservation = nil
        lastFailedItemIdentifier = nil
        queue = []
        sourceOrderedQueue = []
        continuationSuppressedByUser = false
        defaults.set(false, forKey: "player.continuationSuppressed")
        currentIndex = nil
        queueSource = nil
        queueSeedTrackTitle = nil
        loadedTrackID = nil
        loadedOfflineTrackID = nil
        listenedTrackID = nil
        listenedPlaybackDuration = 0
        lastListeningElapsedTime = nil
        updateElapsedTime(0, forceProgressPublish: true)
        duration = 0
        isPlaying = false
        isBuffering = false
        requiresStreamRefresh = false
        didAttemptStreamRefresh = false
        restoredTrackIDs.removeAll()
        playbackTimelineRate = 0
        nowPlaying.clear()
        lastNowPlayingSecond = -1
        lastPersistedQueueSignature = ""
        defaults.removeObject(forKey: PlaybackSnapshot.key)
        defaults.removeObject(forKey: PlaybackSnapshot.legacyKey)
        defaults.removeObject(forKey: PlaybackSnapshot.elapsedKey)
        try? AVAudioSession.sharedInstance().setActive(
            false,
            options: .notifyOthersOnDeactivation
        )
    }

    private func loadCurrentAndPlay() {
        pausedForMinimumVolume = false
        pausedForAppVolumeZero = false
        minimumVolumeResumeSuppressed = false
        playbackIntended = true
        if let track = currentTrack,
           StreamURLLoadPolicy.shouldBlockRestoreOnRefresh(
            isRestored: restoredTrackIDs.contains(track.id),
            hasOfflineURL: offlineURLProvider?(track) != nil,
            streamURL: track.streamURL
           ) {
            requiresStreamRefresh = true
            didAttemptStreamRefresh = false
            refreshCurrentStream(autoplay: true)
            return
        }
        loadCurrent(autoplay: true, startAt: 0)
    }

    /// - Parameter automatic: `true` when the app is starting playback of
    ///   its own accord — a retry, a stall recovery, a reload after media
    ///   services died. Such a start waits for a route while the
    ///   headphones that were playing are gone, so it cannot land on the
    ///   built-in speaker; a start the user asked for never waits.
    private func loadCurrent(
        autoplay requestedAutoplay: Bool,
        startAt position: TimeInterval,
        automatic: Bool = false
    ) {
        cancelCrossfade()
        let autoplay = requestedAutoplay
            && (!automatic || allowsAutomaticPlayback)
        if requestedAutoplay, !autoplay {
            // Held back by the gate, not given up on: the next route the
            // user connects picks the track back up.
            resumeAfterRouteTransfer = playbackIntended
        }
        guard let track = currentTrack else { return }
        if playbackURLStrategyTrackID != track.id {
            playbackURLStrategy = .automatic
            playbackURLStrategyTrackID = track.id
        }
        let offlineURL = offlineURLProvider?(track)
        let sourceRemoteURL = track.streamURL.flatMap { url in
            StreamURLLoadPolicy.isPlayableRemoteURL(url) ? url : nil
        }
        let remoteURL = sourceRemoteURL.map { resolvePlaybackURL(from: $0) }
        if !didAttemptStreamRefresh,
           StreamCredentialPolicy.shouldRefreshBeforePlay(
            isStale: staleCredentialTrackIDs.contains(track.id),
            hasOfflineURL: offlineURL != nil,
            hasRemoteURL: sourceRemoteURL != nil,
            canRefresh: streamRefreshProvider != nil
           ) {
            requiresStreamRefresh = true
            refreshCurrentStream(
                autoplay: autoplay,
                automatic: automatic
            )
            return
        }
        if offlineURL == nil,
           ProgressiveUpgradePolicy.shouldKeepHuntingForProgressive(
            hlsOnlyRefreshes: hlsOnlyStreamRefreshes
           ),
           StreamQualityPolicy.shouldRefreshHLSBeforePlay(
            sourceURL: sourceRemoteURL,
            playbackURL: remoteURL,
            alreadyRefreshed: didAttemptStreamRefresh
           ),
           streamRefreshProvider != nil {
            refreshCurrentStream(
                autoplay: autoplay,
                automatic: automatic
            )
            return
        }
        guard let url = offlineURL ?? remoteURL else {
            if streamRefreshProvider != nil {
                streamRecoveryAttempts += 1
                if StreamURLLoadPolicy.shouldRetryMissingStream(
                    attempts: streamRecoveryAttempts
                ) {
                    requiresStreamRefresh = true
                    scheduleSameTrackRecovery(
                        autoplay: autoplay,
                        automatic: true
                    )
                    return
                }
                if StreamURLLoadPolicy.shouldAdvanceAfterMissingStream(
                    attempts: streamRecoveryAttempts,
                    advanceOnPlaybackError: advanceOnPlaybackError
                ),
                   advancePastFailedTrackIfPossible() {
                    return
                }
            }
            loadedTrackID = track.id
            updateElapsedTime(0, forceProgressPublish: true)
            duration = track.duration
            errorMessage = L10n.text(
                "no_playable_audio_stream_is_available_for_this_track"
            )
            isPlaying = false
            isBuffering = false
            playbackTimelineRate = 0
            nowPlaying.update(
                track: track,
                elapsedTime: 0,
                rate: 0,
                defaultRate: Float(settings.playbackSpeed),
                queueCount: queue.count,
                queueIndex: currentIndex ?? 0, duration: duration, intendsPlayback: isPlaying
            )
            return
        }
        activePlaybackURL = url
        errorMessage = nil

        playbackGeneration += 1
        let generation = playbackGeneration
        let isOffline = offlineURL != nil
        let item = takePreloadedPlayback(for: track, url: url)
            ?? makePlaybackItem(url: url, isOffline: isOffline)
        configurePitch(for: item)
        let wantsAudioTap = shouldAttachAudioProcessing(
            url: url,
            isOffline: isOffline
        )
        player.allowsExternalPlayback = AudioProcessingRoutePolicy
            .allowsExternalPlayback(requiresAudioTap: wantsAudioTap)
        // Defer mix attach until tracks exist (readyToPlay). Premature
        // AVAudioMix on remote progressive / empty-track assets fails the
        // item - especially after CarKit media-services resets.
        item.audioMix = AVMutableAudioMix()
        itemStatusObservation?.invalidate()
        lastFailedItemIdentifier = nil
        observeDuration(of: item)
        itemStatusObservation = item.observe(
            \.status,
            options: [.initial, .new]
        ) { [weak self] item, _ in
            Task { @MainActor in
                guard let self,
                      generation == self.playbackGeneration,
                      self.player.currentItem === item else {
                    return
                }
                switch item.status {
                case .readyToPlay:
                    let measuredDuration = item.duration.seconds
                    if measuredDuration.isFinite && measuredDuration > 0 { self.duration = measuredDuration }
                    self.publishPlaybackState(force: true)
                    self.isBuffering = false
                    self.streamRecoveryAttempts = 0
                    self.didAttemptStreamRefresh = false
                    self.stallStartedAt = nil
                    self.lastFailedItemIdentifier = nil
                    self.cancelStreamRecovery()
                    if wantsAudioTap {
                        self.attachAudioProcessing(to: item)
                    }
                    self.playbackReadyHandler?(track, isOffline)
                    self.scheduleNeighborPreloads()
                    if position > 0 {
                        self.seek(to: min(position, self.duration))
                    }
                case .failed:
                    self.isPlaying = false
                    self.isBuffering = false
                    let identifier = ObjectIdentifier(item)
                    guard self.lastFailedItemIdentifier != identifier else {
                        return
                    }
                    self.lastFailedItemIdentifier = identifier
                    self.handleItemFailure(item.error)
                case .unknown:
                    self.isBuffering = true
                @unknown default:
                    self.isBuffering = false
                }
            }
        }
        player.replaceCurrentItem(with: item)
        configurePlaybackRate()
        loadedTrackID = track.id
        loadedOfflineTrackID = isOffline ? track.id : nil
        updateElapsedTime(position, forceProgressPublish: true)
        duration = track.duration
        let shouldAutoplay = autoplay && activateAudioSession()
        if shouldAutoplay {
            pausedForMinimumVolume = false
            player.volume = 1
            player.play()
            isPlaying = true
            isBuffering = true
            handleOutputVolume(
                AVAudioSession.sharedInstance().outputVolume
            )
        } else {
            isPlaying = false
            isBuffering = false
        }
        playbackTimelineRate = nowPlayingRate
        nowPlaying.update(
            track: track,
            elapsedTime: position,
            rate: nowPlayingRate,
            defaultRate: Float(settings.playbackSpeed),
            queueCount: queue.count,
            queueIndex: currentIndex ?? 0, duration: duration, intendsPlayback: isPlaying
        )
        persistPlayback()
    }

    private func makePlaybackItem(
        url: URL,
        isOffline: Bool
    ) -> AVPlayerItem {
        let item = AVPlayerItem(
            asset: makePlaybackAsset(url: url, isOffline: isOffline)
        )
        item.preferredForwardBufferDuration =
            NetworkAdaptiveBufferPolicy.preferredForwardBuffer(
                for: currentNetworkCondition
            )
        item.preferredPeakBitRate = StreamQualityPolicy.preferredPeakBitRate(
            preferHighQuality: preferHighQuality
        )
        return item
    }

    private func applyStreamQualityPreference() {
        player.currentItem?.preferredPeakBitRate =
            StreamQualityPolicy.preferredPeakBitRate(
                preferHighQuality: preferHighQuality
            )
    }

    private func resolvePlaybackURL(from url: URL) -> URL {
        // Whether processing will actually run, not merely whether the user
        // switched it on: `allowRealtimeAudioProcessing` already withholds
        // the tap under Low Power Mode and thermal pressure, so those states
        // do not force a rewrite for a tap that will not attach anyway.
        let requiresAudioProcessing = PlaybackResourcePolicy
            .allowRealtimeAudioProcessing(
                requiresAudioTap: equalizer.requiresAudioTap
            )
        return StreamQualityPolicy.playbackURL(
            url,
            preferHighQuality: preferHighQuality,
            requiresAudioProcessing: requiresAudioProcessing,
            allowProgressiveUpgrade: playbackURLStrategy == .automatic
                && ProgressiveUpgradePolicy.allowsUpgrade(
                    from: url,
                    refusedCDNs: cdnsRefusingProgressiveUpgrade
                )
                && PlaybackResourcePolicy.allowProgressiveStreamUpgrade(
                    preferHighQuality: preferHighQuality,
                    requiresAudioProcessing: requiresAudioProcessing
                )
        )
    }

    private func makePlaybackAsset(
        url: URL,
        isOffline: Bool
    ) -> AVURLAsset {
        let asset: AVURLAsset
        if isOffline {
            asset = AVURLAsset(url: url)
        } else {
            var headers = [
                "Referer": "https://vk.com/",
                "Origin": "https://vk.com"
            ]
            if let streamUserAgent {
                headers["User-Agent"] = streamUserAgent
            }
            asset = AVURLAsset(
                url: url,
                options: ["AVURLAssetHTTPHeaderFieldsKey": headers]
            )
        }
        return asset
    }

    private func attachAudioProcessing(to item: AVPlayerItem) {
        guard equalizer.requiresAudioTap,
              let tap = equalizer.makeTap() else {
            return
        }
        // Bind the tap to a concrete audio track — required for remote
        // progressive URLs. Empty track lists (typical HLS) mean DSP cannot
        // run; leave the item unprocessed rather than failing playback.
        let audioTrack = item.tracks
            .compactMap(\.assetTrack)
            .first { $0.mediaType == .audio }
        guard let audioTrack else {
            player.allowsExternalPlayback = AudioProcessingRoutePolicy
                .allowsExternalPlayback(requiresAudioTap: false)
            return
        }
        let parameters = AVMutableAudioMixInputParameters(track: audioTrack)
        parameters.audioTapProcessor = tap
        let mix = AVMutableAudioMix()
        mix.inputParameters = [parameters]
        item.audioMix = mix
    }

    private func scheduleNeighborPreloads() {
        guard playbackIntended, !isAudioInterrupted,
              DecorativeWorkPolicy.allowsSpeculativeWork else {
            cancelPreloading()
            return
        }
        maybeStartContinuationPrefetch()
        let lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
        let remotePreloadingAllowed = canPreloadPlayback()
        if !lowPowerMode, remotePreloadingAllowed {
            prefetchNeighborArtwork()
        } else {
            artworkPrefetchTask?.cancel()
            artworkPrefetchTask = nil
        }
        guard !lowPowerMode, DecorativeWorkPolicy.allowsSpeculativeWork,
              let nextIndex = PlaybackPreloadPolicy.nextIndex(
                queueCount: queue.count,
                currentIndex: currentIndex,
                repeatMode: repeatMode
              ),
              queue.indices.contains(nextIndex) else {
            invalidatePreloadedPlayback()
            return
        }
        let track = queue[nextIndex]
        if preloadStreamRefreshTrackID == track.id,
           preloadStreamRefreshTask != nil {
            return
        }
        if let refreshTrackID = preloadStreamRefreshTrackID,
           refreshTrackID != track.id {
            preloadStreamRefreshTask?.cancel()
            preloadStreamRefreshTask = nil
            preloadStreamRefreshTrackID = nil
            preloadStreamRefreshID = nil
        }
        let offlineURL = offlineURLProvider?(track)
        guard (offlineURL != nil || remotePreloadingAllowed),
              offlineURL != nil || !restoredTrackIDs.contains(track.id),
              let sourceURL = offlineURL ?? track.streamURL else {
            invalidatePreloadedPlayback()
            return
        }
        let url = offlineURL ?? resolvePlaybackURL(from: sourceURL)
        if offlineURL == nil,
           ProgressiveUpgradePolicy.shouldKeepHuntingForProgressive(
            hlsOnlyRefreshes: hlsOnlyStreamRefreshes
           ),
           StreamQualityPolicy.shouldRefreshHLSBeforePlay(
            sourceURL: track.streamURL,
            playbackURL: url,
            alreadyRefreshed: attemptedPreloadRefreshes.contains(
                Self.preloadRefreshKey(trackID: track.id, url: url)
            )
           ),
           streamRefreshProvider != nil {
            startPreloadStreamRefresh(track: track, playlistURL: url)
            return
        }
        if let existing = preloadedPlayback,
           PlaybackPreloadPolicy.isValid(
            trackID: track.id,
            url: url,
            preparedTrackID: existing.trackID,
            preparedURL: existing.url,
            preparedAt: existing.preparedAt
           ) {
            return
        }

        invalidatePreloadedPlayback()
        let asset = makePlaybackAsset(
            url: url,
            isOffline: offlineURL != nil
        )
        let item = AVPlayerItem(asset: asset)
        // Streaming-service-style preload: warm only the first ~10s of
        // the next track so skip / auto-advance feels instant, without
        // downloading (and holding in memory) the whole file the way a
        // full prefetch would.
        item.preferredForwardBufferDuration =
            PlaybackPreloadPolicy.forwardBufferDuration(
                isActivePlayback: false,
                condition: currentNetworkCondition
            )
        let slot = PreloadedPlayback(
            trackID: track.id,
            url: url,
            asset: asset,
            item: item
        )
        preloadedPlayback = slot
        preloadGeneration += 1
        let generation = preloadGeneration
        preloadAssetTask = Task { [weak self] in
            do {
                let isPlayable = try await asset.load(.isPlayable)
                try Task.checkCancellation()
                guard let self,
                      generation == self.preloadGeneration,
                      self.preloadedPlayback === slot else {
                    return
                }
                self.preloadAssetTask = nil
                if isPlayable {
                    slot.isReady = true
                } else {
                    self.recoverPreloadAfterFailure(slot)
                }
            } catch is CancellationError {
                return
            } catch {
                guard let self,
                      generation == self.preloadGeneration,
                      self.preloadedPlayback === slot else {
                    return
                }
                self.preloadAssetTask = nil
                self.recoverPreloadAfterFailure(slot)
            }
        }
    }

    private func takePreloadedPlayback(
        for track: Track,
        url: URL
    ) -> AVPlayerItem? {
        guard let slot = preloadedPlayback,
              slot.isReady,
              PlaybackPreloadPolicy.isValid(
                trackID: track.id,
                url: url,
                preparedTrackID: slot.trackID,
                preparedURL: slot.url,
                preparedAt: slot.preparedAt
              ) else {
            if preloadedPlayback != nil {
                invalidatePreloadedPlayback()
            }
            return nil
        }
        preloadGeneration += 1
        preloadAssetTask?.cancel()
        preloadAssetTask = nil
        preloadedPlayback = nil
        let item = slot.item
        // Promote from the ~10s warm-up buffer to the normal streaming
        // buffer now that this item is about to become the actively
        // playing one (see `StreamFailureRetryPolicy` for why 30s).
        item.preferredForwardBufferDuration =
            PlaybackPreloadPolicy.forwardBufferDuration(
                isActivePlayback: true,
                condition: currentNetworkCondition
            )
        item.preferredPeakBitRate = StreamQualityPolicy.preferredPeakBitRate(
            preferHighQuality: preferHighQuality
        )
        return item
    }

    private func invalidatePreloadedPlayback() {
        preloadGeneration += 1
        preloadAssetTask?.cancel()
        preloadAssetTask = nil
        preloadedPlayback = nil
    }

    private func recoverPreloadAfterFailure(
        _ slot: PreloadedPlayback
    ) {
        let trackID = slot.trackID
        let failedURL = slot.url
        invalidatePreloadedPlayback()
        guard !failedURL.isFileURL,
              let track = queue.first(where: { $0.id == trackID }) else {
            return
        }
        startPreloadStreamRefresh(track: track, playlistURL: failedURL)
    }

    /// Whether asking VK for a fresh payload actually produced a progressive
    /// file. Only a refresh that started from an HLS URL was a hunt at all —
    /// a stale-credential refresh says nothing about what this account's CDN
    /// is willing to serve.
    private func noteStreamRefreshOutcome(previous: Track, refreshed: Track) {
        guard let previousURL = previous.streamURL,
              StreamQualityPolicy.isHLSStream(previousURL) else { return }
        let updated = ProgressiveUpgradePolicy.hlsRefreshAttemptsAfter(
            previous: hlsOnlyStreamRefreshes,
            refreshedURL: refreshed.streamURL
        )
        if updated == ProgressiveUpgradePolicy.hlsRefreshPatience,
           updated != hlsOnlyStreamRefreshes {
            logPlayback(
                "vk keeps answering with HLS; no longer refreshing streams to hunt for progressive audio"
            )
        }
        hlsOnlyStreamRefreshes = updated
    }

    private static func preloadRefreshKey(trackID: String, url: URL) -> String {
        "\(trackID)#\(url.absoluteString)"
    }

    /// One `audio.getById` for the upcoming track when the resolved URL is
    /// still HLS, so skip / crossfade can warm a progressive MP3 instead.
    private func startPreloadStreamRefresh(track: Track, playlistURL: URL) {
        guard !playlistURL.isFileURL,
              preloadStreamRefreshTask == nil,
              let provider = streamRefreshProvider else {
            return
        }
        let trackID = track.id
        let refreshKey = Self.preloadRefreshKey(
            trackID: trackID,
            url: playlistURL
        )
        guard attemptedPreloadRefreshes.insert(refreshKey).inserted else {
            return
        }
        invalidatePreloadedPlayback()
        let refreshID = UUID()
        preloadStreamRefreshTrackID = trackID
        preloadStreamRefreshID = refreshID
        preloadStreamRefreshTask = Task { @MainActor [weak self] in
            defer {
                if let self,
                   self.preloadStreamRefreshID == refreshID {
                    self.preloadStreamRefreshTask = nil
                    self.preloadStreamRefreshTrackID = nil
                    self.preloadStreamRefreshID = nil
                }
            }
            do {
                let refreshed = try await provider(track)
                try Task.checkCancellation()
                guard let self,
                      self.preloadStreamRefreshID == refreshID,
                      let nextIndex = PlaybackPreloadPolicy.nextIndex(
                        queueCount: self.queue.count,
                        currentIndex: self.currentIndex,
                        repeatMode: self.repeatMode
                      ),
                      self.queue.indices.contains(nextIndex),
                      self.queue[nextIndex].id == trackID else {
                    return
                }
                self.noteStreamRefreshOutcome(
                    previous: self.queue[nextIndex],
                    refreshed: refreshed
                )
                self.queue[nextIndex] = refreshed
                self.restoredTrackIDs.remove(trackID)
                self.staleCredentialTrackIDs.remove(trackID)
                self.persistPlayback()
                self.scheduleNeighborPreloads()
            } catch is CancellationError {
                self?.attemptedPreloadRefreshes.remove(refreshKey)
            } catch {
                self?.scheduleNeighborPreloads()
            }
        }
    }

    private func prefetchNeighborArtwork() {
        guard let currentIndex,
              queue.indices.contains(currentIndex) else {
            return
        }
        var neighbors: [Track] = []
        if currentIndex > 0 {
            neighbors.append(queue[currentIndex - 1])
        } else if repeatMode == .all, queue.count > 1 {
            neighbors.append(queue[queue.count - 1])
        }
        if let nextIndex = PlaybackPreloadPolicy.nextIndex(
            queueCount: queue.count,
            currentIndex: currentIndex,
            repeatMode: repeatMode
        ) {
            let next = queue[nextIndex]
            if !neighbors.contains(where: { $0.id == next.id }) {
                neighbors.append(next)
            }
        }
        artworkPrefetchTask?.cancel()
        guard let artworkPrefetchHandler, !neighbors.isEmpty else {
            artworkPrefetchTask = nil
            return
        }
        artworkPrefetchTask = Task {
            await artworkPrefetchHandler(neighbors)
        }
    }

    @discardableResult
    private func configureAudioSession() -> Bool {
        let configured = PlaybackAudioSessionPolicy.configure()
        audioSessionConfigured = configured
        return configured
    }

    private func activateAudioSession() -> Bool {
        guard audioSessionConfigured || configureAudioSession() else {
            errorMessage = L10n.text(
                "could_not_prepare_background_playback"
            )
            return false
        }
        do {
            try AVAudioSession.sharedInstance().setActive(true, options: [])
            sessionActivationRetryAttempts = 0
            sessionActivationRetryTask?.cancel()
            sessionActivationRetryTask = nil
            return true
        } catch {
            errorMessage = L10n.text("could_not_start_audio_close_the_other_audio_app_and_try_again")
            scheduleSessionActivationRetry()
            return false
        }
    }

    /// A `setActive(true)` throw right after a call ends or media services
    /// reset is usually the session still winding down, not a permanent
    /// failure. Retries a bounded number of times with a small capped
    /// delay; success resumes playback if the user still wants it playing,
    /// and exhaustion leaves the error already surfaced above in place
    /// without retrying forever or crashing.
    private func scheduleSessionActivationRetry() {
        guard playbackIntended,
              SessionActivationRetryPolicy.shouldRetry(
                  attempt: sessionActivationRetryAttempts
              ) else {
            sessionActivationRetryAttempts = 0
            return
        }
        sessionActivationRetryTask?.cancel()
        sessionActivationRetryAttempts += 1
        let delay = SessionActivationRetryPolicy.retryDelay(
            forAttempt: sessionActivationRetryAttempts
        )
        let generation = playbackGeneration
        sessionActivationRetryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self,
                  !Task.isCancelled,
                  generation == self.playbackGeneration,
                  self.playbackIntended,
                  !self.isPlaying else {
                return
            }
            self.sessionActivationRetryTask = nil
            if self.activateAudioSession() {
                self.errorMessage = nil
                self.resume()
            }
        }
    }

    private func configureRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.isEnabled = true
        center.pauseCommand.isEnabled = true
        center.togglePlayPauseCommand.isEnabled = true
        center.nextTrackCommand.isEnabled = true
        center.previousTrackCommand.isEnabled = true
        center.changePlaybackPositionCommand.isEnabled = true
        center.changePlaybackRateCommand.isEnabled = true
        center.changePlaybackRateCommand.supportedPlaybackRates = PlaybackSpeedPolicy.rates.map { NSNumber(value: $0) }

        registrations.removeRemoteCommands()
        add(center.playCommand) { [weak self] _ in
            self?.enqueueRemoteCommand(.play)
            return .success
        }
        add(center.pauseCommand) { [weak self] _ in
            self?.enqueueRemoteCommand(.pause)
            return .success
        }
        add(center.togglePlayPauseCommand) { [weak self] _ in
            self?.enqueueRemoteCommand(.toggle)
            return .success
        }
        add(center.nextTrackCommand) { [weak self] _ in
            self?.enqueueRemoteCommand(.next)
            return .success
        }
        add(center.previousTrackCommand) { [weak self] _ in
            self?.enqueueRemoteCommand(.previous)
            return .success
        }
        add(center.changePlaybackPositionCommand) { [weak self] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent
            else {
                return .commandFailed
            }
            self?.enqueueRemoteCommand(.seek(event.positionTime))
            return .success
        }

        add(center.changePlaybackRateCommand) { [weak self] event in
            guard let event = event as? MPChangePlaybackRateCommandEvent else { return .commandFailed }
            let rate = Double(event.playbackRate)
            guard PlaybackSpeedPolicy.acceptsRemoteRate(rate) else { return .commandFailed }
            Task { @MainActor [weak self] in self?.settings.playbackSpeed = rate }
            return .success
        }

        // Shuffle / repeat / like are what a car's Now Playing screen and
        // the lock screen offer next to the transport buttons.
        center.changeShuffleModeCommand.isEnabled = true
        center.changeRepeatModeCommand.isEnabled = true
        center.likeCommand.isEnabled = true
        center.likeCommand.localizedTitle = L10n.text("track_is_in_your_library")
        add(center.changeShuffleModeCommand) { [weak self] event in
            guard let event = event as? MPChangeShuffleModeCommandEvent
            else {
                return .commandFailed
            }
            let wanted = event.shuffleType != .off
            Task { @MainActor [weak self] in
                guard let self, self.shuffleEnabled != wanted else { return }
                self.toggleShuffle()
            }
            return .success
        }
        add(center.changeRepeatModeCommand) { [weak self] event in
            guard let event = event as? MPChangeRepeatModeCommandEvent
            else {
                return .commandFailed
            }
            let wanted: RepeatMode
            switch event.repeatType {
            case .one: wanted = .one
            case .all: wanted = .all
            default: wanted = .off
            }
            Task { @MainActor [weak self] in
                self?.setRepeatMode(wanted)
            }
            return .success
        }
        add(center.likeCommand) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self,
                      let track = self.currentTrack,
                      let setLiked = self.remoteSetLiked else { return }
                let isLiked = self.remoteIsLiked?(track) ?? false
                if await setLiked(track, !isLiked),
                   self.currentTrack?.id == track.id {
                    MPRemoteCommandCenter.shared().likeCommand.isActive =
                        !isLiked
                }
            }
            return .success
        }
        publishRemoteModes()
    }

    /// Tells the system what shuffle and repeat are set to, so a car
    /// display shows the real state rather than its own guess.
    private func publishRemoteModes() {
        let center = MPRemoteCommandCenter.shared()
        center.changeShuffleModeCommand.currentShuffleType =
            shuffleEnabled ? .items : .off
        switch repeatMode {
        case .off: center.changeRepeatModeCommand.currentRepeatType = .off
        case .all: center.changeRepeatModeCommand.currentRepeatType = .all
        case .one: center.changeRepeatModeCommand.currentRepeatType = .one
        }
    }

    /// Keeps the removal token next to the command it belongs to, so the
    /// shared command centre can be cleaned up when the player goes away.
    private func add(
        _ command: MPRemoteCommand,
        handler: @escaping @Sendable (MPRemoteCommandEvent)
            -> MPRemoteCommandHandlerStatus
    ) {
        registrations.remoteCommands.append(
            (command, command.addTarget(handler: handler))
        )
    }

    /// Headphone / CarKit remotes often deliver pause+toggle in one burst.
    /// Coalesce on the main actor so the second command cannot undo the first.
    nonisolated private func enqueueRemoteCommand(
        _ command: RemoteCommandCoalescing.Command
    ) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            pendingRemoteCommand = RemoteCommandCoalescing.merge(
                pending: pendingRemoteCommand,
                incoming: command
            )
            remoteCommandFlushTask?.cancel()
            remoteCommandFlushTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 40_000_000)
                guard let self,
                      !Task.isCancelled,
                      let command = pendingRemoteCommand else {
                    return
                }
                pendingRemoteCommand = nil
                applyRemoteCommand(command)
            }
        }
    }

    private func applyRemoteCommand(
        _ command: RemoteCommandCoalescing.Command
    ) {
        switch command {
        case .play:
            resume()
        case .pause:
            pause()
        case .toggle:
            playPause()
        case .next:
            next()
        case .previous:
            previous()
        case let .seek(time):
            seek(to: time)
        }
    }

    private func observeDuration(of item: AVPlayerItem) {
        durationObservation?.invalidate()
        durationObservation = item.observe(\.duration, options: [.new]) { [weak self] item, _ in
            Task { @MainActor [weak self] in
                guard let self, self.player.currentItem === item,
                      self.loadedTrackID == self.currentTrack?.id else { return }
                let seconds = item.duration.seconds
                guard seconds.isFinite, seconds > 0,
                      abs(self.duration - seconds) >= 0.25 else { return }
                self.duration = seconds
                self.publishPlaybackState(force: true)
            }
        }
    }

    private func configurePlayerInstance() {
        timeControlObservation?.invalidate()
        let observedPlayer = player
        timeControlObservation = observedPlayer.observe(\.timeControlStatus, options: [.new]) { [weak self, weak observedPlayer] _, _ in
            Task { @MainActor [weak self, weak observedPlayer] in
                guard let self, let observedPlayer, self.player === observedPlayer,
                      self.loadedTrackID == self.currentTrack?.id,
                      observedPlayer.currentItem != nil else { return }
                if self.pendingSeekGeneration == nil {
                    let position = observedPlayer.currentTime().seconds
                    if position.isFinite { self.updateElapsedTime(position) }
                }
                self.isBuffering = self.isPlaying && observedPlayer.timeControlStatus == .waitingToPlayAtSpecifiedRate
                // A stalled media clock may stop periodic callbacks completely.
                self.publishPlaybackState(force: true)
            }
        }
        player.automaticallyWaitsToMinimizeStalling = true
        configurePlaybackRate()
        player.volume = 1
        player.allowsExternalPlayback = AudioProcessingRoutePolicy
            .allowsExternalPlayback(
                requiresAudioTap: equalizer.requiresAudioTap
            )
    }

    private func configurePitch(for item: AVPlayerItem) {
        let algorithm: AVAudioTimePitchAlgorithm
        if settings.preservesPlaybackPitch {
            algorithm = settings.playbackSpeed == PlaybackSpeedPolicy.normal ? .timeDomain : .spectral
        } else {
            algorithm = .varispeed
        }
        if item.audioTimePitchAlgorithm != algorithm { item.audioTimePitchAlgorithm = algorithm }
    }

    private func configurePlaybackRate() {
        let rate = Float(settings.playbackSpeed)
        if player.defaultRate != rate { player.defaultRate = rate }
        if let item = player.currentItem { configurePitch(for: item) }
    }

    private func observePlaybackSpeed() {
        playbackSpeedObservation = ObservationLoop.start(observing: { [weak self] in
            guard let self else { return }
            _ = self.settings.playbackSpeed
            _ = self.settings.preservesPlaybackPitch
            _ = self.settings.crossfadeEnabled
        }, apply: { [weak self] in
            self?.applyPlaybackSpeedPreference()
        })
    }

    private func applyPlaybackSpeedPreference(reconcileAfterSeek: Bool = false) {
        let previousDefault = player.defaultRate
        let requestedRate = Float(settings.playbackSpeed)
        let rateNeedsUpdate = previousDefault != requestedRate || (reconcileAfterSeek && player.rate != requestedRate)
        let shouldChangeLiveRate = rateNeedsUpdate && PlaybackSpeedPolicy.canApplyLiveRate(
            isPlaying: isPlaying,
            playbackIntended: playbackIntended,
            engineIsActive: player.timeControlStatus != .paused,
            currentItemMatches: player.currentItem != nil && loadedTrackID == currentTrack?.id && currentTrack != nil,
            isInterrupted: isAudioInterrupted,
            automaticPlaybackAllowed: allowsAutomaticPlayback
        )
        configurePlaybackRate()
        // Turning speed away from 1× (or crossfade off) must dismantle any
        // pending/prepared fade; neither a paused track nor a route-gated
        // track can be resumed by a preference change.
        if !crossfadeEnabled, incomingPlayer != nil || isCrossfading {
            if cancelCrossfadePreservingCompletion() {
                advanceAfterCompletion()
                return
            }
        }
        if let item = incomingPlayer?.currentItem { configurePitch(for: item) }
        if shouldChangeLiveRate {
            // Avoid attributing a clock sample spanning two different speeds
            // to the newer one when calculating real listening minutes.
            lastListeningElapsedTime = nil
            player.rate = requestedRate
        }
        if currentTrack != nil { publishPlaybackState(force: true) }
    }

    private func observeSettings() {
        settingsObservation = ObservationLoop.start(observing: { [weak self] in
            guard let self else { return }
            _ = self.settings.equalizerEnabled
            _ = self.settings.equalizerGains
            _ = self.settings.equalizerPreamp
            _ = self.settings.loudnessNormalization
            _ = self.settings.dynamicRangeCompression
            _ = self.settings.spatialAudioEnabled
            _ = self.settings.spatialAudioIntensity
            _ = self.settings.headphoneCrossfeedEnabled
            _ = self.settings.headphoneCrossfeedIntensity
            _ = self.settings.resumeOnBluetoothConnection
            _ = self.settings.pauseAtMinimumVolume
            _ = self.settings.advanceOnPlaybackError
            _ = self.settings.preferHighQuality
        }, apply: { [weak self] in
            guard let self else { return }
            let enabled = self.settings.equalizerEnabled
            let gains = self.settings.equalizerGains
            let preamp = self.settings.equalizerPreamp
            let loudness = self.settings.loudnessNormalization
            let drc = self.settings.dynamicRangeCompression
            let spatialAudio = self.settings.spatialAudioEnabled
            let spatialIntensity = self.settings.spatialAudioIntensity
            let crossfeed = self.settings.headphoneCrossfeedEnabled
            let crossfeedIntensity = self.settings.headphoneCrossfeedIntensity
            self.resumeOnBluetoothConnection =
                self.settings.resumeOnBluetoothConnection
            self.pauseAtMinimumVolume = self.settings.pauseAtMinimumVolume
            self.advanceOnPlaybackError = self.settings.advanceOnPlaybackError
            let highQuality = self.settings.preferHighQuality
            self.handleOutputVolume(
                AVAudioSession.sharedInstance().outputVolume
            )

            self.equalizerApplyTask?.cancel()
            self.equalizerApplyTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(80))
                guard !Task.isCancelled, let self else { return }
                let requiredTap = self.equalizer.requiresAudioTap
                self.equalizer.update(
                    enabled: enabled,
                    gains: gains,
                    preamp: preamp,
                    loudnessNorm: loudness,
                    dynamicRangeCompression: drc,
                    spatialAudio: spatialAudio,
                    spatialIntensity: spatialIntensity,
                    crossfeed: crossfeed,
                    crossfeedIntensity: crossfeedIntensity
                )
                let requiresEffectiveTap = self.effectiveRequiresAudioTap(
                    url: (self.player.currentItem?.asset as? AVURLAsset)?.url,
                    isOffline: self.loadedOfflineTrackID == self.currentTrack?.id
                )
                self.player.allowsExternalPlayback = AudioProcessingRoutePolicy
                    .allowsExternalPlayback(
                        requiresAudioTap: requiresEffectiveTap || self.itemHasProcessingTap(self.player.currentItem)
                    )
                if !self.routeDisconnectPending, !self.isAudioInterrupted,
                   self.pendingSoftPauseCompletionTrackID == nil,
                   requiredTap != self.equalizer.requiresAudioTap, self.player.currentItem != nil {
                    self.reloadCurrentItemForAudioProcessing()
                }
                if self.preferHighQuality != highQuality {
                    self.preferHighQuality = highQuality
                    self.applyStreamQualityPreference()
                }
            }
        })
    }

    private func observePlayer() {
        installPeriodicTimeObserver()

        let center = NotificationCenter.default
        registrations.notifications.append(center.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let finished = IsolatedPlayerItem(
                item: notification.object as? AVPlayerItem,
                error: nil
            )
            Task { @MainActor in
                guard let self, let finishedItem = finished.item,
                      finishedItem === self.player.currentItem else { return }
                if self.isCrossfading {
                    self.outgoingCompletedDuringCrossfade = true
                    return
                }
                self.advanceAfterCompletion()
            }
        })
        registrations.notifications.append(center.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let failed = IsolatedPlayerItem(
                item: notification.object as? AVPlayerItem,
                error: notification.userInfo?[
                    AVPlayerItemFailedToPlayToEndTimeErrorKey
                ] as? Error
            )
            Task { @MainActor in
                guard let self,
                      let failedItem = failed.item,
                      failedItem === self.player.currentItem else {
                    return
                }
                self.isPlaying = false
                self.isBuffering = false
                let identifier = ObjectIdentifier(failedItem)
                guard self.lastFailedItemIdentifier != identifier else {
                    return
                }
                self.lastFailedItemIdentifier = identifier
                self.handleItemFailure(failed.error)
            }
        })
        // Deliberately unfiltered (`object: nil`). There is exactly one
        // `AVAudioSession` per process, so naming it as the sender buys no
        // selectivity — but it does mean any of these the system posts
        // without that sender, or with an internal one, is silently
        // dropped. Automatic Ear Detection is the case that costs: it
        // arrives as an interruption while the buds stay the route, so a
        // missed notification is a pause that never happens and no other
        // branch can recover it.
        registrations.notifications.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let boxed = IsolatedNotification(raw: notification)
            Task { @MainActor in
                self?.handleInterruption(boxed.raw)
            }
        })
        registrations.notifications.append(center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let boxed = IsolatedNotification(raw: notification)
            Task { @MainActor in
                self?.handleRouteChange(boxed.raw)
            }
        })
        registrations.notifications.append(center.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleMediaServicesReset()
            }
        })
        registrations.notifications.append(center.addObserver(
            forName: .NSProcessInfoPowerStateDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handlePlaybackResourceConstraintsChanged()
            }
        })
        registrations.notifications.append(center.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handlePlaybackResourceConstraintsChanged()
            }
        })
        outputVolumeObservation = AVAudioSession.sharedInstance().observe(
            \.outputVolume,
            options: [.initial, .new]
        ) { [weak self] _, _ in
            Task { @MainActor in
                self?.handleOutputVolume(
                    AVAudioSession.sharedInstance().outputVolume
                )
            }
        }
    }

    /// RootView reports whether the UI is on screen. Backgrounded, the clock
    /// ticks slower — see `PlaybackClockPolicy`.
    func setInterfaceActive(_ active: Bool) {
        guard isInterfaceActive != active else { return }
        isInterfaceActive = active
        registrations.removePeriodicTime()
        installPeriodicTimeObserver()
    }

    private var timeObserverInterval: TimeInterval {
        PlaybackClockPolicy.interval(
            interfaceActive: isInterfaceActive,
            crossfadeEnabled: !isInterfaceActive && needsFastCrossfadeClock
        )
    }

    private var needsFastCrossfadeClock: Bool {
        guard crossfadeEnabled, isPlaying,
              duration > PlaybackTransitionPolicy.normalizedDuration(settings.crossfadeDuration) * 3 else { return false }
        if isCrossfading { return true }
        // Do not resolve queue URLs throughout the whole track.
        guard PlaybackClockPolicy.needsFastCrossfadeClock(
            eligible: true, remaining: duration - elapsedTime,
            fadeSeconds: settings.crossfadeDuration
        ), let upcoming = upcomingPlayback() else { return false }
        let currentURL = (player.currentItem?.asset as? AVURLAsset)?.url
            ?? activePlaybackURL
        return PlaybackTransitionPolicy.allowsCrossfade(
            userEnabled: crossfadeEnabled,
            currentURL: currentURL, nextURL: upcoming.url,
            requiresAudioTap: equalizer.requiresAudioTap,
            lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled,
            thermalState: ProcessInfo.processInfo.thermalState
        )
    }

    private func installPeriodicTimeObserver() {
        let observedPlayer = player
        let installedInterval = timeObserverInterval
        let token = observedPlayer.addPeriodicTimeObserver(
            forInterval: CMTime(
                seconds: installedInterval,
                preferredTimescale: 600
            ),
            queue: .main
        ) { [weak self] time in
            guard let self else { return }
            MainActor.assumeIsolated {
                guard self.player === observedPlayer,
                      self.loadedTrackID == self.currentTrack?.id,
                      self.player.currentItem != nil else {
                    return
                }
                let newElapsed = max(
                    0,
                    time.seconds.isFinite ? time.seconds : 0
                )
                if self.pendingSeekGeneration != nil {
                    // A seek is still landing: this tick may predate it.
                } else {
                    self.updateElapsedTime(newElapsed)
                }
                if let seconds = self.player.currentItem?.duration.seconds,
                   seconds.isFinite,
                   abs(self.duration - seconds) >= 0.25 {
                    self.duration = seconds
                }
                self.sampleListeningProgress(interval: installedInterval)
                self.maybeAdvanceWithCrossfade()
                let buffering = self.isPlaying
                    && self.player.timeControlStatus
                        == .waitingToPlayAtSpecifiedRate
                if buffering {
                    if self.stallStartedAt == nil {
                        self.stallStartedAt = Date()
                        self.logPlayback(
                            "stall started reason=\(self.player.reasonForWaitingToPlay?.rawValue ?? "n/a")"
                                + " network=\(self.currentNetworkCondition)"
                        )
                    } else if let started = self.stallStartedAt,
                              Date().timeIntervalSince(started)
                                >= StreamFailureRetryPolicy
                                .stallRecoveryThreshold {
                        self.stallStartedAt = nil
                        self.recoverFromExtendedStall()
                    }
                } else {
                    self.stallStartedAt = nil
                }
                if self.isBuffering != buffering {
                    self.isBuffering = buffering
                }
                self.publishPlaybackState()
                let wholeSecond = Int(self.elapsedTime)
                if PlaybackClockPolicy.shouldPersist(
                    wholeSecond: wholeSecond,
                    lastPersistedSecond: self.lastPersistedSecond
                ) {
                    self.lastPersistedSecond = wholeSecond
                    self.persistPlayback()
                }
                if self.player === observedPlayer,
                   self.timeObserverInterval != installedInterval {
                    self.registrations.removePeriodicTime()
                    self.installPeriodicTimeObserver()
                }
            }
        }
        registrations.periodicTime = (observedPlayer, token)
    }

    private func handleInterruption(_ notification: Notification) {
        guard let rawType = notification.userInfo?[
            AVAudioSessionInterruptionTypeKey
        ] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: rawType)
        else {
            return
        }
        logPlayback(
            "interruption \(type == .began ? "began" : "ended")"
                + " reason=\(Self.interruptionReasonDescription(notification))"
                + " options=\(notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0)"
                + " route=\(AVAudioSession.sharedInstance().currentRoute.outputs.map(\.portType.rawValue))"
                + " playing=\(isPlaying) otherAudio=\(AVAudioSession.sharedInstance().isOtherAudioPlaying)"
        )
        switch type {
        case .began:
            interruptionResumeTask?.cancel()
            interruptionResumeTask = nil
            isAudioInterrupted = true
            outputsAtInterruptionBegan = AVAudioSession.sharedInstance()
                .currentRoute.outputs.map(\.portType)
            interruptionBeganAt = Date()
            interruptionBeganAsRouteDisconnect = Self.isRouteDisconnect(
                notification
            )
            otherAudioAtInterruptionBegan = AVAudioSession.sharedInstance()
                .isOtherAudioPlaying
            wasPlayingBeforeInterruption = playbackIntended && isPlaying
            // iOS 17 states the disconnect outright. When the route read
            // has already moved on to the phone itself, that is the whole
            // unplug in one notification, and the gate has to shut here:
            // by the time the interruption ends, the route it recorded no
            // longer names anything that could be seen to have been lost.
            if interruptionBeganAsRouteDisconnect,
               !outputsAtInterruptionBegan.contains(
                   where: AudioRoutePolicy.isExternalPlayback
               ) {
                routeDisconnectPending = true
                resumeAfterRouteTransfer = wasPlayingBeforeInterruption
            }
            pausePreservingIntent()
        case .ended:
            isAudioInterrupted = false
            let previousOutputs = outputsAtInterruptionBegan
            let currentOutputs = AVAudioSession.sharedInstance()
                .currentRoute.outputs.map(\.portType)
            let beganAt = interruptionBeganAt
            let beganAsRouteDisconnect = interruptionBeganAsRouteDisconnect
            let otherAudioWasPlaying = otherAudioAtInterruptionBegan
            interruptionBeganAt = nil
            interruptionBeganAsRouteDisconnect = false
            otherAudioAtInterruptionBegan = false
            if otherAudioWasPlaying {
                let now = Date()
                contestedInterruptionEnds = (contestedInterruptionEnds + [now])
                    .filter {
                        now.timeIntervalSince($0)
                            <= InterruptionContestPolicy.window
                    }
                if wasPlayingBeforeInterruption || playbackIntended,
                   InterruptionContestPolicy.shouldStandDown(
                       contestedEnds: contestedInterruptionEnds,
                       now: now
                   ) {
                    // Another app keeps taking the output back and every
                    // resume here only restarts the tug of war.
                    logPlayback(
                        "interruption contest: another app keeps taking the output, staying paused"
                    )
                    contestedInterruptionEnds = []
                    interruptionResumeTask?.cancel()
                    interruptionResumeTask = nil
                    wasPlayingBeforeInterruption = false
                    outputsAtInterruptionBegan = []
                    resumeAfterRouteTransfer = false
                    playbackIntended = false
                    pausePreservingIntent()
                    return
                }
            }
            // Taking the headphones off is the user saying stop, exactly
            // like a pause from the buds themselves: the intent goes with
            // it, so nothing later — a reconnect, a call ending, a stream
            // retry — starts the track up again on its own.
            if wasPlayingBeforeInterruption || playbackIntended,
               AudioInterruptionPolicy.shouldTreatEndAsDeliberatePause(
                   beganAsRouteDisconnect: beganAsRouteDisconnect,
                   otherAudioWasPlaying: otherAudioWasPlaying,
                   interruptionDuration: beganAt.map {
                       Date().timeIntervalSince($0)
                   } ?? .greatestFiniteMagnitude,
                   previousOutputPortTypes: previousOutputs,
                   currentOutputPortTypes: currentOutputs
               ) {
                interruptionResumeTask?.cancel()
                interruptionResumeTask = nil
                wasPlayingBeforeInterruption = false
                outputsAtInterruptionBegan = []
                resumeAfterRouteTransfer = false
                playbackIntended = false
                pausePreservingIntent()
                return
            }
            if AudioInterruptionPolicy.shouldTreatEndAsRouteDisconnect(
                previousOutputPortTypes: previousOutputs,
                currentOutputPortTypes: currentOutputs
            ) {
                routeDisconnectPending = true
                // `.oldDeviceUnavailable` may already have run and recorded
                // the intent to carry playback to the next route; the
                // interruption that came with the same unplug must not
                // erase it on the way past.
                resumeAfterRouteTransfer =
                    (wasPlayingBeforeInterruption || resumeAfterRouteTransfer)
                    && playbackIntended
                wasPlayingBeforeInterruption = false
                outputsAtInterruptionBegan = []
                handleOutputVolume(AVAudioSession.sharedInstance().outputVolume)
                return
            }
            let rawOptions = notification.userInfo?[
                AVAudioSessionInterruptionOptionKey
            ] as? UInt ?? 0
            let options = AVAudioSession.InterruptionOptions(
                rawValue: rawOptions
            )
            let shouldResume = AudioInterruptionPolicy.shouldResume(
                wasPlayingBeforeInterruption: wasPlayingBeforeInterruption,
                playbackIntended: playbackIntended,
                routeDisconnectPending: routeDisconnectPending,
                beganAsRouteDisconnect: beganAsRouteDisconnect,
                options: options
            )
            // iOS can end a call interruption without `.shouldResume` once
            // the app spent it in the background — the ear-off discriminator
            // (`otherAudioWasPlaying`) is what keeps this from re-opening the
            // deliberate-pause leak, and that branch already returned above
            // when it did not hold.
            let shouldResumeForCall = !shouldResume
                && PostCallResumePolicy.shouldResumeWithoutOption(
                    wasPlayingBeforeInterruption: wasPlayingBeforeInterruption,
                    playbackIntended: playbackIntended,
                    otherAudioWasPlaying: otherAudioWasPlaying,
                    routeDisconnectPending: routeDisconnectPending,
                    beganAsRouteDisconnect: beganAsRouteDisconnect
                )
            wasPlayingBeforeInterruption = false
            outputsAtInterruptionBegan = []
            if shouldResume || shouldResumeForCall {
                scheduleInterruptionResume(from: previousOutputs)
            } else if resumeAfterRouteTransfer,
                      playbackIntended,
                      !beganAsRouteDisconnect,
                      !routeDisconnectPending {
                scheduleInterruptionResume(from: previousOutputs)
            }
            handleOutputVolume(AVAudioSession.sharedInstance().outputVolume)
        @unknown default:
            break
        }
    }

    private static func interruptionReasonDescription(
        _ notification: Notification
    ) -> String {
        guard #available(iOS 17.0, *),
              let raw = notification.userInfo?[
                AVAudioSessionInterruptionReasonKey
              ] as? UInt,
              let reason = AVAudioSession.InterruptionReason(rawValue: raw)
        else {
            return "n/a"
        }
        switch reason {
        case .default: return "default"
        case .appWasSuspended: return "appWasSuspended"
        case .builtInMicMuted: return "builtInMicMuted"
        case .routeDisconnected: return "routeDisconnected"
        @unknown default: return "raw\(raw)"
        }
    }

    /// Whether the system named the route disconnecting as the reason for
    /// an interruption, which is what
    /// `setPrefersInterruptionOnRouteDisconnect(true)` asks it to do.
    private static func isRouteDisconnect(_ notification: Notification) -> Bool {
        guard #available(iOS 17.0, *),
              let raw = notification.userInfo?[
                AVAudioSessionInterruptionReasonKey
              ] as? UInt,
              let reason = AVAudioSession.InterruptionReason(rawValue: raw)
        else {
            return false
        }
        return reason == .routeDisconnected
    }

    /// Waits for the route to settle so a trailing `.oldDeviceUnavailable`
    /// can set `routeDisconnectPending` before we reactivate, then checks
    /// the route itself in case the notification is later still.
    ///
    /// - Parameter previousOutputs: the outputs playback was running on
    ///   when the interruption began. A resume that finds them gone is the
    ///   unplug arriving late, and holds for `newDeviceAvailable` instead
    ///   of restarting on the speaker.
    private func scheduleInterruptionResume(
        from previousOutputs: [AVAudioSession.Port]
    ) {
        interruptionResumeTask?.cancel()
        interruptionResumeTask = Task { @MainActor in
            try? await Task.sleep(
                nanoseconds: UInt64(
                    AudioInterruptionPolicy.routeSettleDelay * 1_000_000_000
                )
            )
            guard !Task.isCancelled else { return }
            let currentOutputs = AVAudioSession.sharedInstance()
                .currentRoute.outputs.map(\.portType)
            guard AudioInterruptionPolicy.allowsDelayedResume(
                isAudioInterrupted: isAudioInterrupted,
                playbackIntended: playbackIntended,
                routeDisconnectPending: routeDisconnectPending,
                previousOutputPortTypes: previousOutputs,
                currentOutputPortTypes: currentOutputs
            ) else {
                if AudioRoutePolicy.didLoseExternalRoute(
                    previousOutputPortTypes: previousOutputs,
                    currentOutputPortTypes: currentOutputs
                ) {
                    routeDisconnectPending = true
                    resumeAfterRouteTransfer = playbackIntended
                    pausePreservingIntent()
                }
                return
            }
            resume()
        }
    }

    /// Called by `RootView` when `scenePhase` becomes `.active` — the
    /// foreground safety net for a post-call resume that never happened:
    /// `.ended` can arrive while the app is suspended (nothing runs), or
    /// never arrive at all before the app is jettisoned mid-call, and
    /// `scheduleInterruptionResume` is never reached either way. Without
    /// this, the only way to hear the track again is to reopen the app.
    func handleSceneBecameActive() {
        guard PostCallResumePolicy.shouldResumeOnForeground(
            playbackIntended: playbackIntended,
            isPlaying: isPlaying,
            isAudioInterrupted: isAudioInterrupted,
            hasPendingInterruptionResume: interruptionResumeTask != nil,
            routeDisconnectPending: routeDisconnectPending
        ) else {
            return
        }
        resume()
    }

    /// Re-reads the route after a disconnect that arrived while the session
    /// still named the device it lost.
    ///
    /// If the route has landed on the phone itself, the pause stands and
    /// the pending flag keeps automatic playback off the speaker. If a
    /// second external device took the playback over — a car head unit
    /// while AirPods went away — the transfer is honoured the same way
    /// `newDeviceAvailable` would.
    private func scheduleRouteSettleRecheck(
        from previousOutputs: [AVAudioSession.Port]
    ) {
        routeSettleTask?.cancel()
        routeSettleTask = Task { @MainActor in
            try? await Task.sleep(
                nanoseconds: UInt64(
                    AudioInterruptionPolicy.routeSettleDelay * 1_000_000_000
                )
            )
            guard !Task.isCancelled else { return }
            // Some devices settle without another route-change notification.
            // Refresh the headphone effect gate even when we stay paused.
            defer { updateOutputToneProfile(reloadIfNeeded: true) }
            let settledOutputs = AVAudioSession.sharedInstance()
                .currentRoute.outputs.map(\.portType)
            // Nothing left to listen through: the pause stands and the
            // gate stays shut. Reading a settled built-in speaker as "no
            // loss" is what let a disconnect with no previous route in its
            // payload reopen automatic playback a third of a second later.
            guard settledOutputs.contains(
                where: AudioRoutePolicy.isExternalPlayback
            ) else {
                return
            }
            guard !AudioRoutePolicy.didLoseExternalRoute(
                previousOutputPortTypes: previousOutputs,
                currentOutputPortTypes: settledOutputs
            ) else {
                return
            }
            let pendingResume = resumeAfterRouteTransfer
            routeDisconnectPending = false
            // The route that settled is the same one the disconnect named:
            // nothing took the playback over, so nothing starts it again.
            // AirPods leaving an ear look exactly like this, and resuming
            // there is the defect this release is about.
            guard Set(settledOutputs) != Set(previousOutputs) else { return }
            guard AudioRoutePolicy.shouldResumeAfterRouteTransfer(
                pendingResume: pendingResume,
                playbackIntended: playbackIntended,
                hasCurrentTrack: currentTrack != nil,
                isPlaying: isPlaying,
                resumeBluetoothEnabled: resumeOnBluetoothConnection,
                currentOutputPortTypes: settledOutputs
            ) else {
                return
            }
            resumeAfterRouteTransfer = false
            _ = activateAudioSession()
            resume()
        }
    }

    private func handleRouteChange(_ notification: Notification) {
        guard let rawReason = notification.userInfo?[
            AVAudioSessionRouteChangeReasonKey
        ] as? UInt,
              let reason = AVAudioSession.RouteChangeReason(
                rawValue: rawReason
              ) else {
            updateOutputToneProfile(reloadIfNeeded: false)
            return
        }
        // Unlike the existing EQ/spatial preferences, headphone crossfeed
        // changes tap eligibility on route changes. Reconfigure only after
        // the disconnect gate has acted, never reload onto a lost route.
        defer { updateOutputToneProfile(reloadIfNeeded: true) }
        let previousOutputs = (notification.userInfo?[
            AVAudioSessionRouteChangePreviousRouteKey
        ] as? AVAudioSessionRouteDescription)?.outputs.map(\.portType) ?? []
        let currentRoute = AVAudioSession.sharedInstance().currentRoute
        logPlayback(
            "route change reason=\(rawReason)"
                + " from=\(previousOutputs.map(\.rawValue))"
                + " to=\(currentRoute.outputs.map(\.portType.rawValue))"
                + " names=\(currentRoute.outputs.map(\.portName))"
                + " tone=\(PlaybackOutputToneProfile.resolve(outputs: currentRoute.outputs.map { (port: $0.portType, name: $0.portName) }))"
                + " playing=\(isPlaying)"
                + " intended=\(playbackIntended)"
                + " disconnectPending=\(routeDisconnectPending)"
                + " resumeOnBluetooth=\(resumeOnBluetoothConnection)"
        )
        var allowsMinimumVolumeResume = true
        switch reason {
        case .oldDeviceUnavailable:
            if handleRouteLoss(
                previousOutputs: previousOutputs,
                acceptsStaleRoute: true
            ) {
                allowsMinimumVolumeResume = false
            }
        case .newDeviceAvailable:
            // A route has arrived, so the settle re-check has nothing left
            // to decide — this branch owns the transfer now.
            routeSettleTask?.cancel()
            routeSettleTask = nil
            let pendingResume = resumeAfterRouteTransfer
            resumeAfterRouteTransfer = false
            let currentOutputs = AVAudioSession.sharedInstance()
                .currentRoute.outputs.map(\.portType)
            if currentOutputs.contains(where: AudioRoutePolicy.isBluetooth),
               !resumeOnBluetoothConnection {
                allowsMinimumVolumeResume = false
                minimumVolumeResumeSuppressed = true
            }
            if AudioRoutePolicy.shouldResumeAfterRouteTransfer(
                pendingResume: pendingResume,
                playbackIntended: playbackIntended,
                hasCurrentTrack: currentTrack != nil,
                isPlaying: isPlaying,
                resumeBluetoothEnabled: resumeOnBluetoothConnection,
                currentOutputPortTypes: currentOutputs
            ) {
                routeDisconnectPending = false
                _ = activateAudioSession()
                resume()
            } else if currentOutputs.contains(
                where: AudioRoutePolicy.isExternalPlayback
            ) {
                // Settled on an external route — speaker-leak risk is gone,
                // so do not leave `routeDisconnectPending` stuck forever
                // (it would block later call-end auto-resume).
                routeDisconnectPending = false
                _ = activateAudioSession()
            }
        default:
            // `.oldDeviceUnavailable` is the documented way a listening
            // route goes away, but it is not the only reason that carries
            // the move. Whatever the system calls it, playback that was
            // running on a route the user was listening through must never
            // land on the phone's own speaker.
            guard AudioRoutePolicy.mayCarryAnUnannouncedDisconnect(reason),
                  handleRouteLoss(
                      previousOutputs: previousOutputs,
                      acceptsStaleRoute: false
                  ) else {
                break
            }
            allowsMinimumVolumeResume = false
        }
        handleOutputVolume(
            AVAudioSession.sharedInstance().outputVolume,
            allowsAutomaticResume: allowsMinimumVolumeResume
        )
    }

    /// Pauses and shuts the automatic-playback gate when the route
    /// playback was running on has gone away.
    ///
    /// - Parameter acceptsStaleRoute: whether a `currentRoute` that has
    ///   not caught up — one still naming the device that went away, or
    ///   one arriving with no previous route at all — counts as the
    ///   disconnect. Only `.oldDeviceUnavailable` states outright that
    ///   something was lost, so only it may act on an unsettled read.
    /// - Returns: whether a disconnect was acted on.
    @discardableResult
    private func handleRouteLoss(
        previousOutputs: [AVAudioSession.Port],
        acceptsStaleRoute: Bool
    ) -> Bool {
        let currentOutputs = AVAudioSession.sharedInstance()
            .currentRoute.outputs.map(\.portType)
        // The disconnect is recognised from the route alone. Requiring a
        // live playback flag lost the unplug whose interruption arrived
        // first: that interruption had already paused playback and cleared
        // the flag, so nothing here held the session back and the next
        // automatic resume went to the speaker.
        let lostRoute = AudioRoutePolicy.didLoseExternalRoute(
            previousOutputPortTypes: previousOutputs,
            currentOutputPortTypes: currentOutputs
        )
        let unsettledRoute = acceptsStaleRoute
            && (AudioRoutePolicy.looksLikeStaleRouteLoss(
                previousOutputPortTypes: previousOutputs,
                currentOutputPortTypes: currentOutputs
            ) || AudioRoutePolicy.isUnattributedRouteLoss(
                previousOutputPortTypes: previousOutputs,
                currentOutputPortTypes: currentOutputs
            ))
        guard lostRoute || unsettledRoute else { return false }
        interruptionResumeTask?.cancel()
        interruptionResumeTask = nil
        let playbackWasActive = isPlaying
            || wasPlayingBeforeInterruption
            || resumeAfterRouteTransfer
        routeDisconnectPending = true
        resumeAfterRouteTransfer = playbackIntended && playbackWasActive
        // Unconditional: `isPlaying` is published state, and the route
        // notification can beat the rate change that sets it, so a
        // conditional pause is the speaker leak this whole branch exists
        // to prevent.
        pausePreservingIntent()
        // Re-read the route once it settles even when the loss looked
        // unambiguous: a head unit can take a disconnected pair of buds
        // over without a `newDeviceAvailable` of its own.
        scheduleRouteSettleRecheck(from: previousOutputs)
        return true
    }

    private func handleMediaServicesReset() {
        let wasActivelyPlaying = isPlaying
            || wasPlayingBeforeInterruption
            || resumeAfterRouteTransfer
        let shouldAutoplay = MediaServicesResetPolicy.shouldAutoplayAfterReset(
            playbackIntended: playbackIntended,
            wasActivelyPlaying: wasActivelyPlaying
        )
        let position = elapsedTime
        let keepIntent = playbackIntended || wasActivelyPlaying
        let disconnectWasPending = routeDisconnectPending
        suppressAdvanceUntil = Date().addingTimeInterval(
            AudioProcessingAttachPolicy.postResetAdvanceSuppression
        )

        interruptionResumeTask?.cancel()
        interruptionResumeTask = nil
        routeSettleTask?.cancel()
        routeSettleTask = nil
        // The session is about to be torn down and rebuilt from scratch, so
        // any bounded reactivation retry still waiting on the old session
        // would only race the rebuild below.
        sessionActivationRetryTask?.cancel()
        sessionActivationRetryTask = nil
        sessionActivationRetryAttempts = 0
        extendedStallGuardBlockedSince = nil
        pausedForMinimumVolume = false
        pausedForAppVolumeZero = false
        minimumVolumeResumeSuppressed = false
        isAudioInterrupted = false
        wasPlayingBeforeInterruption = false
        resumeAfterRouteTransfer = false
        routeDisconnectPending = false
        outputsAtInterruptionBegan = []
        otherAudioAtInterruptionBegan = false
        isPlaying = false
        isBuffering = false
        playbackIntended = keepIntent
        publishPlaybackState(force: true)

        cancelContinuation()
        cancelStreamRefresh()
        cancelPreloading()
        cancelCrossfade()
        playbackGeneration += 1
        itemStatusObservation?.invalidate()
        itemStatusObservation = nil
        lastFailedItemIdentifier = nil

        let orphanedPlayer = player
        registrations.removePeriodicTime()
        orphanedPlayer.pause()
        orphanedPlayer.replaceCurrentItem(with: nil)

        player = AVPlayer()
        configurePlayerInstance()
        updateOutputToneProfile(reloadIfNeeded: false)
        installPeriodicTimeObserver()
        loadedTrackID = nil
        loadedOfflineTrackID = nil

        audioSessionConfigured = false
        let audioSessionRestored = configureAudioSession()
        // The session came back, the headphones did not. Rebuilding on the
        // phone's own output is exactly the moment the reload below would
        // otherwise have played the track out loud.
        routeDisconnectPending =
            AudioAutoplayGatePolicy.retainsDisconnectPendingAfterReset(
                wasPending: disconnectWasPending,
                currentOutputPortTypes: AVAudioSession.sharedInstance()
                    .currentRoute.outputs.map(\.portType)
            )
        resumeAfterRouteTransfer = routeDisconnectPending && shouldAutoplay
        guard currentTrack != nil else { return }
        loadCurrent(
            autoplay: shouldAutoplay,
            startAt: position,
            automatic: true
        )
        if !audioSessionRestored {
            errorMessage = L10n.text(
                "the_audio_output_could_not_be_restored"
            )
        }
    }

    private func reloadCurrentItemForAudioProcessing() {
        guard currentTrack != nil else { return }
        let shouldResume = isPlaying
        let position = elapsedTime
        loadCurrent(
            autoplay: shouldResume,
            startAt: position,
            automatic: true
        )
    }

    private func updateOutputToneProfile(reloadIfNeeded: Bool) {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
            .map { (port: $0.portType, name: $0.portName) }
        let profile = PlaybackOutputToneProfile.resolve(outputs: outputs)
        let allowed = !routeDisconnectPending && PlaybackOutputToneProfile.allowsHeadphoneCrossfeed(outputs: outputs)
        if crossfeedRouteAvailable != allowed { crossfeedRouteAvailable = allowed }
        let requiredTap = equalizer.requiresAudioTap
        equalizer.setOutputProfile(profile, allowsHeadphoneCrossfeed: allowed)
        let requiresAudioTap = equalizer.requiresAudioTap
        let currentItem = player.currentItem
        player.allowsExternalPlayback = AudioProcessingRoutePolicy
            .allowsExternalPlayback(
                requiresAudioTap: effectiveRequiresAudioTap(
                    url: (currentItem?.asset as? AVURLAsset)?.url,
                    isOffline: loadedOfflineTrackID == currentTrack?.id
                ) || itemHasProcessingTap(currentItem)
            )
        guard reloadIfNeeded, !routeDisconnectPending, !isAudioInterrupted,
              pendingSoftPauseCompletionTrackID == nil, let item = currentItem else {
            return
        }
        // A tone-profile change (e.g. connecting to CarKit) can flip
        // whether a tap is required. Re-point the audio mix on the item
        // that is already playing instead of replacing it outright: a
        // full replaceCurrentItem forces a rebuffer, which is exactly the
        // multi-second silence-of-effects window users notice on route
        // changes. HLS sources never support a tap either way (the mix
        // stays nil regardless of what flipped), so there is nothing to
        // reattach for them.
        guard let url = (item.asset as? AVURLAsset)?.url,
              AudioProcessingAttachPolicy.supportsAudioTap(
                url: url,
                isOffline: loadedOfflineTrackID == currentTrack?.id
              ) else {
            return
        }
        let needsTap = shouldAttachAudioProcessing(
            url: url,
            isOffline: loadedOfflineTrackID == currentTrack?.id
        )
        let hasTap = item.audioMix?.inputParameters.contains { $0.audioTapProcessor != nil } ?? false
        guard requiredTap != requiresAudioTap || (hasTap && !needsTap)
                || (settings.headphoneCrossfeedEnabled && hasTap != needsTap) else { return }
        if needsTap && !hasTap {
            // A route may become eligible midway through an existing overlap.
            if cancelCrossfadePreservingCompletion() {
                advanceAfterCompletion()
                return
            }
            attachAudioProcessing(to: item)
        } else if hasTap && !needsTap && isPlaying {
            // Setting `audioMix = nil` on a playing item mutes it permanently on iOS.
            // Reload while playing; a paused item is reconciled on resume.
            reloadCurrentItemForAudioProcessing()
        }
    }

    private func itemHasProcessingTap(_ item: AVPlayerItem?) -> Bool {
        item?.audioMix?.inputParameters.contains { $0.audioTapProcessor != nil } ?? false
    }

    private func shouldAttachAudioProcessing(
        url: URL,
        isOffline: Bool
    ) -> Bool {
        PlaybackResourcePolicy.allowRealtimeAudioProcessing(
            requiresAudioTap: equalizer.requiresAudioTap
        )
        && AudioProcessingAttachPolicy.supportsAudioTap(
            url: url,
            isOffline: isOffline
        )
    }

    private func effectiveRequiresAudioTap(
        url: URL?,
        isOffline: Bool
    ) -> Bool {
        guard let url else {
            return equalizer.requiresAudioTap
                && PlaybackResourcePolicy.allowRealtimeAudioProcessing(
                    requiresAudioTap: true
                )
        }
        return shouldAttachAudioProcessing(url: url, isOffline: isOffline)
    }

    private func handlePlaybackResourceConstraintsChanged() {
        guard let track = currentTrack, let item = player.currentItem else { return }
        AppLog.shared.info(.player,
            "resource constraints thermal=\(ProcessInfo.processInfo.thermalState.rawValue) lowPower=\(ProcessInfo.processInfo.isLowPowerModeEnabled)")
        if !PlaybackResourcePolicy.allowOverlappingPlayback(
            userEnabled: crossfadeEnabled, requiresAudioTap: equalizer.requiresAudioTap
        ) { cancelCrossfade() }
        if !DecorativeWorkPolicy.allowsSpeculativeWork { cancelPreloading() }
        let offline = loadedOfflineTrackID == track.id
        let currentURL = (item.asset as? AVURLAsset)?.url
        let candidateURL = offline ? currentURL : track.streamURL.map { resolvePlaybackURL(from: $0) } ?? currentURL
        let needsTap = candidateURL.map { shouldAttachAudioProcessing(url: $0, isOffline: offline) } ?? false
        let hasTap = item.audioMix?.inputParameters.contains { $0.audioTapProcessor != nil } ?? false
        // A thermal/Low Power notification is not itself a reason to tear down
        // a playing stream. Reload only if the effective processing changes.
        guard hasTap != needsTap else { return }
        reloadCurrentItemForAudioProcessing()
    }

    /// Policy/queue edits must not lose a completion notification that arrived
    /// during overlap; callers apply their new state before advancing.
    @discardableResult
    private func cancelCrossfadePreservingCompletion() -> Bool {
        let shouldAdvance = CrossfadeQueueGuard.shouldAdvanceAfterCancellation(
            outgoingEnded: outgoingCompletedDuringCrossfade, isPlaying: isPlaying,
            playbackIntended: playbackIntended, isInterrupted: isAudioInterrupted
        )
        cancelCrossfade(clearPendingCompletion: false)
        return shouldAdvance
    }

    private func cancelCrossfade(clearPendingCompletion: Bool = true) {
        if clearPendingCompletion { pendingSoftPauseCompletionTrackID = nil }
        crossfadeTask?.cancel()
        crossfadeTask = nil
        isCrossfading = false
        outgoingCompletedDuringCrossfade = false
        incomingPreparedTrackID = nil
        if let incoming = incomingPlayer {
            incoming.pause()
            incoming.replaceCurrentItem(with: nil)
        }
        incomingPlayer = nil
        player.volume = 1
    }

    private func upcomingPlayback() -> (
        track: Track,
        index: Int,
        url: URL,
        isOffline: Bool
    )? {
        guard let currentIndex, !queue.isEmpty, repeatMode != .one else {
            return nil
        }
        // Sleep timers and a blocked autoplay route end playback at the
        // track boundary; a crossfade would sail past them.
        guard sleepTimerMode != .endOfTrack,
              !shouldStopForEndOfQueueTimer,
              allowsAutomaticPlayback else {
            return nil
        }
        var nextIndex = queue.index(after: currentIndex)
        if nextIndex >= queue.endIndex {
            guard repeatMode == .all else { return nil }
            nextIndex = 0
        }
        guard queue.indices.contains(nextIndex) else { return nil }
        let track = queue[nextIndex]
        let offlineURL = offlineURLProvider?(track)
        let sourceURL = track.streamURL.flatMap { url in
            StreamURLLoadPolicy.isPlayableRemoteURL(url) ? url : nil
        }
        guard let url = offlineURL ?? sourceURL.map({
            resolvePlaybackURL(from: $0)
        }) else {
            return nil
        }
        return (track, nextIndex, url, offlineURL != nil)
    }

    private func maybeAdvanceWithCrossfade() {
        guard isPlaying, !isCrossfading, duration > 0 else { return }
        let remaining = duration - elapsedTime
        guard PlaybackClockPolicy.needsFastCrossfadeClock(
            eligible: crossfadeEnabled, remaining: remaining,
            fadeSeconds: settings.crossfadeDuration
        ), let upcoming = upcomingPlayback() else { return }
        let currentURL = (player.currentItem?.asset as? AVURLAsset)?.url
            ?? activePlaybackURL
        guard PlaybackTransitionPolicy.allowsCrossfade(
            userEnabled: crossfadeEnabled,
            currentURL: currentURL,
            nextURL: upcoming.url,
            requiresAudioTap: equalizer.requiresAudioTap || itemHasProcessingTap(player.currentItem),
            lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled,
            thermalState: ProcessInfo.processInfo.thermalState
        ) else {
            return
        }
        if PlaybackTransitionPolicy.shouldPrepareIncoming(
            remaining: remaining,
            duration: duration,
            hasNextTrack: true,
            isRepeatOne: false,
            isAlreadyTransitioning: incomingPlayer != nil,
            fadeSeconds: settings.crossfadeDuration
        ) {
            prepareIncomingPlayback(upcoming)
        }
        let incomingReady = incomingPlayer?.currentItem?.status == .readyToPlay
        guard PlaybackTransitionPolicy.shouldStartFade(
            remaining: remaining,
            incomingIsReady: incomingReady,
            isAlreadyFading: isCrossfading,
            fadeSeconds: settings.crossfadeDuration
        ) else {
            return
        }
        startCrossfade(to: upcoming)
    }

    private func prepareIncomingPlayback(
        _ upcoming: (
            track: Track,
            index: Int,
            url: URL,
            isOffline: Bool
        )
    ) {
        if incomingPreparedTrackID == upcoming.track.id,
           incomingPlayer != nil {
            return
        }
        incomingPlayer?.pause()
        incomingPlayer?.replaceCurrentItem(with: nil)
        let incoming = AVPlayer()
        incoming.automaticallyWaitsToMinimizeStalling = true
        incoming.volume = 0
        incoming.allowsExternalPlayback = false
        let item = takePreloadedPlayback(for: upcoming.track, url: upcoming.url)
            ?? makePlaybackItem(url: upcoming.url, isOffline: upcoming.isOffline)
        configurePitch(for: item)
        incoming.replaceCurrentItem(with: item)
        incomingPlayer = incoming
        incomingPreparedTrackID = upcoming.track.id
    }

    private func startCrossfade(
        to upcoming: (
            track: Track,
            index: Int,
            url: URL,
            isOffline: Bool
        )
    ) {
        guard crossfadeEnabled, let incoming = incomingPlayer else { return }
        isCrossfading = true
        outgoingCompletedDuringCrossfade = false
        incoming.defaultRate = Float(PlaybackSpeedPolicy.normal)
        incoming.play()
        let fadeDuration = min(settings.crossfadeDuration, max(0.1, duration - elapsedTime))
        let steps = max(8, Int(fadeDuration * 30))
        let stepDuration = fadeDuration
            / Double(steps)
        crossfadeTask?.cancel()
        crossfadeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            // Progress comes from a monotonic clock, not from counting
            // sleeps: in the background the main actor wakes late, and a
            // step-counted fade would outlive the outgoing track.
            let clock = ContinuousClock()
            let start = clock.now
            let total = Duration.seconds(fadeDuration)
            while true {
                guard !Task.isCancelled, self.isCrossfading else { return }
                guard self.crossfadeEnabled else {
                    self.applyPlaybackSpeedPreference()
                    return
                }
                let fraction = min(1, max(0, (clock.now - start) / total))
                self.player.volume = Float(1 - fraction)
                incoming.volume = Float(fraction)
                if fraction >= 1 { break }
                try? await Task.sleep(for: .seconds(stepDuration))
            }
            guard !Task.isCancelled, self.isCrossfading else { return }
            guard self.crossfadeEnabled else {
                self.applyPlaybackSpeedPreference()
                return
            }
            self.commitCrossfade(
                incoming: incoming,
                upcoming: upcoming
            )
        }
    }

    private func commitCrossfade(
        incoming: AVPlayer,
        upcoming: (
            track: Track,
            index: Int,
            url: URL,
            isOffline: Bool
        )
    ) {
        let currentUpcoming = upcomingPlayback()
        guard incomingPlayer === incoming,
              CrossfadeQueueGuard.targetMatches(capturedIndex: upcoming.index, capturedID: upcoming.track.id,
                                                 currentIndex: currentUpcoming?.index, currentID: currentUpcoming?.track.id) else {
            if cancelCrossfadePreservingCompletion() { advanceAfterCompletion() }
            return
        }
        let outgoing = player
        outgoing.pause()
        outgoing.volume = 1
        outgoing.replaceCurrentItem(with: nil)
        player = incoming
        incomingPlayer = nil
        incomingPreparedTrackID = nil
        isCrossfading = false
        outgoingCompletedDuringCrossfade = false
        crossfadeTask = nil
        player.volume = 1
        configurePlayerInstance()
        registrations.removePeriodicTime()
        installPeriodicTimeObserver()
        currentIndex = upcoming.index
        // Crossfade advances without next()/cancelContinuation — drop any
        // prefetch keyed to the previous index so the handle cannot stick.
        if continuationPrefetchTask != nil {
            continuationPrefetchTask?.cancel()
            continuationPrefetchTask = nil
            advanceAfterContinuationPrefetch = false
        }
        activePlaybackURL = upcoming.url
        playbackURLStrategyTrackID = upcoming.track.id
        resetProgressForTrackTransition(retainingCurrentItem: true)
        // The reset clears the loaded ids; set them afterwards or the clock
        // guard (`loadedTrackID == currentTrack?.id`) stalls progress.
        loadedTrackID = upcoming.track.id
        loadedOfflineTrackID = upcoming.isOffline ? upcoming.track.id : nil
        persistPlayback()
        if let item = player.currentItem { observeDuration(of: item) }
        if let item = player.currentItem,
           shouldAttachAudioProcessing(
            url: upcoming.url,
            isOffline: upcoming.isOffline
           ) {
            attachAudioProcessing(to: item)
        }
        publishNowPlayingQueue()
        playbackTimelineRate = nowPlayingRate
        nowPlaying.update(
            track: upcoming.track,
            elapsedTime: elapsedTime,
            rate: nowPlayingRate,
            defaultRate: Float(settings.playbackSpeed),
            queueCount: queue.count,
            queueIndex: upcoming.index, duration: duration, intendsPlayback: isPlaying
        )
        scheduleNeighborPreloads()
        prunePinnedPlayNextIDs()
    }

    private func handleOutputVolume(
        _ volume: Float,
        allowsAutomaticResume: Bool = true
    ) {
        let outputPortTypes = AVAudioSession.sharedInstance()
            .currentRoute.outputs.map(\.portType)
        if AudioRoutePolicy.shouldPause(
            volume: volume,
            enabled: pauseAtMinimumVolume,
            isPlaying: isPlaying,
            outputPortTypes: outputPortTypes
        ) {
            pausedForMinimumVolume = true
            minimumVolumeResumeSuppressed = false
            logPlayback("paused: output volume at minimum (volume=\(volume))")
            pausePreservingIntent()
            return
        }
        guard AudioRoutePolicy.shouldResumeAfterMinimumVolumePause(
            volume: volume,
            enabled: pauseAtMinimumVolume,
            pausedForMinimumVolume: pausedForMinimumVolume,
            playbackIntended: playbackIntended,
            hasCurrentTrack: currentTrack != nil,
            isPlaying: isPlaying,
            outputPortTypes: outputPortTypes,
            isAudioInterrupted: isAudioInterrupted,
            allowsAutomaticResume: allowsAutomaticResume
                && !minimumVolumeResumeSuppressed
                // Turning the volume back up is not the headphones coming
                // back, and this is a resume the app makes on its own.
                && allowsAutomaticPlayback
        ) else { return }
        resume(
            preservingMinimumVolumePause: true,
            preservingAppVolumePause: false
        )
    }

    private func advanceAfterCompletion() {
        // The queue does not walk on through the device speaker after the
        // headphones went away — the intent is kept so the next route the
        // user connects picks the queue back up.
        guard allowsAutomaticPlayback else {
            resumeAfterRouteTransfer = playbackIntended
            pausePreservingIntent()
            return
        }
        if sleepTimerMode == .endOfTrack {
            cancelSleepTimer()
            pause()
            return
        }
        if shouldStopForEndOfQueueTimer {
            cancelSleepTimer()
            pause()
            return
        }
        if repeatMode == .one {
            historyStore.stats.commitPending()
            listenedTrackID = nil
            listenedPlaybackDuration = 0
            seek(to: 0)
            resume()
        } else {
            next()
        }
    }

    private func logPlayback(
        _ message: String,
        level: AppLogLevel = .info
    ) {
        switch level {
        case .debug:
            AppLog.shared.debug(.player, message)
        case .info:
            AppLog.shared.info(.player, message)
        case .error:
            AppLog.shared.error(.player, message)
        }
    }

    private var nowPlayingRate: Float {
        NowPlayingTimelinePolicy.rate(intendsPlayback: isPlaying,
                                      isAdvancing: player.timeControlStatus == .playing,
                                      playerRate: player.rate)
    }

    private func publishPlaybackState(force: Bool = false) {
        let second = Int(elapsedTime.rounded(.down))
        let rate = nowPlayingRate
        if playbackTimelineRate != rate { playbackTimelineRate = rate }
        let timelineChanged = rate != lastNowPlayingRate || duration != lastNowPlayingDuration
        guard NowPlayingDriftPolicy.shouldPublish(
            elapsedSeconds: second,
            lastPublishedSecond: lastNowPlayingSecond,
            force: force || timelineChanged
        ) else {
            return
        }
        lastNowPlayingSecond = second
        lastNowPlayingRate = rate
        lastNowPlayingDuration = duration
        nowPlaying.updatePlayback(elapsedTime: elapsedTime, rate: rate,
                                  duration: duration, intendsPlayback: isPlaying,
                                  defaultRate: Float(settings.playbackSpeed))
    }

    private func publishPendingTrackMetadata() {
        guard loadedTrackID == nil, let track = currentTrack else { return }
        playbackTimelineRate = 0
        nowPlaying.update(
            track: track, elapsedTime: elapsedTime, rate: 0,
            defaultRate: Float(settings.playbackSpeed),
            queueCount: queue.count, queueIndex: currentIndex ?? 0,
            duration: duration, intendsPlayback: false
        )
    }

    private func publishNowPlayingQueue() {
        nowPlaying.updateQueue(
            count: queue.count,
            index: currentIndex ?? 0
        )
    }

    private func handleItemFailure(_ error: Error?) {
        let isProgressiveRefusal = currentTrack != nil &&
            currentTrack?.streamURL != nil &&
            playbackURLStrategy == .automatic &&
            activePlaybackURL != nil &&
            StreamQualityPolicy.usedProgressiveUpgrade(
                original: currentTrack!.streamURL!,
                playback: activePlaybackURL!
            )
        
        logPlayback(
            "item failure trackID=\(currentTrack?.id ?? "nil") attempts=\(streamRecoveryAttempts) error=\(error?.localizedDescription ?? "nil")",
            level: isProgressiveRefusal ? .info : .error
        )
        publishPlaybackState(force: true)
        if let track = currentTrack,
           let sourceURL = track.streamURL,
           playbackURLStrategy == .automatic,
           let playbackURL = activePlaybackURL,
           StreamQualityPolicy.usedProgressiveUpgrade(
               original: sourceURL,
               playback: playbackURL
           ) {
            if ProgressiveUpgradePolicy.refusalIsConclusive(error),
               let cdn = ProgressiveUpgradePolicy.cdnKey(for: playbackURL),
               cdnsRefusingProgressiveUpgrade.insert(cdn).inserted {
                ProgressiveUpgradePolicy.rememberRefusal(cdn: cdn, defaults: defaults)
                logPlayback(
                    "progressive upgrade refused by cdn=\(cdn); playing HLS for the rest of the session"
                )
            }
            playbackURLStrategy = .originalOnly
            streamRecoveryAttempts = 0
            didAttemptStreamRefresh = false
            loadCurrent(
                autoplay: playbackIntended,
                startAt: elapsedTime,
                automatic: true
            )
            return
        }
        if let track = currentTrack,
           loadedOfflineTrackID == track.id {
            loadedOfflineTrackID = nil
            offlineInvalidationHandler?(track)
            didAttemptStreamRefresh = false
            if track.streamURL != nil {
                loadCurrent(
                    autoplay: true,
                    startAt: elapsedTime,
                    automatic: true
                )
            } else if streamRefreshProvider != nil {
                refreshCurrentStream(autoplay: true, automatic: true)
            }
            return
        }
        // After CarKit media-services reset, prefer one same-track reload
        // over cascading through the queue with skip-on-error.
        if MediaServicesResetPolicy.shouldSuppressAdvance(
            now: Date(),
            suppressUntil: suppressAdvanceUntil
        ),
           currentTrack != nil {
            suppressAdvanceUntil = nil
            didAttemptStreamRefresh = false
            streamRecoveryAttempts = 0
            loadCurrent(
                autoplay: playbackIntended,
                startAt: elapsedTime,
                automatic: true
            )
            return
        }

        streamRecoveryAttempts += 1
        if StreamFailureRetryPolicy.shouldRetrySameTrack(
            attempts: streamRecoveryAttempts,
            error: error,
            condition: currentNetworkCondition
        ) {
            scheduleSameTrackRecovery(autoplay: true, automatic: true)
            return
        }

        if StreamFailureRetryPolicy.shouldAdvance(
            attempts: streamRecoveryAttempts,
            error: error,
            advanceOnPlaybackError: advanceOnPlaybackError
        ),
           advancePastFailedTrackIfPossible() {
            return
        }

        let urlError = error as? URLError
        let isOffline = (error as? APIError) == .offline
            || urlError?.code == .notConnectedToInternet
        let isVKRefusal: Bool = {
            if case .some(.server) = error as? APIError { return true }
            return (error as? APIError) == .unauthorized
        }()
        errorMessage = L10n.text(
            isOffline
                ? "playback_no_internet"
                : StreamFailureRetryPolicy.isConnectivityFailure(error)
                ? "weak_connection_the_player_keeps_retrying_this_track"
                : urlError?.code == .cancelled
                    ? "the_audio_stream_was_interrupted_start_playback_again"
                    : isVKRefusal
                        ? "playback_track_unavailable"
                        : "playback_failed_check_connection"
        )
        errorOffersVPNHelp = error.map { VPNHelpPolicy.shouldOfferHelp(for: $0) } ?? false
        isBuffering = StreamFailureRetryPolicy.isConnectivityFailure(error)
        Haptics.error()
    }

    private func scheduleSameTrackRecovery(
        autoplay: Bool,
        automatic: Bool = false,
        trigger: StreamRecoveryDelayPolicy.Trigger = .failure
    ) {
        cancelStreamRecovery()
        isPlaying = false
        isBuffering = true
        errorMessage = nil
        publishPendingTrackMetadata()
        let position = elapsedTime
        let delay = StreamRecoveryDelayPolicy.delay(
            for: trigger,
            attempt: streamRecoveryAttempts,
            condition: currentNetworkCondition
        )
        logPlayback(
            "schedule same-track recovery attempt=\(streamRecoveryAttempts) delay=\(String(format: "%.2f", delay))s autoplay=\(autoplay) automatic=\(automatic)"
        )
        let generation = playbackGeneration
        let trackID = currentTrack?.id
        let recoveryID = UUID()
        streamRecoveryID = recoveryID
        streamRecoveryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self,
                  self.streamRecoveryID == recoveryID else {
                return
            }
            // A completed timer must stop occupying the recovery slot before
            // it starts stream refresh. Otherwise a network-return signal sees
            // a stale non-nil task and incorrectly refuses to recover.
            self.streamRecoveryTask = nil
            self.streamRecoveryID = nil
            guard !Task.isCancelled,
                  generation == self.playbackGeneration,
                  self.currentTrack?.id == trackID,
                  self.playbackIntended else {
                return
            }
            self.didAttemptStreamRefresh = false
            if self.streamRefreshProvider != nil {
                self.refreshCurrentStream(
                    autoplay: autoplay,
                    automatic: automatic
                )
            } else {
                self.loadCurrent(
                    autoplay: autoplay,
                    startAt: position,
                    automatic: automatic
                )
            }
        }
    }

    private func recoverFromExtendedStall() {
        guard StallRecoveryEligibilityPolicy.shouldRecover(
            playbackIntended: playbackIntended,
            hasCurrentTrack: currentTrack != nil,
            condition: currentNetworkCondition
        ) else {
            extendedStallGuardBlockedSince = nil
            return
        }
        if streamRecoveryTask != nil || streamRefreshTask != nil {
            // A task is still on record as in flight. Most of the time that
            // is a legitimate same-track retry still waiting out its delay
            // — but a task whose own guard clause returned early (a
            // generation or track-ID mismatch) never reaches the code that
            // clears the stored reference, so this guard could otherwise
            // stay shut forever on a task that has already finished doing
            // nothing. Give it one stall cycle's worth of benefit of the
            // doubt before treating it as orphaned.
            if StallRecoveryGuardPolicy.isOrphaned(
                blockedSince: extendedStallGuardBlockedSince,
                now: Date()
            ) {
                cancelStreamRecovery()
                cancelStreamRefresh()
                extendedStallGuardBlockedSince = nil
            } else {
                if extendedStallGuardBlockedSince == nil {
                    extendedStallGuardBlockedSince = Date()
                }
                return
            }
        } else {
            extendedStallGuardBlockedSince = nil
        }
        streamRecoveryAttempts += 1
        guard StreamFailureRetryPolicy.shouldRetrySameTrack(
            attempts: streamRecoveryAttempts,
            error: URLError(.timedOut),
            condition: currentNetworkCondition
        ) else {
            return
        }
        scheduleSameTrackRecovery(autoplay: true, automatic: true)
    }

    @discardableResult
    private func advancePastFailedTrackIfPossible() -> Bool {
        guard advanceOnPlaybackError,
              allowsAutomaticPlayback,
              let currentIndex,
              !queue.isEmpty else {
            return false
        }
        if MediaServicesResetPolicy.shouldSuppressAdvance(
            now: Date(),
            suppressUntil: suppressAdvanceUntil
        ) {
            return false
        }

        if currentIndex + 1 < queue.count {
            cancelContinuation()
            cancelMixRadioRefill()
            cancelStreamRefresh()
            cancelStreamRecovery()
            requiresStreamRefresh = false
            didAttemptStreamRefresh = false
            streamRecoveryAttempts = 0
            stallStartedAt = nil
            self.currentIndex = currentIndex + 1
            prunePinnedPlayNextIDs()
            errorMessage = nil
            resetProgressForTrackTransition()
            persistPlayback()
            loadCurrentAndPlay()
            return true
        }

        if activeContinuationProvider != nil {
            errorMessage = nil
            startContinuationIfNeeded()
            return true
        }

        guard repeatMode == .all, queue.count > 1 else {
            return false
        }
        cancelContinuation()
        cancelStreamRefresh()
        cancelStreamRecovery()
        requiresStreamRefresh = false
        didAttemptStreamRefresh = false
        streamRecoveryAttempts = 0
        stallStartedAt = nil
        self.currentIndex = 0
        errorMessage = nil
        resetProgressForTrackTransition()
        persistPlayback()
        loadCurrentAndPlay()
        return true
    }

    private func refreshCurrentStream(
        autoplay: Bool,
        automatic: Bool = false
    ) {
        guard streamRefreshTask == nil,
              let provider = streamRefreshProvider,
              let index = currentIndex,
              queue.indices.contains(index) else {
            return
        }
        let track = queue[index]
        let position = elapsedTime
        didAttemptStreamRefresh = true
        isBuffering = true
        publishPendingTrackMetadata()
        streamRefreshGeneration += 1
        let generation = streamRefreshGeneration
        streamRefreshTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if StreamRefreshApplyPolicy.shouldClearSlot(
                    taskGeneration: generation,
                    currentGeneration: self.streamRefreshGeneration
                ) {
                    self.streamRefreshTask = nil
                }
            }
            do {
                let refreshed = try await provider(track)
                guard !Task.isCancelled,
                      generation == self.streamRefreshGeneration,
                      StreamRefreshApplyPolicy.shouldApply(
                        requestedTrackID: track.id,
                        currentTrackID: self.currentTrack?.id
                      ),
                      let currentIndex = self.currentIndex,
                      self.queue.indices.contains(currentIndex),
                      self.queue[currentIndex].id == track.id else {
                    return
                }
                self.noteStreamRefreshOutcome(
                    previous: self.queue[currentIndex],
                    refreshed: refreshed
                )
                self.queue[currentIndex] = refreshed
                self.restoredTrackIDs.remove(track.id)
                self.staleCredentialTrackIDs.remove(track.id)
                self.requiresStreamRefresh = false
                self.loadCurrent(
                    autoplay: autoplay && self.playbackIntended,
                    startAt: position,
                    automatic: automatic
                )
            } catch is CancellationError {
                guard generation == self.streamRefreshGeneration else {
                    return
                }
                self.isBuffering = false
            } catch {
                guard generation == self.streamRefreshGeneration else {
                    return
                }
                // Re-enter the same-track retry budget instead of skipping
                // after the first flaky refresh.
                self.handleItemFailure(error)
            }
        }
    }

    private func cancelStreamRecovery() {
        streamRecoveryTask?.cancel()
        streamRecoveryTask = nil
        streamRecoveryID = nil
    }

    private func cancelContinuation() {
        if advanceAfterContinuationPrefetch {
            isBuffering = false
        }
        continuationGeneration += 1
        continuationTask?.cancel()
        continuationTask = nil
        continuationPrefetchTask?.cancel()
        continuationPrefetchTask = nil
        advanceAfterContinuationPrefetch = false
        // Stay latched in the current near-end window so jump/cancel does
        // not immediately start another prefetch for the same queue tip.
        continuationPrefetchInThreshold = ContinuationPrefetchPolicy
            .shouldPrefetch(
                currentIndex: currentIndex,
                queueCount: queue.count,
                libraryQueue: LibraryQueuePolicy.isLibraryQueue(queueSource)
            )
    }

    private func cancelMixRadioRefill() {
        mixRadioRefillGeneration += 1
        mixRadioRefillTask?.cancel()
        mixRadioRefillTask = nil
    }

    private func prunePinnedPlayNextIDs() {
        let liveIDs = Set(queue.map(\.id))
        pinnedPlayNextIDs = pinnedPlayNextIDs.intersection(liveIDs)
        if let currentIndex, queue.indices.contains(currentIndex) {
            let played = Set(queue.prefix(currentIndex + 1).map(\.id))
            pinnedPlayNextIDs.subtract(played)
        }
    }

    private func cancelStreamRefresh() {
        streamRefreshGeneration += 1
        streamRefreshTask?.cancel()
        streamRefreshTask = nil
        cancelStreamRecovery()
    }

    private func upcomingCountForCapacity() -> Int {
        guard let currentIndex,
              queue.indices.contains(currentIndex) else {
            return queue.count
        }
        return max(queue.count - currentIndex - 1, 0)
    }

    private func cappedUniqueContinuationAdditions(
        from proposed: [Track]
    ) -> [Track] {
        let additions = PlaybackQueueBuilder.uniqueAdditions(
            existing: queue,
            candidates: proposed
        )
        guard !additions.isEmpty else { return [] }
        return Array(
            additions.prefix(
                LibraryQueuePolicy.appendableCount(
                    upcomingCount: upcomingCountForCapacity(),
                    source: queueSource
                )
            )
        )
    }

    private func startContinuationIfNeeded() {
        guard continuationTask == nil else { return }
        continuationGeneration += 1
        let generation = continuationGeneration
        let sourceIndex = currentIndex
        continuationTask = Task { [weak self] in
            guard let self else { return }
            await self.continueQueueIfPossible(
                generation: generation,
                sourceIndex: sourceIndex
            )
            guard generation == self.continuationGeneration else {
                return
            }
            self.continuationTask = nil
        }
    }

    private func startContinuationPrefetch() {
        guard continuationPrefetchTask == nil,
              let provider = activeContinuationPrefetchProvider
                ?? activeContinuationProvider else {
            return
        }
        let generation = continuationGeneration
        let sourceIndex = currentIndex
        continuationPrefetchTask = Task { [weak self] in
            guard let self else { return }
            // Always release the handle. Early returns used to leave it set,
            // so maybeStartContinuationPrefetch / next() permanently stalled
            // after a crossfade or generation bump invalidated the guard.
            defer {
                if generation == self.continuationGeneration {
                    self.continuationPrefetchTask = nil
                }
            }
            var additions: [Track] = []
            do {
                for attempt in 0..<3 {
                    let proposed = try await self.continuationTracks(
                        from: provider
                    )
                    guard !Task.isCancelled,
                          generation == self.continuationGeneration,
                          self.currentIndex == sourceIndex else {
                        return
                    }
                    additions = self.cappedUniqueContinuationAdditions(
                        from: proposed
                    )
                    if !additions.isEmpty { break }
                    if attempt < 2 {
                        try await Task.sleep(for: .milliseconds(180))
                    }
                }
            } catch {
                additions = []
            }
            guard !Task.isCancelled,
                  generation == self.continuationGeneration,
                  self.currentIndex == sourceIndex else {
                return
            }
            // Release before chaining — library prefetch walks page-by-page
            // via scheduleNeighborPreloads → maybeStartContinuationPrefetch,
            // which no-ops while this handle is still set.
            self.continuationPrefetchTask = nil
            let shouldAdvance = ContinuationAdvancePolicy.shouldAdvance(
                requested: self.advanceAfterContinuationPrefetch,
                playbackIntended: self.playbackIntended
            )
            self.advanceAfterContinuationPrefetch = false
            if !shouldAdvance {
                self.isBuffering = false
            }
            if !additions.isEmpty {
                self.queue.append(contentsOf: additions)
                self.sourceOrderedQueue.append(contentsOf: additions)
                self.persistPlayback()
                self.publishNowPlayingQueue()
                self.scheduleNeighborPreloads()
                if shouldAdvance,
                   let sourceIndex,
                   self.queue.indices.contains(sourceIndex + 1) {
                    self.currentIndex = sourceIndex + 1
                    self.resetProgressForTrackTransition()
                    self.persistPlayback()
                    self.loadCurrentAndPlay()
                }
            } else if shouldAdvance {
                self.startContinuationIfNeeded()
            }
        }
    }

    /// Prefetch while the upcoming window is short. A successful tiny page may
    /// still leave us under the threshold, so `scheduleNeighborPreloads` is
    /// allowed to chain another request after the current one completes.
    private func maybeStartContinuationPrefetch() {
        guard playbackIntended, !isAudioInterrupted,
              DecorativeWorkPolicy.allowsSpeculativeWork,
              canPreloadPlayback(),
              activeContinuationProvider != nil,
              continuationPrefetchTask == nil,
              continuationTask == nil else {
            return
        }
        let should = ContinuationPrefetchPolicy.shouldPrefetch(
            currentIndex: currentIndex,
            queueCount: queue.count,
            // Only a dedicated library-page cursor may fill the large library
            // window. After restoration only the default recommendations
            // provider survives; treating it as library paging polls VK until
            // thousands of unrelated tracks have been appended, even at launch.
            libraryQueue: LibraryQueuePolicy.isLibraryQueue(queueSource)
                && activeContinuationPrefetchProvider != nil
        )
        continuationPrefetchInThreshold = should
        guard should else { return }
        startContinuationPrefetch()
    }

    /// Append unique tracks to the active queue (background mix fill, or the
    /// next Медиатека page).
    ///
    /// Capacity comes from `LibraryQueuePolicy`, which hands a library queue
    /// a far larger ceiling than a mix: a library is a finite list the user
    /// owns, and the mix cap refused every page past the first, so a
    /// 833-track Медиатека played as «Трек 1 из 100».
    func appendToQueue(_ tracks: [Track]) {
        let filtered = mixTrackFilter?(tracks) ?? tracks
        let additions = PlaybackQueueBuilder.uniqueAdditions(
            existing: queue,
            candidates: filtered
        )
        guard !additions.isEmpty else { return }
        let capped = Array(
            additions.prefix(
                LibraryQueuePolicy.appendableCount(
                    upcomingCount: upcomingCountForCapacity(),
                    source: queueSource
                )
            )
        )
        guard !capped.isEmpty else { return }
        queue.append(contentsOf: capped)
        // Continuation fills arrive in source order too, so record them:
        // turning shuffle off must not strand a refilled tail at the back.
        sourceOrderedQueue.append(contentsOf: capped)
        persistPlayback()
        publishNowPlayingQueue()
        scheduleNeighborPreloads()
        // Do not call rerankUpcomingMix here. MixQueueRanker shuffles with
        // SystemRandomNumberGenerator — re-ranking on every background fill
        // made the upcoming queue jump around mid-listen.
    }

    /// Replace only the unplayed suffix — used when radio mode pulls a
    /// server-seeded recommendation page (`target_audio`).
    func replaceUpcoming(with tracks: [Track]) {
        guard let currentIndex,
              queue.indices.contains(currentIndex) else {
            return
        }
        let head = Array(queue.prefix(currentIndex + 1))
        let existingUpcoming = Array(queue.suffix(from: currentIndex + 1))
        let filtered = mixTrackFilter?(tracks) ?? tracks
        let next = MixRadioUpcomingMergePolicy.merge(
            head: head,
            existingUpcoming: existingUpcoming,
            replacement: filtered,
            pinnedIDs: pinnedPlayNextIDs,
            limit: LibraryQueuePolicy.upcomingLimit(for: queueSource)
        )
        guard next.map(\.id) != queue.map(\.id) else { return }
        queue = next
        prunePinnedPlayNextIDs()
        invalidatePreloadedPlayback()
        persistPlayback()
        publishNowPlayingQueue()
        scheduleNeighborPreloads()
    }

    /// Drop the current track (dislike) and advance. Removes other copies of
    /// the same id from the remaining queue.
    func skipAndDropCurrent() {
        guard let currentIndex,
              queue.indices.contains(currentIndex) else {
            return
        }
        let droppedID = queue[currentIndex].id
        var nextQueue = queue
        nextQueue.remove(at: currentIndex)
        nextQueue.removeAll { $0.id == droppedID }
        cancelContinuation()
        cancelMixRadioRefill()
        cancelStreamRefresh()
        requiresStreamRefresh = false
        didAttemptStreamRefresh = false
        pinnedPlayNextIDs.remove(droppedID)
        guard !nextQueue.isEmpty else {
            queue = []
            self.currentIndex = nil
            // Nothing is left to resume: a plain pause would keep the old
            // snapshot and bring the dropped track back after a relaunch.
            stop()
            return
        }
        let nextIndex = min(currentIndex, nextQueue.count - 1)
        queue = nextQueue
        self.currentIndex = nextIndex
        prunePinnedPlayNextIDs()
        resetProgressForTrackTransition()
        persistPlayback()
        loadCurrentAndPlay()
        maybeStartContinuationPrefetch()
    }

    /// Mix radio: reorder upcoming tracks locally, then optionally refill
    /// from VK recommendations when the mode asks for a new candidate pool.
    ///
    /// Pass `refillFromServer: false` when only a local reorder is needed.
    /// Background `appendToQueue` must never call this — random reranks
    /// made the upcoming list jump mid-listen.
    func rerankUpcomingMix(
        mode: MixRadioMode,
        seed: Track? = nil,
        historyArtists: Set<String> = [],
        refillFromServer: Bool = true
    ) {
        mixRadioMode = mode
        guard let currentIndex,
              queue.indices.contains(currentIndex) else {
            return
        }
        let seedTrack = seed ?? queue[currentIndex]
        let reranked = MixQueueRanker.rerank(
            queue: queue,
            currentIndex: currentIndex,
            seed: seedTrack,
            mode: mode,
            historyArtists: historyArtists
        )
        if reranked.map(\.id) != queue.map(\.id) {
            queue = reranked
            invalidatePreloadedPlayback()
            persistPlayback()
            publishNowPlayingQueue()
            scheduleNeighborPreloads()
        }
        guard refillFromServer else { return }
        if MixRadioRefillPolicy.shouldRefillFromServer(
            triggeredByAppend: false,
            mode: mode
        ) {
            startMixRadioRefill(seed: seedTrack, mode: mode)
        } else {
            cancelMixRadioRefill()
        }
    }

    private func startMixRadioRefill(seed: Track, mode: MixRadioMode) {
        guard let provider = mixRadioRefillProvider else { return }
        cancelMixRadioRefill()
        let generation = mixRadioRefillGeneration
        let seedID = seed.id
        mixRadioRefillTask = Task { [weak self] in
            do {
                let remote = try await provider(seed, mode)
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard let self else { return }
                    let isMixQueue: Bool = {
                        if case .mix = self.queueSource { return true }
                        return false
                    }()
                    guard MixRadioRefillPolicy.shouldApplyRefill(
                        taskGeneration: generation,
                        currentGeneration: self.mixRadioRefillGeneration,
                        expectedMode: mode,
                        currentMode: self.mixRadioMode,
                        expectedSeedID: seedID,
                        currentTrackID: self.currentTrack?.id,
                        isMixQueue: isMixQueue
                    ) else {
                        return
                    }
                    let filtered = self.mixTrackFilter?(remote) ?? remote
                    let ranked = MixQueueRanker.rerank(
                        queue: [seed] + filtered,
                        currentIndex: 0,
                        seed: seed,
                        mode: mode,
                        historyArtists: Set(
                            self.historyStore.entries.prefix(MixListeningHistoryWindow.ranking)
                                .map(\.track.artist)
                        )
                    )
                    self.replaceUpcoming(with: Array(ranked.dropFirst()))
                }
            } catch {
                // Local ranking already applied.
            }
        }
    }

    /// Resume a pinned mix snapshot without re-fetching the whole stream.
    func resumePinned(
        _ snapshot: PinnedMixSnapshot,
        continuation: (() async throws -> [Track])? = nil
    ) {
        guard !snapshot.tracks.isEmpty else { return }
        let index = min(
            max(snapshot.currentIndex, 0),
            snapshot.tracks.count - 1
        )
        let track = snapshot.tracks[index]
        play(
            track,
            in: snapshot.tracks,
            continuation: continuation,
            source: .mix(id: snapshot.mixID, title: snapshot.mixTitle)
        )
        if snapshot.elapsed > 1 {
            seek(to: snapshot.elapsed)
        }
    }

    private func continueQueueIfPossible(
        generation: Int,
        sourceIndex: Int?
    ) async {
        guard let continuationProvider = activeContinuationProvider else {
            pause()
            return
        }
        do {
            var additions: [Track] = []
            for attempt in 0..<3 {
                let proposed = try await continuationTracks(
                    from: continuationProvider
                )
                guard !Task.isCancelled,
                      generation == continuationGeneration,
                      currentIndex == sourceIndex else {
                    return
                }
                additions = cappedUniqueContinuationAdditions(from: proposed)
                if !additions.isEmpty {
                    break
                }
                if attempt < 2 {
                    try await Task.sleep(for: .milliseconds(180))
                }
            }
            guard !additions.isEmpty else {
                isBuffering = false
                pause()
                return
            }
            queue.append(contentsOf: additions)
            sourceOrderedQueue.append(contentsOf: additions)
            if let currentIndex {
                self.currentIndex = currentIndex + 1
            }
            resetProgressForTrackTransition()
            persistPlayback()
            loadCurrentAndPlay()
        } catch is CancellationError {
            return
        } catch let error as APIError
            where error == .unauthorized || error.isConnectivityFailure {
            isBuffering = false
            pause()
            return
        } catch {
            isBuffering = false
            pause()
            return
        }
    }

    private func continuationTracks(
        from provider: () async throws -> [Track]
    ) async throws -> [Track] {
        do {
            return try await provider()
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as APIError where error == .unauthorized {
            // Authorization recovery belongs to AppEnvironment. Repeating it
            // here would start a second cookie exchange after the centralized
            // recovery has already been exhausted.
            throw error
        } catch {
            try await Task.sleep(for: .milliseconds(350))
            try Task.checkCancellation()
            return try await provider()
        }
    }

    private func updateElapsedTime(
        _ value: TimeInterval,
        forceProgressPublish: Bool = false
    ) {
        // `CMTime.seconds` is NaN for an indefinite time and a stale defaults
        // value can be anything; `Int(elapsedTime)` below traps on both.
        let sanitized = value.isFinite ? min(max(value, 0), 1_000_000) : 0
        elapsedTime = sanitized
        if forceProgressPublish {
            progress.reset(to: sanitized)
        } else {
            progress.update(sanitized)
        }
    }

    private func persistPlayback(forceFullSnapshot: Bool = false) {
        guard !queue.isEmpty, let currentIndex else { return }
        defaults.set(elapsedTime, forKey: PlaybackSnapshot.elapsedKey)
        let signature = queue.map(\.id).joined(separator: "|")
            + "#\(currentIndex)"
        guard forceFullSnapshot || signature != lastPersistedQueueSignature
        else {
            return
        }
        let snapshot = PlaybackSnapshot(
            queue: queue,
            currentIndex: currentIndex,
            elapsedTime: elapsedTime,
            mixID: queueSource?.mixID,
            mixTitle: queueSource?.mixTitle,
            mixRadioMode: mixRadioMode.rawValue,
            source: queueSource
        )
        let data: Data
        do {
            data = try JSONEncoder().encode(snapshot)
        } catch {
            AppLog.shared.failure(.player, "Persist playback snapshot", error)
            return
        }
        defaults.set(data, forKey: PlaybackSnapshot.key)
        // Drop the legacy key once we have a v2 write so restore does not
        // prefer a stale title-less snapshot after an upgrade.
        defaults.removeObject(forKey: PlaybackSnapshot.legacyKey)
        lastPersistedQueueSignature = signature
    }

    private func resetProgressForTrackTransition(retainingCurrentItem: Bool = false) {
        seekGeneration += 1
        pendingSeekGeneration = nil
        playbackGeneration += 1
        itemStatusObservation?.invalidate()
        itemStatusObservation = nil
        durationObservation?.invalidate()
        durationObservation = nil
        lastFailedItemIdentifier = nil
        cancelStreamRecovery()
        streamRecoveryAttempts = 0
        stallStartedAt = nil

        if !retainingCurrentItem {
            // A new track may wait for a refreshed URL or may have no
            // playable stream at all. Never leave the previous AVPlayerItem
            // playing (or able to report its completion) with the new queue
            // index already visible. Crossfade commits explicitly keep their
            // incoming item and reattach duration observation afterwards.
            cancelCrossfade()
            player.pause()
            player.replaceCurrentItem(with: nil)
            activePlaybackURL = nil
            isPlaying = false
            isBuffering = false
        }
        loadedTrackID = nil
        loadedOfflineTrackID = nil
        updateElapsedTime(0, forceProgressPublish: true)
        duration = currentTrack?.duration ?? 0
        playbackTimelineRate = 0
        lastPersistedSecond = -1
        lastNowPlayingSecond = -1
        historyStore.stats.commitPending()
        listenedTrackID = nil
        listenedPlaybackDuration = 0
        lastListeningElapsedTime = nil
    }

    private func sampleListeningProgress(interval: TimeInterval) {
        let sample = elapsedTime
        defer {
            lastListeningElapsedTime = sample
            lastListeningClockInterval = interval
        }
        guard isPlaying,
              player.timeControlStatus == .playing,
              let previous = lastListeningElapsedTime else {
            return
        }
        let delta = sample - previous
        guard delta > 0,
              delta <= PlaybackClockPolicy.maximumListenDelta(
                forInterval: max(interval, lastListeningClockInterval)
              ) else { return }
        listenedPlaybackDuration += delta
        if let track = currentTrack,
           let seconds = PlaybackSpeedPolicy.listeningSeconds(mediaDelta: delta, actualRate: Double(player.rate)) {
            historyStore.stats.recordListening(seconds: seconds, track: track)
        }
        markCurrentTrackListenedIfNeeded()
    }

    private func markCurrentTrackListenedIfNeeded() {
        guard let track = currentTrack,
              ListeningProgressPolicy.shouldMarkListened(
                accumulatedPlayback: listenedPlaybackDuration,
                duration: duration,
                alreadyMarked: listenedTrackID == track.id
              ) else {
            return
        }
        listenedTrackID = track.id
        historyStore.record(track)
        if loadedOfflineTrackID == track.id {
            offlinePlayedHandler?(track)
        }
    }

    private func restorePlayback() {
        continuationSuppressedByUser = defaults.bool(forKey: "player.continuationSuppressed")
        let data = defaults.data(forKey: PlaybackSnapshot.key)
            ?? defaults.data(forKey: PlaybackSnapshot.legacyKey)
        guard let data,
              let snapshot = try? JSONDecoder().decode(
                PlaybackSnapshot.self,
                from: data
              ),
              snapshot.queue.indices.contains(snapshot.currentIndex) else {
            return
        }
        queue = snapshot.queue
        sourceOrderedQueue = snapshot.queue
        restoredTrackIDs = Set(snapshot.queue.map(\.id))
        currentIndex = snapshot.currentIndex
        if let source = snapshot.source {
            queueSource = source
        } else if let mixID = snapshot.mixID, let mixTitle = snapshot.mixTitle {
            queueSource = .mix(id: mixID, title: mixTitle)
        } else if let mixTitle = snapshot.mixTitle {
            // v1 snapshots only had a title — keep mix behaviour alive
            // under a synthetic id so bans/filters still apply.
            queueSource = .mix(id: "restored:" + mixTitle, title: mixTitle)
        }
        if let raw = snapshot.mixRadioMode,
           let mode = MixRadioMode(rawValue: raw) {
            mixRadioMode = mode
        }
        loadedTrackID = nil
        duration = currentTrack?.duration ?? 0
        let storedElapsed = defaults.object(
            forKey: PlaybackSnapshot.elapsedKey
        ) as? TimeInterval
        let restoredPosition = max(storedElapsed ?? snapshot.elapsedTime, 0)
        updateElapsedTime(
            duration > 0 ? min(restoredPosition, duration) : restoredPosition,
            forceProgressPublish: true
        )
        lastPersistedQueueSignature = snapshot.queue.map(\.id).joined(separator: "|")
            + "#\(snapshot.currentIndex)"
        requiresStreamRefresh = true
        if let track = currentTrack {
            nowPlaying.update(
                track: track,
                elapsedTime: elapsedTime,
                rate: 0,
                defaultRate: Float(settings.playbackSpeed),
                queueCount: queue.count,
                queueIndex: currentIndex ?? 0, duration: duration, intendsPlayback: isPlaying
            )
        }
    }
}

private struct PlaybackSnapshot: Codable {
    static let key = "player.playback.snapshot.v2"
    static let legacyKey = "player.playback.snapshot.v1"
    static let elapsedKey = "player.playback.elapsed.v1"

    let queue: [Track]
    let currentIndex: Int
    let elapsedTime: TimeInterval
    var mixID: String? = nil
    var mixTitle: String? = nil
    var mixRadioMode: String? = nil
    var source: QueueSource? = nil
}
