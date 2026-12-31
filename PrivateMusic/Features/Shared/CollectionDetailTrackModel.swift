import Foundation
import Observation

/// Shared finite-collection search: a query only filters metadata already
/// authorized for this collection. The pager walks all remaining server pages.
enum CollectionDetailSearchPolicy {
    static func normalized(_ query: String) -> String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func matching(_ tracks: [Track], query: String) -> [Track] {
        let term = normalized(query)
        guard !term.isEmpty else { return tracks }
        return tracks.filter {
            $0.title.localizedStandardContains(term)
                || $0.artist.localizedStandardContains(term)
                || ($0.albumTitle?.localizedStandardContains(term) ?? false)
        }
    }

    static func allowsContinuation(query: String) -> Bool {
        normalized(query).isEmpty
    }
}

struct CollectionDetailSearchRequest: Equatable {
    let display: CollectionDetailDisplayPolicy
    let revision: Int
    let retry: Int
}

@MainActor
@Observable
final class CollectionDetailTrackModel {
    private(set) var tracks: [Track] = []
    private(set) var isLoading = false
    private(set) var isLoadingMore = false
    private(set) var hasLoaded = false
    private(set) var errorMessage: String?
    private(set) var paginationErrorMessage: String?
    private(set) var revision = 0
    private var nextOffset: Int?
    private var removedIDs = Set<String>()
    private var activeSearchID: UUID?

    var hasMorePages: Bool { nextOffset != nil }
    var isScanningForSearch: Bool { activeSearchID != nil }

    init(loadedTracks: [Track]? = nil) {
        appendUnique(loadedTracks ?? [])
        hasLoaded = loadedTracks != nil
    }

    func load(
        force: Bool = false,
        operation: () async throws -> MusicPage<Track>
    ) async {
        guard !isLoading,
              force || (!isLoadingMore && tracks.isEmpty && !hasMorePages) else { return }
        // A refresh supersedes a pending page. Its response must not be
        // appended to the replacement collection.
        revision += 1
        let generation = revision
        isLoading = true
        isLoadingMore = false
        errorMessage = nil
        paginationErrorMessage = nil
        defer {
            if generation == revision { isLoading = false }
        }
        do {
            let page = try await operation()
            try Task.checkCancellation()
            guard generation == revision else { return }
            tracks = []
            removedIDs.removeAll()
            appendUnique(page.items)
            nextOffset = page.nextOffset
            if let offset = nextOffset, offset <= 0 {
                nextOffset = 0
                paginationErrorMessage = L10n.text("collection.search.invalid_page")
            }
            hasLoaded = true
        } catch is CancellationError {
            return
        } catch {
            guard generation == revision, !Task.isCancelled else { return }
            errorMessage = error.localizedDescription
            hasLoaded = true
        }
    }

    @discardableResult
    func loadMore(operation: (Int) async throws -> MusicPage<Track>) async -> Bool {
        guard !isLoading, !isLoadingMore, errorMessage == nil,
              let offset = nextOffset else { return false }
        let generation = revision
        isLoadingMore = true
        paginationErrorMessage = nil
        defer {
            if generation == revision { isLoadingMore = false }
        }
        do {
            let page = try await operation(offset)
            try Task.checkCancellation()
            guard generation == revision else { return false }
            appendUnique(page.items)
            // Preserve usable results, but do not claim the whole collection
            // was searched or loop forever on a non-advancing server cursor.
            if let next = page.nextOffset, next <= offset {
                paginationErrorMessage = L10n.text("collection.search.invalid_page")
                return false
            }
            nextOffset = page.nextOffset
            return true
        } catch is CancellationError {
            return false
        } catch {
            guard generation == revision, !Task.isCancelled else { return false }
            paginationErrorMessage = error.localizedDescription
            return false
        }
    }

    /// Filtered rows cannot trigger pagination by their position. Walk the
    /// collection independently, retaining matches and a retryable cursor.
    /// The view owns this structured task, so clearing/changing the query or
    /// leaving the screen cancels it; a late response is rejected above.
    func loadAllForSearch(operation: (Int) async throws -> MusicPage<Track>) async {
        let searchID = UUID()
        activeSearchID = searchID
        defer {
            if activeSearchID == searchID { activeSearchID = nil }
        }
        let generation = revision
        while !Task.isCancelled, generation == revision, activeSearchID == searchID {
            if isLoading || isLoadingMore {
                do { try await Task.sleep(for: .milliseconds(50)) }
                catch { return }
                continue
            }
            guard errorMessage == nil, hasMorePages else { return }
            guard await loadMore(operation: operation) else { return }
        }
    }

    @discardableResult
    func remove(_ track: Track, operation: () async throws -> Void) async -> Bool {
        do {
            try await operation()
            try Task.checkCancellation()
            // Removing a track shifts the server's positional offsets.
            // Rewalk rather than risk skipping or duplicating a boundary.
            let requiresRewalk = hasMorePages || isLoading || isLoadingMore
            revision += 1
            isLoading = false
            isLoadingMore = false
            removedIDs.insert(track.id)
            tracks.removeAll { $0.id == track.id }
            if requiresRewalk { nextOffset = 0 }
            errorMessage = nil
            paginationErrorMessage = nil
            return true
        } catch is CancellationError {
            return false
        } catch {
            guard !Task.isCancelled else { return false }
            errorMessage = error.localizedDescription
            return false
        }
    }

    private func appendUnique(_ additions: [Track]) {
        var known = Set(tracks.map(\.id))
        tracks.append(contentsOf: additions.filter {
            !removedIDs.contains($0.id) && known.insert($0.id).inserted
        })
    }
}
