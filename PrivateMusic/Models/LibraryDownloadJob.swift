import Foundation
import Observation

struct LibraryDownloadSnapshot: Codable, Sendable {
    enum Scope: String, Codable, Sendable { case selection }

    /// Missing in older manifests; those are full-library downloads.
    var scope: Scope?
    var pending: [Track] = []
    var nextOffset: Int? = 0
    var completed = 0
    var total = 0
    var wifiOnly = true
    var finished: Bool { pending.isEmpty && nextOffset == nil }
    var isSelection: Bool { scope == .selection }

    /// Metadata-only seed. The existing authenticated downloader refreshes
    /// the authorized track URL at transfer time; never persist a stream URL
    /// simply because the user chose that row.
    static func selected(_ tracks: [Track]) -> LibraryDownloadSnapshot? {
        var seen = Set<String>()
        let pending = tracks.filter {
            !$0.isLocal && $0.trackID > 0 && $0.ownerID != 0 && seen.insert($0.id).inserted
        }.map { track in
            let duration = track.duration.isFinite && track.duration >= 0
                && track.duration < Double(Int.max) ? track.duration : 0
            return Track(
                trackID: track.trackID, ownerID: track.ownerID,
                title: track.title, artist: track.artist, albumTitle: track.albumTitle,
                duration: duration, streamURL: nil, artworkURL: nil,
                accessKey: track.accessKey
            )
        }
        guard !pending.isEmpty else { return nil }
        return LibraryDownloadSnapshot(
            scope: .selection, pending: pending, nextOffset: nil,
            completed: 0, total: pending.count, wifiOnly: true
        )
    }
}

enum LibraryDownloadSelectionError: LocalizedError, Equatable {
    case accountUnavailable
    case existingJob
    case noTracks

    var errorDescription: String? {
        switch self {
        case .accountUnavailable: return L10n.text("features.download.selection.account")
        case .existingJob: return L10n.text("features.download.selection.busy")
        case .noTracks: return L10n.text("features.download.selection.empty")
        }
    }
}

enum LibraryDownloadNetworkPolicy {
    enum Block: Equatable {
        case offline, wifiRequired, constrained

        var message: String {
            switch self {
            case .offline: return APIError.offline.localizedDescription
            case .wifiRequired: return L10n.text("features.download.need_wifi")
            case .constrained: return L10n.text("features.download.selection.low_data")
            }
        }
    }

    static func block(
        state: NetworkMonitor.State,
        transport: NetworkMonitor.Transport,
        wifiOnly: Bool,
        selection: Bool
    ) -> Block? {
        if state == .offline { return .offline }
        if wifiOnly || selection {
            guard transport == .wifi || transport == .wired else { return .wifiRequired }
        }
        // NetworkMonitor also treats expensive paths as constrained.
        // Selection downloads are manual, Wi-Fi-only work and must wait
        // rather than consume bandwidth on any constrained network.
        if selection && state == .constrained { return .constrained }
        return nil
    }
}

@MainActor @Observable
final class LibraryDownloadJob {
    private(set) var snapshot = LibraryDownloadSnapshot()
    private(set) var running = false
    private(set) var error: String?
    private(set) var hasJob = false
    @ObservationIgnored private var accountID: Int?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var networkObservation: ObservationLoop.Token?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private let directory: URL

    init(directory: URL? = nil) {
        self.directory = directory ?? FileManager.default.urls(for: .applicationSupportDirectory,
            in: .userDomainMask)[0].appendingPathComponent("LibraryDownloads", isDirectory: true)
    }

    func configure(accountID: Int?) {
        guard self.accountID != accountID else { return }
        pause()
        self.accountID = accountID
        snapshot = LibraryDownloadSnapshot(); hasJob = false; error = nil
        if let file, let data = try? Data(contentsOf: file),
           let saved = try? JSONDecoder().decode(LibraryDownloadSnapshot.self, from: data) {
            snapshot = saved; hasJob = true
        }
    }

    func pause() {
        error = nil
        generation = UUID()
        networkObservation?.isCancelled = true
        networkObservation = nil
        task?.cancel(); task = nil; running = false
    }

    func cancel() {
        pause()
        if let file { try? FileManager.default.removeItem(at: file) }
        snapshot = LibraryDownloadSnapshot(); hasJob = false; error = nil
    }

    /// Prepare a selected subset without starting the worker. A successful
    /// atomic write is required before publishing the replacement snapshot.
    /// Paused and running jobs always keep their original selection/offset.
    func prepareSelection(_ tracks: [Track], accountID expectedAccountID: Int) throws {
        guard accountID == expectedAccountID else { throw LibraryDownloadSelectionError.accountUnavailable }
        guard !running, !hasJob || snapshot.finished else { throw LibraryDownloadSelectionError.existingJob }
        guard let proposed = LibraryDownloadSnapshot.selected(tracks) else {
            throw LibraryDownloadSelectionError.noTracks
        }
        try persist(proposed)
        snapshot = proposed
        hasJob = true
        error = nil
    }

    func start(environment: AppEnvironment, wifiOnly: Bool) {
        guard !running, let accountID,
              accountID == environment.sessionStore.resolvedOfflineAccountID,
              OfflineDownloadsFeature.isEnabled, !environment.isShareSessionActive else { return }
        // A completed selection cannot be resumed as an entire library;
        // the management screen must dismiss it before a new full job starts.
        guard !hasJob || !snapshot.isSelection || !snapshot.finished else { return }
        var proposed = hasJob && !snapshot.finished ? snapshot : LibraryDownloadSnapshot()
        proposed.wifiOnly = proposed.isSelection || wifiOnly
        do {
            try persist(proposed)
        } catch {
            // Keep any previously saved paused/completed job intact.
            self.error = error.localizedDescription
            return
        }
        snapshot = proposed; hasJob = true; error = nil
        if let block = LibraryDownloadNetworkPolicy.block(
            state: environment.networkMonitor.state,
            transport: environment.networkMonitor.transport,
            wifiOnly: snapshot.wifiOnly, selection: snapshot.isSelection
        ) {
            error = block.message
            return
        }
        let accountRevision = environment.sessionStore.accountRevision
        running = true
        let request = UUID(); generation = request
        task = Task { [weak self, weak environment] in
            guard let self, let environment else { return }
            defer {
                if self.generation == request {
                    self.networkObservation?.isCancelled = true
                    self.networkObservation = nil
                    self.running = false; self.task = nil
                }
            }
            do {
                while !self.snapshot.finished {
                    try Task.checkCancellation()
                    guard self.generation == request, self.accountID == accountID,
                          environment.sessionStore.accountRevision == accountRevision,
                          environment.sessionStore.resolvedOfflineAccountID == accountID else { throw CancellationError() }
                    guard OfflineDownloadsFeature.isEnabled, !environment.isShareSessionActive else {
                        throw CancellationError()
                    }
                    if let block = LibraryDownloadNetworkPolicy.block(
                        state: environment.networkMonitor.state,
                        transport: environment.networkMonitor.transport,
                        wifiOnly: self.snapshot.wifiOnly,
                        selection: self.snapshot.isSelection
                    ) {
                        throw APIError.server(code: 0, message: block.message)
                    }
                    if let track = self.snapshot.pending.first {
                        // Existing files are promoted to manual retention without re-downloading.
                        // A stale manifest record is not a local file; refresh its URL instead.
                        if environment.offlineStore.localURL(for: track) != nil {
                            try await environment.offlineStore.download(track, userAgent: environment.sessionStore.userAgent)
                        } else {
                            try await environment.downloadForOffline(track)
                        }
                        try Task.checkCancellation()
                        guard self.generation == request,
                              environment.sessionStore.accountRevision == accountRevision else { throw CancellationError() }
                        self.snapshot.pending.removeFirst()
                        self.snapshot.completed += 1
                        try self.persist()
                    } else if !self.snapshot.isSelection, let offset = self.snapshot.nextOffset {
                        let page = try await environment.withAuthorizedToken { token in
                            try await environment.musicService.library(accessToken: token, offset: offset, count: 200)
                        }
                        try Task.checkCancellation()
                        guard self.generation == request,
                              environment.sessionStore.accountRevision == accountRevision else { throw CancellationError() }
                        if let next = page.nextOffset, next <= offset { throw APIError.invalidResponse }
                        var seen = Set<String>()
                        self.snapshot.pending = page.items.filter { seen.insert($0.id).inserted }
                        self.snapshot.total = max(page.totalCount, self.snapshot.completed + self.snapshot.pending.count)
                        self.snapshot.nextOffset = page.nextOffset
                        try self.persist()
                    } else {
                        // Corrupt selection manifests must never walk the
                        // library cursor, nor spin if they contain one.
                        throw APIError.invalidResponse
                    }
                }
            } catch is CancellationError {
            } catch {
                if self.generation == request { self.error = error.localizedDescription }
            }
        }
        let observation = ObservationLoop.start { [weak self, weak environment] in
            guard let self, let environment else { return }
            let transport = environment.networkMonitor.transport
            let state = environment.networkMonitor.state
            let sharing = environment.isShareSessionActive
            let currentAccountRevision = environment.sessionStore.accountRevision
            guard self.running, self.generation == request else { return }
            if sharing || currentAccountRevision != accountRevision {
                self.pause()
            } else if let block = LibraryDownloadNetworkPolicy.block(
                state: state, transport: transport,
                wifiOnly: self.snapshot.wifiOnly, selection: self.snapshot.isSelection
            ) {
                // Cancelling detaches this subscriber from DownloadCoordinator;
                // it cancels the transfer when no other user action needs it.
                self.pause()
                self.error = block.message
            }
        }
        // ObservationLoop performs an initial check synchronously. A pause
        // during that check must not leave the old observer retained.
        if generation == request && running {
            networkObservation = observation
        } else {
            observation.isCancelled = true
        }
    }

    private var file: URL? { accountID.map { directory.appendingPathComponent("\($0).json") } }
    private func persist(_ proposed: LibraryDownloadSnapshot? = nil) throws {
        guard let file else { throw APIError.unauthorized }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var excludedDirectory = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try excludedDirectory.setResourceValues(values)
        try JSONEncoder().encode(proposed ?? snapshot).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
