import Foundation
import Observation

enum SearchScope: String, CaseIterable {
    case tracks = "library.tracks"
    case artists = "artists"
    case albums = "library.albums"
    case playlists = "library.playlists"

    var title: String { L10n.text(rawValue) }

    var emptyTitle: String {
        switch self {
        case .tracks: "no_tracks_found"
        case .artists: "no_artists_found"
        case .albums: "no_albums_found"
        case .playlists: "no_playlists_found"
        }
    }

    var emptyIcon: String {
        switch self {
        case .tracks: "music.note"
        case .artists: "person.wave.2"
        case .albums: "square.stack"
        case .playlists: "rectangle.stack"
        }
    }

    var errorTitle: String {
        switch self {
        case .tracks, .artists: "search_error"
        case .albums: "album_search_failed"
        case .playlists: "playlist_search_failed"
        }
    }
}

enum SearchViewState: Equatable {
    case idle
    case needsMoreCharacters
    case loading
    case results
    case empty
    case failure(String)
}

/// One selected category, rather than an aggregate across hidden requests.
/// The view can keep data from other categories without displaying their errors.
struct SearchScopePresentation {
    let state: SearchViewState
    var isLoading = false
    var canLoadMore = false
    var errorMessage: String? = nil
    var offersVPNHelp = false
    var retryLoadsNextPage = false
}

@MainActor
@Observable
final class SearchViewModel {
    typealias SearchOperation =
        (String, Int, Int) async throws -> MusicPage<Track>
    typealias ArtistSearchOperation =
        (String, Int, Int) async throws -> [VKArtist]
    typealias AlbumSearchOperation =
        (String, Int, Int) async throws -> MusicPage<Album>
    typealias PlaylistSearchOperation =
        (String, Int, Int) async throws -> MusicPage<Playlist>
    typealias AddOperation = (Track) async throws -> Track

    static let minimumQueryLength = 2

    var query = "" {
        didSet {
            if oldValue.trimmingCharacters(in: .whitespacesAndNewlines) != normalizedQuery {
                invalidateSearchesForChangedQuery()
            }
        }
    }
    private(set) var tracks: [Track] = []
    private(set) var artists: [VKArtist] = []
    private(set) var albums: [Album] = []
    private(set) var playlists: [Playlist] = []
    private(set) var isLoading = false
    private(set) var isLoadingMore = false
    private(set) var isLoadingArtists = false
    private(set) var isLoadingMoreArtists = false
    private(set) var artistErrorMessage: String? {
        didSet {
            if artistErrorMessage == nil {
                artistOffersVPNHelp = false
                artistPaginationFailed = false
            }
        }
    }
    private var artistOffersVPNHelp = false
    private var artistPaginationFailed = false
    private(set) var isLoadingAlbums = false
    private(set) var isLoadingMoreAlbums = false
    private(set) var isLoadingPlaylists = false
    private(set) var isLoadingMorePlaylists = false
    var albumErrorMessage: String? {
        didSet {
            if albumErrorMessage == nil {
                albumOffersVPNHelp = false
                albumPaginationFailed = false
            }
        }
    }
    private(set) var albumOffersVPNHelp = false
    private var albumPaginationFailed = false
    var playlistErrorMessage: String? {
        didSet {
            if playlistErrorMessage == nil {
                playlistOffersVPNHelp = false
                playlistPaginationFailed = false
            }
        }
    }
    private(set) var playlistOffersVPNHelp = false
    private var playlistPaginationFailed = false
    private(set) var recentQueries: [String]
    private(set) var errorMessage: String? {
        didSet { if errorMessage == nil { trackOffersVPNHelp = false } }
    }
    private(set) var trackOffersVPNHelp = false
    private(set) var paginationErrorMessage: String? {
        didSet { if paginationErrorMessage == nil { paginationOffersVPNHelp = false } }
    }
    private(set) var paginationOffersVPNHelp = false
    var actionErrorMessage: String?

    private var searchTask: Task<Void, Never>?
    private var artistSearchTask: Task<Void, Never>?
    private var artistPaginationTask: Task<Void, Never>?
    private var artistSearchRevision = 0
    private var artistNextOffset: Int?
    private var activeArtistQuery = ""
    private var albumSearchTask: Task<Void, Never>?
    private var playlistSearchTask: Task<Void, Never>?
    private var searchRevision = 0
    private var nextOffset: Int?
    private var activeQuery = ""
    private var albumSearchRevision = 0
    private var albumNextOffset: Int?
    private var activeAlbumQuery = ""
    private var playlistSearchRevision = 0
    private var playlistNextOffset: Int?
    private var activePlaylistQuery = ""
    private let defaults: UserDefaults
    private let historyKey = "search.recent.queries.v1"
    private let debounceDuration: Duration

    init(
        defaults: UserDefaults = .standard,
        debounceDuration: Duration = .milliseconds(320)
    ) {
        self.defaults = defaults
        self.debounceDuration = debounceDuration
        recentQueries = Self.normalizedHistory(
            defaults.stringArray(forKey: historyKey) ?? []
        )
    }

    var normalizedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Aggregate state for existing model tests and diagnostics; rendered categories use presentation(for:).
    var state: SearchViewState {
        if normalizedQuery.isEmpty {
            return .idle
        }
        if normalizedQuery.count < Self.minimumQueryLength {
            return .needsMoreCharacters
        }
        if (isLoading || isLoadingArtists || isLoadingAlbums || isLoadingPlaylists),
           tracks.isEmpty,
           artists.isEmpty,
           albums.isEmpty,
           playlists.isEmpty {
            return .loading
        }
        if !tracks.isEmpty || !artists.isEmpty || !albums.isEmpty || !playlists.isEmpty {
            return .results
        }
        if let message = errorMessage ?? artistErrorMessage ?? albumErrorMessage
            ?? playlistErrorMessage {
            return .failure(message)
        }
        if activeQuery == normalizedQuery
            || activeArtistQuery == normalizedQuery
            || activeAlbumQuery == normalizedQuery
            || activePlaylistQuery == normalizedQuery {
            return .empty
        }
        return .idle
    }

    func presentation(for scope: SearchScope) -> SearchScopePresentation {
        let query = normalizedQuery
        guard !query.isEmpty else { return SearchScopePresentation(state: .idle) }
        guard query.count >= Self.minimumQueryLength else {
            return SearchScopePresentation(state: .needsMoreCharacters)
        }

        let resolvedQuery: String
        let hasMatches: Bool
        let loading: Bool
        let offset: Int?
        let error: String?
        let vpn: Bool
        let paginationFailed: Bool
        switch scope {
        case .tracks:
            resolvedQuery = activeQuery
            hasMatches = !tracks.isEmpty
            loading = isLoading || isLoadingMore
            offset = nextOffset
            error = errorMessage ?? paginationErrorMessage
            vpn = errorMessage != nil ? trackOffersVPNHelp : paginationOffersVPNHelp
            paginationFailed = errorMessage == nil && paginationErrorMessage != nil
        case .artists:
            resolvedQuery = activeArtistQuery
            hasMatches = !artists.isEmpty
            loading = isLoadingArtists || isLoadingMoreArtists
            offset = artistNextOffset
            error = artistErrorMessage
            vpn = artistOffersVPNHelp
            paginationFailed = artistPaginationFailed
        case .albums:
            resolvedQuery = activeAlbumQuery
            hasMatches = !albums.isEmpty
            loading = isLoadingAlbums || isLoadingMoreAlbums
            offset = albumNextOffset
            error = albumErrorMessage
            vpn = albumOffersVPNHelp
            paginationFailed = albumPaginationFailed
        case .playlists:
            resolvedQuery = activePlaylistQuery
            hasMatches = !playlists.isEmpty
            loading = isLoadingPlaylists || isLoadingMorePlaylists
            offset = playlistNextOffset
            error = playlistErrorMessage
            vpn = playlistOffersVPNHelp
            paginationFailed = playlistPaginationFailed
        }

        // A newly typed query can reach the view before onChange starts its
        // network request. Never show another query's results or error.
        guard resolvedQuery == query else {
            return SearchScopePresentation(state: loading ? .loading : .idle, isLoading: loading)
        }
        let state: SearchViewState
        if hasMatches {
            state = .results
        } else if loading {
            state = .loading
        } else if let error {
            state = .failure(error)
        } else {
            state = .empty
        }
        return SearchScopePresentation(
            state: state,
            isLoading: loading,
            canLoadMore: offset != nil,
            errorMessage: error,
            offersVPNHelp: error != nil && vpn,
            retryLoadsNextPage: error != nil && paginationFailed
        )
    }

    var failureOffersVPNHelp: Bool {
        if errorMessage != nil { return trackOffersVPNHelp }
        if artistErrorMessage != nil { return artistOffersVPNHelp }
        if albumErrorMessage != nil { return albumOffersVPNHelp }
        if playlistErrorMessage != nil { return playlistOffersVPNHelp }
        return false
    }

    func schedule(
        operation: @escaping SearchOperation
    ) {
        beginSearch(
            delay: debounceDuration,
            operation: operation
        )
    }

    func submit(
        operation: @escaping SearchOperation
    ) {
        beginSearch(delay: .zero, operation: operation)
    }

    func scheduleArtists(operation: @escaping ArtistSearchOperation) {
        beginArtistSearch(delay: debounceDuration, operation: operation)
    }

    func submitArtists(operation: @escaping ArtistSearchOperation) {
        beginArtistSearch(delay: .zero, operation: operation)
    }

    func scheduleAlbums(operation: @escaping AlbumSearchOperation) {
        beginAlbumSearch(delay: debounceDuration, operation: operation)
    }

    func submitAlbums(operation: @escaping AlbumSearchOperation) {
        beginAlbumSearch(delay: .zero, operation: operation)
    }

    func schedulePlaylists(operation: @escaping PlaylistSearchOperation) {
        beginPlaylistSearch(delay: debounceDuration, operation: operation)
    }

    /// Flipping scopes must not throw away pages the user already loaded.
    var needsTrackSearch: Bool {
        !isLoading && !isLoadingMore && normalizedQuery != activeQuery
    }

    var needsArtistSearch: Bool {
        !isLoadingArtists && !isLoadingMoreArtists && normalizedQuery != activeArtistQuery
    }

    var needsAlbumSearch: Bool {
        !isLoadingAlbums && !isLoadingMoreAlbums && normalizedQuery != activeAlbumQuery
    }

    var needsPlaylistSearch: Bool {
        !isLoadingPlaylists && !isLoadingMorePlaylists && normalizedQuery != activePlaylistQuery
    }

    func submitPlaylists(operation: @escaping PlaylistSearchOperation) {
        beginPlaylistSearch(delay: .zero, operation: operation)
    }

    /// The artist API returns only a list, without a total or cursor. A
    /// short page may still have more results; an empty/repeated page ends
    /// the search. An extra request at the end is preferable to missing rows.
    static let artistPageSize = 50

    private func beginArtistSearch(
        delay: Duration,
        operation: @escaping ArtistSearchOperation
    ) {
        artistSearchTask?.cancel()
        artistPaginationTask?.cancel()
        artistSearchRevision += 1
        let revision = artistSearchRevision
        let requestedQuery = normalizedQuery
        artistErrorMessage = nil
        isLoadingMoreArtists = false
        guard requestedQuery.count >= Self.minimumQueryLength else {
            artists = []
            artistNextOffset = nil
            activeArtistQuery = ""
            isLoadingArtists = false
            return
        }
        if requestedQuery != activeArtistQuery {
            artists = []
            artistNextOffset = nil
        }
        isLoadingArtists = true
        artistSearchTask = Task {
            defer {
                if revision == artistSearchRevision {
                    isLoadingArtists = false
                }
            }
            do {
                try await Task.sleep(for: delay)
                let page = try await operation(requestedQuery, 0, Self.artistPageSize)
                guard revision == artistSearchRevision, requestedQuery == normalizedQuery,
                      !Task.isCancelled else { return }
                artists = Self.uniqueArtists(page)
                artistNextOffset = Self.nextArtistOffset(after: 0, received: page.count, added: artists.count)
                activeArtistQuery = requestedQuery
                if !artists.isEmpty {
                    record(requestedQuery)
                }
            } catch {
                guard revision == artistSearchRevision, requestedQuery == normalizedQuery,
                      !Task.isCancelled, !Self.isCancellation(error) else { return }
                activeArtistQuery = requestedQuery
                artistErrorMessage = error.localizedDescription
                artistOffersVPNHelp = VPNHelpPolicy.shouldOfferHelp(for: error)
            }
        }
    }

    func loadMoreArtists(operation: @escaping ArtistSearchOperation) async {
        let requestedQuery = normalizedQuery
        guard requestedQuery == activeArtistQuery,
              !isLoadingArtists, !isLoadingMoreArtists,
              let offset = artistNextOffset else { return }
        isLoadingMoreArtists = true
        let revision = artistSearchRevision
        artistErrorMessage = nil
        let task = Task {
            defer {
                if revision == artistSearchRevision {
                    isLoadingMoreArtists = false
                }
            }
            do {
                let page = try await operation(requestedQuery, offset, Self.artistPageSize)
                guard revision == artistSearchRevision, requestedQuery == normalizedQuery,
                      !Task.isCancelled else { return }
                let newArtists = Self.uniqueArtists(page, excluding: Set(artists.map(\.id)))
                artists.append(contentsOf: newArtists)
                artistNextOffset = Self.nextArtistOffset(after: offset, received: page.count, added: newArtists.count)
            } catch {
                guard revision == artistSearchRevision, requestedQuery == normalizedQuery,
                      !Task.isCancelled, !Self.isCancellation(error) else { return }
                artistErrorMessage = error.localizedDescription
                artistPaginationFailed = true
                artistOffersVPNHelp = VPNHelpPolicy.shouldOfferHelp(for: error)
            }
        }
        artistPaginationTask = task
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private static func nextArtistOffset(after offset: Int, received: Int, added: Int) -> Int? {
        guard received > 0, added > 0 else { return nil }
        let (next, overflow) = offset.addingReportingOverflow(min(received, artistPageSize))
        return overflow ? nil : next
    }

    private static func uniqueArtists(_ items: [VKArtist], excluding excludedIDs: Set<String> = []) -> [VKArtist] {
        var known = excludedIDs
        return items.filter { artist in
            !artist.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !artist.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && known.insert(artist.id).inserted
        }
    }

    private func beginAlbumSearch(
        delay: Duration,
        operation: @escaping AlbumSearchOperation
    ) {
        albumSearchTask?.cancel()
        albumSearchRevision += 1
        let revision = albumSearchRevision
        let requestedQuery = normalizedQuery
        albumErrorMessage = nil
        isLoadingMoreAlbums = false
        guard requestedQuery.count >= Self.minimumQueryLength else {
            albums = []
            albumNextOffset = nil
            activeAlbumQuery = ""
            isLoadingAlbums = false
            return
        }
        if requestedQuery != activeAlbumQuery {
            albums = []
            albumNextOffset = nil
        }
        isLoadingAlbums = true
        albumSearchTask = Task {
            defer {
                if revision == albumSearchRevision {
                    isLoadingAlbums = false
                }
            }
            do {
                try await Task.sleep(for: delay)
                let page = try await operation(requestedQuery, 0, 50)
                guard revision == albumSearchRevision,
                      !Task.isCancelled else { return }
                albums = Self.uniqueAlbums(page.items)
                albumNextOffset = page.nextOffset
                activeAlbumQuery = requestedQuery
                if !albums.isEmpty {
                    record(requestedQuery)
                }
                albumErrorMessage = nil
            } catch {
                guard revision == albumSearchRevision, !Self.isCancellation(error),
                      !Task.isCancelled else { return }
                activeAlbumQuery = requestedQuery
                albumErrorMessage = error.localizedDescription
                albumOffersVPNHelp = VPNHelpPolicy.shouldOfferHelp(for: error)
            }
        }
    }

    func loadMoreAlbums(operation: AlbumSearchOperation) async {
        let requestedQuery = normalizedQuery
        guard requestedQuery == activeAlbumQuery,
              !isLoadingAlbums,
              !isLoadingMoreAlbums,
              let offset = albumNextOffset else { return }
        isLoadingMoreAlbums = true
        let revision = albumSearchRevision
        albumErrorMessage = nil
        defer {
            if revision == albumSearchRevision {
                isLoadingMoreAlbums = false
            }
        }
        do {
            let page = try await operation(requestedQuery, offset, 50)
            guard revision == albumSearchRevision,
                  requestedQuery == activeAlbumQuery,
                  !Task.isCancelled else {
                return
            }
            let wasEmpty = albums.isEmpty
            albums.append(
                contentsOf: Self.uniqueAlbums(
                    page.items,
                    excluding: Set(albums.map(\.compositeID))
                )
            )
            albumNextOffset = page.nextOffset.flatMap { $0 > offset ? $0 : nil }
            if wasEmpty && !albums.isEmpty {
                record(requestedQuery)
            }
            albumErrorMessage = nil
        } catch {
            guard revision == albumSearchRevision,
                  !Task.isCancelled, !Self.isCancellation(error) else { return }
            albumErrorMessage = error.localizedDescription
            albumPaginationFailed = true
            albumOffersVPNHelp = VPNHelpPolicy.shouldOfferHelp(for: error)
        }
    }

    private func beginPlaylistSearch(
        delay: Duration,
        operation: @escaping PlaylistSearchOperation
    ) {
        playlistSearchTask?.cancel()
        playlistSearchRevision += 1
        let revision = playlistSearchRevision
        let requestedQuery = normalizedQuery
        playlistErrorMessage = nil
        isLoadingMorePlaylists = false
        guard requestedQuery.count >= Self.minimumQueryLength else {
            playlists = []
            playlistNextOffset = nil
            activePlaylistQuery = ""
            isLoadingPlaylists = false
            return
        }
        if requestedQuery != activePlaylistQuery {
            playlists = []
            playlistNextOffset = nil
        }
        isLoadingPlaylists = true
        playlistSearchTask = Task {
            defer {
                if revision == playlistSearchRevision {
                    isLoadingPlaylists = false
                }
            }
            do {
                try await Task.sleep(for: delay)
                let page = try await operation(requestedQuery, 0, 100)
                guard revision == playlistSearchRevision,
                      !Task.isCancelled else { return }
                playlists = Self.uniquePlaylists(page.items)
                playlistNextOffset = page.nextOffset
                activePlaylistQuery = requestedQuery
                if !playlists.isEmpty {
                    record(requestedQuery)
                }
                playlistErrorMessage = nil
            } catch {
                guard revision == playlistSearchRevision, !Self.isCancellation(error),
                      !Task.isCancelled else { return }
                activePlaylistQuery = requestedQuery
                playlistErrorMessage = error.localizedDescription
                playlistOffersVPNHelp = VPNHelpPolicy.shouldOfferHelp(for: error)
            }
        }
    }

    func loadMorePlaylists(operation: PlaylistSearchOperation) async {
        let requestedQuery = normalizedQuery
        guard requestedQuery == activePlaylistQuery,
              !isLoadingPlaylists,
              !isLoadingMorePlaylists,
              let offset = playlistNextOffset else { return }
        isLoadingMorePlaylists = true
        let revision = playlistSearchRevision
        playlistErrorMessage = nil
        defer {
            if revision == playlistSearchRevision {
                isLoadingMorePlaylists = false
            }
        }
        do {
            let page = try await operation(requestedQuery, offset, 100)
            guard revision == playlistSearchRevision,
                  requestedQuery == activePlaylistQuery,
                  !Task.isCancelled else {
                return
            }
            playlists.append(
                contentsOf: Self.uniquePlaylists(
                    page.items,
                    excluding: Set(playlists.map(Self.playlistIdentity))
                )
            )
            playlistNextOffset = page.nextOffset.flatMap { $0 > offset ? $0 : nil }
            playlistErrorMessage = nil
        } catch {
            guard revision == playlistSearchRevision,
                  !Task.isCancelled, !Self.isCancellation(error) else { return }
            playlistErrorMessage = error.localizedDescription
            playlistPaginationFailed = true
            playlistOffersVPNHelp = VPNHelpPolicy.shouldOfferHelp(for: error)
        }
    }

    /// A changed field invalidates every old query immediately, even when
    /// the selected scope is not Tracks. Scope changes for the same query
    /// intentionally keep the other categories' pages and their errors.
    private func invalidateSearchesForChangedQuery() {
        searchTask?.cancel()
        searchRevision += 1
        activeQuery = ""
        nextOffset = nil
        tracks = []
        isLoading = false
        isLoadingMore = false
        errorMessage = nil
        paginationErrorMessage = nil

        artistSearchTask?.cancel()
        artistPaginationTask?.cancel()
        artistSearchRevision += 1
        activeArtistQuery = ""
        artistNextOffset = nil
        artists = []
        isLoadingArtists = false
        isLoadingMoreArtists = false
        artistErrorMessage = nil

        albumSearchTask?.cancel()
        albumSearchRevision += 1
        activeAlbumQuery = ""
        albumNextOffset = nil
        albums = []
        isLoadingAlbums = false
        isLoadingMoreAlbums = false
        albumErrorMessage = nil

        playlistSearchTask?.cancel()
        playlistSearchRevision += 1
        activePlaylistQuery = ""
        playlistNextOffset = nil
        playlists = []
        isLoadingPlaylists = false
        isLoadingMorePlaylists = false
        playlistErrorMessage = nil
    }

    private func beginSearch(
        delay: Duration,
        operation: @escaping SearchOperation
    ) {
        searchTask?.cancel()
        searchRevision += 1
        let revision = searchRevision
        let requestedQuery = normalizedQuery

        isLoadingMore = false
        paginationErrorMessage = nil
        errorMessage = nil
        guard requestedQuery.count >= Self.minimumQueryLength else {
            tracks = []
            nextOffset = nil
            activeQuery = ""
            isLoading = false
            return
        }
        if requestedQuery != activeQuery {
            tracks = []
            nextOffset = nil
        }
        isLoading = true
        searchTask = Task {
            do {
                try await Task.sleep(for: delay)
                try Task.checkCancellation()
                await search(
                    requestedQuery,
                    revision: revision,
                    operation: operation
                )
            } catch is CancellationError {
                return
            } catch {
                return
            }
        }
    }

    private func search(
        _ requestedQuery: String,
        revision: Int,
        operation: SearchOperation
    ) async {
        guard revision == searchRevision else { return }
        defer {
            if revision == searchRevision {
                isLoading = false
            }
        }
        do {
            let page = try await operation(requestedQuery, 0, 100)
            guard revision == searchRevision, !Task.isCancelled else {
                return
            }
            tracks = Self.uniqueTracks(page.items)
            nextOffset = page.nextOffset
            activeQuery = requestedQuery
            if !tracks.isEmpty {
                record(requestedQuery)
            }
            errorMessage = nil
        } catch {
            guard revision == searchRevision, !Task.isCancelled else {
                return
            }
            if Self.isCancellation(error) {
                activeQuery = ""
                errorMessage = nil
                return
            }
            activeQuery = requestedQuery
            errorMessage = error.localizedDescription
            trackOffersVPNHelp = VPNHelpPolicy.shouldOfferHelp(for: error)
        }
    }

    func loadMore(
        operation: SearchOperation
    ) async {
        let requestedQuery = normalizedQuery
        guard requestedQuery == activeQuery,
              !isLoading,
              !isLoadingMore,
              let offset = nextOffset else {
            return
        }
        let revision = searchRevision
        isLoadingMore = true
        paginationErrorMessage = nil
        defer {
            if revision == searchRevision {
                isLoadingMore = false
            }
        }
        do {
            let page = try await operation(requestedQuery, offset, 100)
            guard revision == searchRevision, !Task.isCancelled else {
                return
            }
            tracks.append(
                contentsOf: Self.uniqueTracks(
                    page.items,
                    excluding: Set(tracks.map(\.id))
                )
            )
            nextOffset = page.nextOffset.flatMap { $0 > offset ? $0 : nil }
        } catch {
            guard revision == searchRevision,
                  !Task.isCancelled,
                  !Self.isCancellation(error) else {
                return
            }
            paginationErrorMessage = error.localizedDescription
            paginationOffersVPNHelp = VPNHelpPolicy.shouldOfferHelp(for: error)
        }
    }

    func useRecent(_ value: String) {
        query = value
    }

    func removeRecent(_ value: String) {
        recentQueries.removeAll {
            $0.localizedCaseInsensitiveCompare(value) == .orderedSame
        }
        persistHistory()
    }

    func clearRecent() {
        recentQueries = []
        defaults.removeObject(forKey: historyKey)
    }

    func add(
        _ track: Track,
        operation: AddOperation
    ) async -> Track? {
        do {
            let added = try await operation(track)
            MusicLibraryEvents.postAdded(added)
            actionErrorMessage = nil
            return added
        } catch is CancellationError {
            return nil
        } catch {
            actionErrorMessage = error.localizedDescription
            return nil
        }
    }

    static func normalizedHistory(_ values: [String]) -> [String] {
        var result: [String] = []
        for value in values {
            let cleaned = value.trimmingCharacters(
                in: .whitespacesAndNewlines
            )
            guard cleaned.count >= minimumQueryLength,
                  !result.contains(where: {
                      $0.localizedCaseInsensitiveCompare(cleaned)
                          == .orderedSame
                  }) else {
                continue
            }
            result.append(cleaned)
            if result.count == 10 {
                break
            }
        }
        return result
    }

    private func record(_ value: String) {
        recentQueries.removeAll {
            $0.localizedCaseInsensitiveCompare(value) == .orderedSame
        }
        recentQueries.insert(value, at: 0)
        recentQueries = Array(recentQueries.prefix(10))
        persistHistory()
    }

    private func persistHistory() {
        defaults.set(recentQueries, forKey: historyKey)
    }

    private static func uniqueTracks(
        _ tracks: [Track],
        excluding excludedIDs: Set<String> = []
    ) -> [Track] {
        var known = excludedIDs
        return tracks.filter { known.insert($0.id).inserted }
    }

    private static func uniqueAlbums(
        _ albums: [Album],
        excluding excludedIDs: Set<String> = []
    ) -> [Album] {
        var known = excludedIDs
        return albums.filter { known.insert($0.compositeID).inserted }
    }

    private static func uniquePlaylists(
        _ playlists: [Playlist],
        excluding excludedIDs: Set<String> = []
    ) -> [Playlist] {
        var known = excludedIDs
        return playlists.filter {
            known.insert(playlistIdentity($0)).inserted
        }
    }

    private static func playlistIdentity(_ playlist: Playlist) -> String {
        playlist.libraryIdentity
    }

    private static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError {
            return true
        }
        if let urlError = error as? URLError,
           urlError.code == .cancelled {
            return true
        }
        let nsError = error as NSError
        return nsError.domain == NSURLErrorDomain
            && nsError.code == NSURLErrorCancelled
    }
}
