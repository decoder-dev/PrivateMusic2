import Foundation

/// A per-store FIFO writer. Enqueuing happens synchronously, so manifest
/// snapshots cannot overtake each other while their caller is suspended.
/// `writeSync` also acts as a drain before an account switch.
final class OfflineManifestWriteQueue: @unchecked Sendable {
    private let queue = DispatchQueue(label: "PrivateMusic.OfflineManifestWriter")

    @MainActor
    func write<Record: Encodable & Sendable>(
        _ records: [Record],
        to url: URL
    ) async throws {
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                do {
                    try Self.writeSnapshot(records, to: url)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func writeSync<Record: Encodable & Sendable>(
        _ records: [Record],
        to url: URL
    ) throws {
        try queue.sync {
            try Self.writeSnapshot(records, to: url)
        }
    }

    private static func writeSnapshot<Record: Encodable>(
        _ records: [Record],
        to url: URL
    ) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(records)
        // Manifests persist track metadata (including stream access keys).
        // Until-first-unlock keeps offline playback working while the
        // device is locked but denies access before the first unlock and
        // to other-user data on shared devices.
        let options: Data.WritingOptions = [
            .atomic,
            .completeFileProtectionUntilFirstUserAuthentication,
        ]
        try data.write(to: url, options: options)
        // The backup contains a complete known-good snapshot rather than the
        // previous main file, which may itself have been truncated.
        try data.write(to: backupURL(for: url), options: options)
    }

    static func backupURL(for url: URL) -> URL {
        url.appendingPathExtension("backup")
    }
}

struct OfflineTrackRecord: Codable, Identifiable, Equatable, Sendable {
    let track: Track
    let relativePath: String
    let storage: OfflineTrackStorage?
    var retention: OfflineTrackRetention?
    let byteCount: Int64
    let downloadedAt: Date
    var lastPlayedAt: Date
    var playCount: Int

    var id: String { track.id }

    var resolvedStorage: OfflineTrackStorage {
        storage ?? .directFile
    }

    var resolvedRetention: OfflineTrackRetention {
        retention ?? .manual
    }

    enum CodingKeys: String, CodingKey {
        case track
        case relativePath
        case storage
        case retention
        case byteCount
        case downloadedAt
        case lastPlayedAt
        case playCount
    }

    init(
        track: Track,
        relativePath: String,
        storage: OfflineTrackStorage?,
        retention: OfflineTrackRetention?,
        byteCount: Int64,
        downloadedAt: Date,
        lastPlayedAt: Date,
        playCount: Int
    ) {
        self.track = track
        self.relativePath = relativePath
        self.storage = storage
        self.retention = retention
        self.byteCount = byteCount
        self.downloadedAt = downloadedAt
        self.lastPlayedAt = lastPlayedAt
        self.playCount = playCount
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        track = try container.decode(Track.self, forKey: .track)
        relativePath = try container.decode(String.self, forKey: .relativePath)
        storage = try container.decodeIfPresent(
            OfflineTrackStorage.self,
            forKey: .storage
        )
        retention = try container.decodeIfPresent(
            OfflineTrackRetention.self,
            forKey: .retention
        )
        byteCount = try container.decode(Int64.self, forKey: .byteCount)
        downloadedAt = try container.decode(Date.self, forKey: .downloadedAt)
        lastPlayedAt = try container.decodeIfPresent(
            Date.self,
            forKey: .lastPlayedAt
        ) ?? downloadedAt
        playCount = try container.decodeIfPresent(Int.self, forKey: .playCount)
            ?? 0
    }
}

enum OfflineTrackStorage: String, Codable, Sendable {
    case directFile
    case hlsPackage
}

enum OfflineTrackRetention: String, Codable, Sendable {
    case manual
    case automaticCache
}

enum OfflineTrackState: Equatable {
    case remote
    case downloading
    case available
}

struct StorageUsage: Sendable {
    let manualBytes: Int64
    let automaticBytes: Int64
    let artworkBytes: Int64
    let stagingBytes: Int64
    let orphanBytes: Int64
    let manualCount: Int
    let automaticCount: Int
    let totalCount: Int
    let limitBytes: Int64

    var audioBytes: Int64 { manualBytes + automaticBytes }

    var totalBytes: Int64 {
        manualBytes + automaticBytes + artworkBytes
            + stagingBytes + orphanBytes
    }

    var usageRatio: Double {
        guard limitBytes > 0 else { return 0 }
        return min(1, Double(totalBytes) / Double(limitBytes))
    }

    /// Share of the *audio* bytes stored manually (used by the segment bar).
    var manualRatio: Double {
        guard audioBytes > 0 else { return 0 }
        return Double(manualBytes) / Double(audioBytes)
    }
}

@MainActor
@Observable
final class OfflineTrackStore {
    static let maximumTrackSize: Int64 = 150_000_000
    static let minimumLibrarySize: Int64 = 5_000_000_000
    static let maximumLibrarySize: Int64 = 100_000_000_000

    private(set) var records: [String: OfflineTrackRecord] = [:]
    private(set) var downloadingTrackIDs: Set<String> = []
    private(set) var storageLimitBytes =
        OfflineTrackStore.minimumLibrarySize

    private let fileManager: FileManager
    private let rootURL: URL
    private let downloadService: TrackShareService
    private let downloadCoordinator: DownloadCoordinator
    private let manifestWriter = OfflineManifestWriteQueue()
    private let artworkByteCountProvider: () -> Int64
    private var activeAccountID: Int?
    // Changes on every account switch, including A → B → A. Work started
    // under an old configuration must never hydrate a later session.
    private var accountGeneration = UUID()
    private var downloadSubscribers: [String: Set<UUID>] = [:]
    private var protectedTrackIDProvider: (() -> String?)?
    private var isSaveScheduled = false
    private var hasPendingSave = false
    private var deferredManifestWrites: [
        (url: URL, records: [OfflineTrackRecord])
    ] = []

    private struct AuxiliaryUsage {
        var artworkBytes: Int64 = 0
        var stagingBytes: Int64 = 0
        var orphanBytes: Int64 = 0
    }

    private var auxiliaryUsage = AuxiliaryUsage()

    init(
        fileManager: FileManager = .default,
        rootURL: URL? = nil,
        downloadService: TrackShareService = TrackShareService(),
        downloadCoordinator: DownloadCoordinator? = nil,
        artworkByteCountProvider: @escaping () -> Int64 = {
            PlaylistArtworkBytesBox.shared.current()
        }
    ) {
        self.fileManager = fileManager
        self.downloadService = downloadService
        // Default arguments are nonisolated; `.shared` is MainActor-isolated.
        self.downloadCoordinator = downloadCoordinator ?? .shared
        self.artworkByteCountProvider = artworkByteCountProvider
        if let rootURL {
            self.rootURL = rootURL
        } else {
            let applicationSupport = (
                try? fileManager.url(
                    for: .applicationSupportDirectory,
                    in: .userDomainMask,
                    appropriateFor: nil,
                    create: true
                )
            ) ?? fileManager.temporaryDirectory
            self.rootURL = applicationSupport
                .appendingPathComponent("PrivateMusic", isDirectory: true)
                .appendingPathComponent("Offline", isDirectory: true)
                .appendingPathComponent("v1", isDirectory: true)
        }
    }

    func configure(accountID: Int?) {
        guard activeAccountID != accountID else { return }
        // Persist the snapshot while `accountDirectory` still points at the
        // old account. A delayed save resolves its destination lazily, so
        // switching first could otherwise lose a recent removal/promotion.
        if activeAccountID != nil, hasPendingSave {
            do {
                try saveManifestSync()
                hasPendingSave = false
            } catch {
                deferCurrentManifestWrite()
                hasPendingSave = false
            }
        }
        activeAccountID = accountID
        accountGeneration = UUID()
        downloadSubscribers.removeAll()
        downloadingTrackIDs.removeAll()
        let loaded = loadManifest()
        records = loaded.records
        reconcile(canDeleteOrphans: loaded.isTrusted)
    }

    func configureStorage(limitGB: Int) {
        let clamped = min(max(limitGB, 5), 100)
        let newLimit = Int64(clamped) * 1_000_000_000
        guard newLimit != storageLimitBytes else { return }
        storageLimitBytes = newLimit
        evictAutomaticCacheIfNeeded()
    }

    func configureEvictionProtection(
        currentTrackID: @escaping () -> String?
    ) {
        protectedTrackIDProvider = currentTrackID
    }

    func state(for track: Track) -> OfflineTrackState {
        if downloadingTrackIDs.contains(track.id) {
            return .downloading
        }
        return localURL(for: track) == nil ? .remote : .available
    }

    /// Cheap membership for list chrome. Does not `stat()` the filesystem —
    /// `reconcile()` / playback lookup keep file presence honest.
    func contains(_ track: Track) -> Bool {
        records[track.id] != nil
    }

    func localURL(for track: Track) -> URL? {
        guard let record = records[track.id],
              let directory = accountDirectory else {
            return nil
        }
        let url = resolvedURL(for: record, accountDirectory: directory)
        guard fileManager.fileExists(atPath: url.path) else { return nil }
        return url
    }

    /// Records backed by an actual file on disk. Derived counts, byte totals
    /// and lists must only ever reflect physically present files.
    var availableRecords: [OfflineTrackRecord] {
        records.values.filter {
            localURL(for: $0.track) != nil
        }
    }

    func record(for track: Track) -> OfflineTrackRecord? {
        guard localURL(for: track) != nil else { return nil }
        return records[track.id]
    }

    var downloadedTracks: [Track] {
        availableRecords
            .sorted { $0.downloadedAt > $1.downloadedAt }
            .map(\.track)
    }

    /// Number of tracks backed by an actual file on disk. The toolbar badge
    /// and the downloads list must count only these.
    var downloadedTrackCount: Int {
        availableRecords.count
    }

    /// Tracks the user explicitly saved. They are never evicted
    /// automatically and stay until the user removes them.
    var manualDownloads: [OfflineTrackRecord] {
        availableRecords
            .filter { $0.resolvedRetention == .manual }
            .sorted { $0.downloadedAt > $1.downloadedAt }
    }

    /// Tracks cached automatically after playback. They are evicted
    /// least-recently-played first when the cache needs space and can be
    /// cleared independently of manual downloads.
    var automaticCacheTracks: [OfflineTrackRecord] {
        availableRecords
            .filter { $0.resolvedRetention == .automaticCache }
            .sorted { $0.lastPlayedAt > $1.lastPlayedAt }
    }

    var manualDownloadsByteCount: Int64 {
        manualDownloads.reduce(0) { $0 + $1.byteCount }
    }

    var totalByteCount: Int64 {
        availableRecords.reduce(0) { $0 + $1.byteCount }
    }

    var automaticCacheByteCount: Int64 {
        automaticCacheTracks.reduce(0) { $0 + $1.byteCount }
    }

    var storageUsage: StorageUsage {
        // One validated inventory pass, not six filesystem walks per render.
        let available = availableRecords
        let manual = available.filter { $0.resolvedRetention == .manual }
        let automatic = available.filter { $0.resolvedRetention == .automaticCache }
        return StorageUsage(
            manualBytes: manual.reduce(0) { $0 + $1.byteCount },
            automaticBytes: automatic.reduce(0) { $0 + $1.byteCount },
            artworkBytes: auxiliaryUsage.artworkBytes,
            stagingBytes: auxiliaryUsage.stagingBytes,
            orphanBytes: auxiliaryUsage.orphanBytes,
            manualCount: manual.count, automaticCount: automatic.count,
            totalCount: available.count, limitBytes: storageLimitBytes
        )
    }

    func download(
        _ track: Track,
        userAgent: String?,
        retention: OfflineTrackRetention = .manual
    ) async throws {
        guard let accountID = activeAccountID else {
            throw APIError.unauthorized
        }
        try Task.checkCancellation()
        // The metadata can outlive an evicted/deleted file. Membership alone
        // does not establish that the track is available for offline use.
        if localURL(for: track) != nil {
            if retention == .manual,
               var record = records[track.id],
               record.resolvedRetention == .automaticCache {
                record.retention = .manual
                records[track.id] = record
                requestSave()
            }
            return
        }
        let generation = accountGeneration
        let subscriber = UUID()
        downloadSubscribers[track.id, default: []].insert(subscriber)
        downloadingTrackIDs.insert(track.id)
        defer {
            if accountGeneration == generation {
                downloadSubscribers[track.id]?.remove(subscriber)
                if downloadSubscribers[track.id]?.isEmpty == true {
                    downloadSubscribers.removeValue(forKey: track.id)
                    downloadingTrackIDs.remove(track.id)
                }
            }
        }
        // Downloads with the same track ID in different account generations
        // cannot safely coalesce; they write to different library snapshots.
        let coordinatorID = "\(generation.uuidString):\(track.id)"
        let requestedRetention: OfflineTrackRetention =
            records[track.id]?.resolvedRetention == .manual ? .manual : retention
        try await downloadCoordinator.download(id: coordinatorID) { [weak self] in
            guard let self else { throw CancellationError() }
            try await self.performDownload(
                track,
                accountID: accountID,
                generation: generation,
                userAgent: userAgent,
                retention: requestedRetention
            )
        }
        guard accountGeneration == generation else { throw CancellationError() }
        // A manual request may have joined an automatic-cache request already
        // running in DownloadCoordinator. In that case the shared operation
        // stores the automatic retention, so honor the stronger caller intent
        // after the shared task completes.
        if retention == .manual,
           activeAccountID == accountID,
           var record = records[track.id],
           record.resolvedRetention == .automaticCache {
            record.retention = .manual
            records[track.id] = record
            requestSave()
        }
    }

    private func performDownload(
        _ track: Track,
        accountID: Int,
        generation: UUID,
        userAgent: String?,
        retention: OfflineTrackRetention
    ) async throws {
        let maxRetries = 3
        var lastError: Error?

        for attempt in 0..<maxRetries {
            try Task.checkCancellation()
            do {
                guard activeAccountID == accountID, accountGeneration == generation else {
                    throw CancellationError()
                }
                try await downloadPreparedAudioFile(
                    track,
                    accountID: accountID,
                    generation: generation,
                    userAgent: userAgent,
                    retention: retention
                )
                return
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
                guard attempt + 1 < maxRetries else {
                    throw error
                }
                try Task.checkCancellation()
                try await Task.sleep(
                    for: .seconds(pow(2.0, Double(attempt)))
                )
            }
        }

        throw lastError ?? APIError.invalidResponse
    }

    /// Single unified pipeline: `TrackShareService` prefers a rewritten
    /// progressive MP3 when the live URL is still HLS, otherwise downloads
    /// the direct stream or converts HLS to M4A. The result is stored as a
    /// direct file.
    private func downloadPreparedAudioFile(
        _ track: Track,
        accountID: Int,
        generation: UUID,
        userAgent: String?,
        retention: OfflineTrackRetention
    ) async throws {
        let payload = try await downloadService.preparePayload(
            for: track,
            userAgent: userAgent,
            requiresMP3: false
        )
        let temporaryURL = payload.fileURL
        defer { Task { await downloadService.removeExportedFile(payload) } }
        try Task.checkCancellation()
        guard activeAccountID == accountID, accountGeneration == generation else {
            throw CancellationError()
        }

        let allowedExtensions = ["mp3", "m4a", "aac", "wav", "flac"]
        guard allowedExtensions.contains(
            temporaryURL.pathExtension.lowercased()
        ) else {
            throw offlineError("the_file_is_too_large_for_offline_download")
        }

        let attributes = try fileManager.attributesOfItem(
            atPath: temporaryURL.path
        )
        let byteCount =
            (attributes[.size] as? NSNumber)?.int64Value ?? 0
        guard byteCount > 0,
              byteCount <= Self.maximumTrackSize else {
            throw offlineError("the_file_is_too_large_for_offline_download")
        }
        try makeSpace(for: byteCount)
        try createProtectedDirectory(rootURL)
        try ensureFreeSpace(for: byteCount)

        guard let directory = accountDirectory else {
            throw APIError.unauthorized
        }
        let tracksDirectory = directory
            .appendingPathComponent("tracks", isDirectory: true)
        let stagingDirectory = directory
            .appendingPathComponent(".staging", isDirectory: true)
        try createProtectedDirectory(tracksDirectory)
        try createProtectedDirectory(stagingDirectory)

        let stagingURL = stagingDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension(temporaryURL.pathExtension)
        try fileManager.copyItem(at: temporaryURL, to: stagingURL)
        // Temporary staging files must never survive an error or cancel.
        defer { try? fileManager.removeItem(at: stagingURL) }

        let trackDirectory = tracksDirectory
            .appendingPathComponent(track.id, isDirectory: true)
        // The previous copy is parked, not deleted, until the new one is in
        // place: a full disk must not cost the user the audio they had.
        var parkedURL: URL?
        if fileManager.fileExists(atPath: trackDirectory.path) {
            let parked = tracksDirectory.appendingPathComponent(
                ".replaced-\(UUID().uuidString)",
                isDirectory: true
            )
            try fileManager.moveItem(at: trackDirectory, to: parked)
            parkedURL = parked
        }
        let destination = trackDirectory
            .appendingPathComponent("audio")
            .appendingPathExtension(temporaryURL.pathExtension)
        do {
            try createProtectedDirectory(trackDirectory)
            try fileManager.moveItem(at: stagingURL, to: destination)
            try setFileAttributes(destination)
        } catch {
            try? fileManager.removeItem(at: trackDirectory)
            if let parkedURL {
                try? fileManager.moveItem(at: parkedURL, to: trackDirectory)
            }
            throw error
        }
        if let parkedURL {
            try? fileManager.removeItem(at: parkedURL)
        }

        let storedTrack = Track(
            trackID: track.trackID,
            ownerID: track.ownerID,
            title: track.title,
            artist: track.artist,
            albumTitle: track.albumTitle,
            duration: track.duration,
            streamURL: nil,
            artworkURL: track.artworkURL,
            accessKey: track.accessKey,
            lyricsID: track.lyricsID,
            albumReference: track.albumReference,
            isHQ: track.isHQ
        )
        let relativePath = destination.path
            .replacingOccurrences(
                of: directory.path + "/",
                with: ""
            )
        let now = Date()
        records[track.id] = OfflineTrackRecord(
            track: storedTrack,
            relativePath: relativePath,
            storage: .directFile,
            retention: retention,
            byteCount: byteCount,
            downloadedAt: now,
            lastPlayedAt: now,
            playCount: 0
        )
        do {
            try await persistNow()
        } catch {
            // A switch during persistence must not roll back a record or
            // file which belongs to a newer account generation.
            if accountGeneration == generation {
                records.removeValue(forKey: track.id)
                try? fileManager.removeItem(at: trackDirectory)
            }
            throw error
        }
        guard accountGeneration == generation else { throw CancellationError() }
        refreshAuxiliaryUsage()
    }

    func remove(_ track: Track) {
        guard let record = records.removeValue(forKey: track.id),
              let directory = accountDirectory else {
            return
        }
        let fileURL = resolvedURL(
            for: record,
            accountDirectory: directory
        )
        switch record.resolvedStorage {
        case .directFile:
            let trackDirectory = fileURL.deletingLastPathComponent()
            if trackDirectory.standardizedFileURL.path.hasPrefix(
                directory.standardizedFileURL.path + "/"
            ) {
                try? fileManager.removeItem(at: trackDirectory)
            }
        case .hlsPackage:
            if isInsideAppContainer(fileURL) {
                try? fileManager.removeItem(at: fileURL)
            }
        }
        refreshAuxiliaryUsage()
        requestSave()
    }

    func markPlayed(_ track: Track) {
        guard var record = records[track.id] else { return }
        record.lastPlayedAt = Date()
        record.playCount += 1
        records[track.id] = record
        requestSave()
    }

    func removeAutomaticCache() {
        let tracks = records.values
            .filter { $0.resolvedRetention == .automaticCache }
            .map(\.track)
        for track in tracks {
            remove(track)
        }
    }

    /// Deletes every offline download safely: blocks new work, cancels and
    /// waits for in-flight downloads (playlist, manual and automatic all share
    /// the coordinator), then removes files, reconciles and reopens the queue.
    func removeAll() async {
        let generation = accountGeneration
        downloadCoordinator.cancelAll()
        defer { downloadCoordinator.unblockQueue() }
        await downloadCoordinator.waitUntilIdle()
        guard accountGeneration == generation else { return }
        let tracks = records.values.map(\.track)
        for track in tracks {
            remove(track)
        }
        reconcile()
    }

    /// Reconciles records against the real file system: drops metadata whose
    /// file is missing, validates HLS packages, removes safe orphan files,
    /// recalculates byte counts and publishes one consistent snapshot.
    func reconcile(canDeleteOrphans: Bool = true) {
        guard let directory = accountDirectory else { return }
        var reconciled = records
        for (id, record) in records {
            let url = resolvedURL(
                for: record,
                accountDirectory: directory
            )
            let isPresent: Bool
            switch record.resolvedStorage {
            case .directFile:
                isPresent = fileManager.fileExists(atPath: url.path)
            case .hlsPackage:
                isPresent = isUsableHLSPackage(at: url)
            }
            guard isPresent else {
                reconciled.removeValue(forKey: id)
                continue
            }
            let actualSize = record.resolvedStorage == .directFile
                ? actualFileSize(at: url)
                : allocatedSize(at: url)
            if actualSize > 0, actualSize != record.byteCount {
                reconciled[id] = OfflineTrackRecord(
                    track: record.track,
                    relativePath: record.relativePath,
                    storage: record.storage,
                    retention: record.retention,
                    byteCount: actualSize,
                    downloadedAt: record.downloadedAt,
                    lastPlayedAt: record.lastPlayedAt,
                    playCount: record.playCount
                )
            }
        }
        if canDeleteOrphans {
            removeSafeOrphans(
                directory: directory,
                referencedIDs: Set(reconciled.keys)
            )
        }
        if let staging = accountDirectory?
            .appendingPathComponent(".staging", isDirectory: true) {
            try? fileManager.removeItem(at: staging)
        }
        records = reconciled
        refreshAuxiliaryUsage()
        if canDeleteOrphans {
            do {
                try saveManifestSync()
                hasPendingSave = false
            } catch {
                hasPendingSave = true
            }
        }
    }

    /// Throttled manifest persistence (defect 21): removes and play-count
    /// updates never rewrite the full manifest per event on the main thread.
    func flushPendingSave() async throws {
        hasPendingSave = false
        isSaveScheduled = false
        do {
            try await flushDeferredManifestWrites()
            try await persistNow()
        } catch {
            hasPendingSave = true
            throw error
        }
    }

    private func requestSave() {
        hasPendingSave = true
        guard !isSaveScheduled else { return }
        isSaveScheduled = true
        Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(300))
            } catch {
                return
            }
            guard let self else { return }
            self.isSaveScheduled = false
            guard self.hasPendingSave else { return }
            self.hasPendingSave = false
            do {
                try await self.persistNow()
            } catch {
                self.hasPendingSave = true
            }
            if self.hasPendingSave {
                self.requestSave()
            }
        }
    }

    /// Immediate off-main encode + write of the current snapshot. Throws so
    /// callers can roll back a just-committed file (defect 19).
    private func persistNow() async throws {
        let generation = accountGeneration
        try await flushDeferredManifestWrites()
        guard accountGeneration == generation else { throw CancellationError() }
        guard let directory = accountDirectory,
              let manifestURL else {
            throw APIError.unauthorized
        }
        try createProtectedDirectory(directory)
        let values = records.values.sorted { $0.id < $1.id }
        let writeURL = manifestURL
        try await manifestWriter.write(values, to: writeURL)
        try setFileAttributes(writeURL)
        try setFileAttributes(OfflineManifestWriteQueue.backupURL(for: writeURL))
    }

    private var accountDirectory: URL? {
        guard let activeAccountID else { return nil }
        return rootURL
            .appendingPathComponent(String(activeAccountID), isDirectory: true)
    }

    private var manifestURL: URL? {
        accountDirectory?.appendingPathComponent("index.json")
    }

    private struct LossyRecord: Decodable {
        let value: OfflineTrackRecord?

        init(from decoder: Decoder) throws {
            value = try? OfflineTrackRecord(from: decoder)
        }
    }

    private struct ManifestLoadResult {
        let records: [String: OfflineTrackRecord]
        let isTrusted: Bool
    }

    private func loadManifest() -> ManifestLoadResult {
        guard let manifestURL else {
            return ManifestLoadResult(records: [:], isTrusted: false)
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let candidates = [
            manifestURL,
            OfflineManifestWriteQueue.backupURL(for: manifestURL)
        ]
        for candidate in candidates {
            guard let data = try? Data(contentsOf: candidate),
                  let wrapped = try? decoder.decode(
                    [LossyRecord].self,
                    from: data
                  ) else {
                continue
            }
            // One undecodable record must not empty the whole library.
            let values = wrapped.compactMap(\.value)
            // Manifests written by older builds may lack file protection;
            // upgrade them on sight so the at-rest policy holds for
            // pre-existing indexes too.
            try? setFileAttributes(manifestURL)
            try? setFileAttributes(
                OfflineManifestWriteQueue.backupURL(for: manifestURL)
            )
            var result: [String: OfflineTrackRecord] = [:]
            for record in values {
                if let existing = result[record.id],
                   existing.downloadedAt > record.downloadedAt {
                    continue
                }
                result[record.id] = record
            }
            return ManifestLoadResult(records: result, isTrusted: true)
        }
        // A missing or corrupt index must never authorize orphan deletion.
        return ManifestLoadResult(records: [:], isTrusted: false)
    }

    private func saveManifestSync() throws {
        guard let directory = accountDirectory,
              let manifestURL else {
            throw APIError.unauthorized
        }
        try createProtectedDirectory(directory)
        let values = records.values.sorted { $0.id < $1.id }
        try manifestWriter.writeSync(values, to: manifestURL)
        try setFileAttributes(manifestURL)
        try setFileAttributes(OfflineManifestWriteQueue.backupURL(for: manifestURL))
    }

    private func deferCurrentManifestWrite() {
        guard let manifestURL else { return }
        deferredManifestWrites.append((
            manifestURL,
            records.values.sorted { $0.id < $1.id }
        ))
    }

    private func flushDeferredManifestWrites() async throws {
        while let pending = deferredManifestWrites.first {
            try await manifestWriter.write(pending.records, to: pending.url)
            deferredManifestWrites.removeFirst()
        }
    }

    /// Removes unreferenced directories inside `tracks/` (safe orphans: a
    /// direct-file track owns exactly one directory named by its `Track.id`).
    private func removeSafeOrphans(
        directory: URL,
        referencedIDs: Set<String>
    ) {
        let tracksDirectory = directory
            .appendingPathComponent("tracks", isDirectory: true)
        guard fileManager.fileExists(atPath: tracksDirectory.path) else {
            return
        }
        guard let items = try? fileManager.contentsOfDirectory(
            atPath: tracksDirectory.path
        ) else {
            return
        }
        for item in items {
            guard !referencedIDs.contains(item) else { continue }
            let url = tracksDirectory.appendingPathComponent(item)
            try? fileManager.removeItem(at: url)
        }
    }

    private func isUsableHLSPackage(at url: URL) -> Bool {
        guard fileManager.fileExists(atPath: url.path) else { return false }
        guard let enumerator = fileManager.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return false
        }
        for case let fileURL as URL in enumerator {
            let values = try? fileURL.resourceValues(
                forKeys: [.isRegularFileKey]
            )
            if values?.isRegularFile == true {
                return true
            }
        }
        return false
    }

    private func actualFileSize(at url: URL) -> Int64 {
        let attributes = try? fileManager.attributesOfItem(atPath: url.path)
        return (attributes?[.size] as? NSNumber)?.int64Value ?? 0
    }

    private func refreshAuxiliaryUsage() {
        var result = AuxiliaryUsage()
        result.artworkBytes = artworkByteCountProvider()
        if let directory = accountDirectory {
            let staging = directory
                .appendingPathComponent(".staging", isDirectory: true)
            if fileManager.fileExists(atPath: staging.path) {
                result.stagingBytes = allocatedSize(at: staging)
            }
            result.orphanBytes = orphanFileBytes(in: directory)
        }
        auxiliaryUsage = result
    }

    /// Bytes of files inside the account directory that no record references
    /// (excluding the manifest and the staging folder itself).
    private func orphanFileBytes(in directory: URL) -> Int64 {
        let referenced = Set(
            records.values
                .filter { $0.resolvedStorage == .directFile }
                .map(\.relativePath)
        )
        let keys: Set<URLResourceKey> = [
            .isRegularFileKey,
            .totalFileAllocatedSizeKey
        ]
        guard let enumerator = fileManager.enumerator(
            at: directory,
            includingPropertiesForKeys: Array(keys),
            options: []
        ) else {
            return 0
        }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            let relative = fileURL.path.replacingOccurrences(
                of: directory.path + "/",
                with: ""
            )
            if relative == "index.json"
                || relative == "index.json.backup"
                || referenced.contains(relative) {
                continue
            }
            let values = try? fileURL.resourceValues(forKeys: keys)
            guard values?.isRegularFile == true else { continue }
            total += Int64(
                values?.totalFileAllocatedSize
                    ?? values?.fileAllocatedSize
                    ?? 0
            )
        }
        return total
    }

    private func createProtectedDirectory(_ url: URL) throws {
        try fileManager.createDirectory(
            at: url,
            withIntermediateDirectories: true
        )
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutableURL = url
        try? mutableURL.setResourceValues(values)
        do {
            try fileManager.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: url.path
            )
        } catch {
            AppLog.shared.failure(.app, "Apply file protection", error)
        }
    }

    private func setFileAttributes(_ url: URL) throws {
        do {
            try fileManager.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: url.path
            )
        } catch {
            AppLog.shared.failure(.app, "Apply file protection", error)
        }
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutableURL = url
        try? mutableURL.setResourceValues(values)
    }

    private func ensureFreeSpace(for byteCount: Int64) throws {
        let values = try rootURL.resourceValues(
            forKeys: [.volumeAvailableCapacityForImportantUsageKey]
        )
        if let capacity = values.volumeAvailableCapacityForImportantUsage,
           capacity < byteCount + 100_000_000 {
            throw offlineError("there_is_not_enough_free_storage_on_this_device")
        }
    }

    private func makeSpace(for incomingByteCount: Int64) throws {
        evictAutomaticCache(
            releasing: totalByteCount + incomingByteCount - storageLimitBytes
        )
        guard totalByteCount + incomingByteCount <= storageLimitBytes else {
            throw offlineError(
                "the_selected_offline_storage_limit_has_been_reached"
            )
        }
    }

    private func evictAutomaticCacheIfNeeded() {
        guard totalByteCount > storageLimitBytes else { return }
        evictAutomaticCache(releasing: totalByteCount - storageLimitBytes)
    }

    /// Removes automatic-cache tracks, least recently played first, until
    /// `required` bytes are released. Manual saves and the track playing now
    /// are never touched. The ordering rule lives in Rust
    /// (`native/pm-native/src/offline.rs`).
    private func evictAutomaticCache(releasing required: Int64) {
        guard required > 0 else { return }
        let protectedID = protectedTrackIDProvider?()
        let entries = Array(records.values)
        let candidates = entries.map { record in
            pm_eviction_candidate(
                last_played_at: record.lastPlayedAt.timeIntervalSinceReferenceDate,
                byte_count: record.byteCount,
                evictable: record.resolvedRetention == .automaticCache
                    && record.id != protectedID
            )
        }
        var chosen = [Int32](repeating: 0, count: entries.count)
        let count = candidates.withUnsafeBufferPointer { input in
            chosen.withUnsafeMutableBufferPointer { output in
                Int(pm_offline_select_evictions(
                    input.baseAddress, Int32(clamping: input.count), required,
                    output.baseAddress, Int32(clamping: output.count)
                ))
            }
        }
        for index in chosen.prefix(count) {
            remove(entries[Int(index)].track)
        }
    }

    private func resolvedURL(
        for record: OfflineTrackRecord,
        accountDirectory: URL
    ) -> URL {
        switch record.resolvedStorage {
        case .directFile:
            return accountDirectory.appendingPathComponent(
                record.relativePath
            )
        case .hlsPackage:
            return homeDirectory.appendingPathComponent(
                record.relativePath
            )
        }
    }

    private var homeDirectory: URL {
        URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
    }

    private func isInsideAppContainer(_ url: URL) -> Bool {
        url.standardizedFileURL.path.hasPrefix(
            homeDirectory.standardizedFileURL.path + "/"
        )
    }

    private func allocatedSize(at url: URL) -> Int64 {
        let keys: Set<URLResourceKey> = [
            .isRegularFileKey,
            .fileAllocatedSizeKey,
            .totalFileAllocatedSizeKey
        ]
        guard let enumerator = fileManager.enumerator(
            at: url,
            includingPropertiesForKeys: Array(keys),
            options: []
        ) else {
            let values = try? url.resourceValues(forKeys: keys)
            return Int64(
                values?.totalFileAllocatedSize
                    ?? values?.fileAllocatedSize
                    ?? 0
            )
        }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            let values = try? fileURL.resourceValues(forKeys: keys)
            guard values?.isRegularFile == true else { continue }
            total += Int64(
                values?.totalFileAllocatedSize
                    ?? values?.fileAllocatedSize
                    ?? 0
            )
        }
        return total
    }

    private func offlineError(_ message: String) -> APIError {
        APIError.server(code: 507, message: L10n.text(message))
    }
}
