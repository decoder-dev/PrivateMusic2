import Foundation

/// A display-only order. The underlying server-page order is never mutated,
/// so switching back to "Library order" can resume normal VK pagination.
enum LibraryTrackSortOrder: String, CaseIterable {
    case library
    case title
    case artist
    case shortest
    case longest

    var localizationKey: String { "library.track_sort.\(rawValue)" }

    fileprivate func comparison(_ lhs: Track, _ rhs: Track) -> ComparisonResult {
        switch self {
        case .library:
            return .orderedSame
        case .title:
            return lhs.title.localizedStandardCompare(rhs.title)
        case .artist:
            return lhs.artist.localizedStandardCompare(rhs.artist)
        case .shortest, .longest:
            // Missing/malformed durations are unknown, not zero-length songs.
            // Keep them after real durations in either direction.
            let left = lhs.duration.isFinite && lhs.duration > 0
            let right = rhs.duration.isFinite && rhs.duration > 0
            if left != right { return left ? .orderedAscending : .orderedDescending }
            guard left, lhs.duration != rhs.duration else { return .orderedSame }
            let ascending = lhs.duration < rhs.duration
            return (self == .shortest ? ascending : !ascending)
                ? .orderedAscending : .orderedDescending
        }
    }
}

struct LibraryTrackDisplayPolicy: Equatable {
    let query: String
    let sortOrder: LibraryTrackSortOrder
    let downloadedOnly: Bool

    init(
        query: String = "",
        sortOrder: LibraryTrackSortOrder = .library,
        downloadedOnly: Bool = false
    ) {
        self.query = LibrarySearchPolicy.normalized(query)
        self.sortOrder = sortOrder
        self.downloadedOnly = downloadedOnly
    }

    var isFiltered: Bool { !query.isEmpty || downloadedOnly }

    /// The last visible row need not be the last loaded server row, and a
    /// sort has to consider tracks from later pages.
    var requiresAllPages: Bool { isFiltered || sortOrder != .library }

    /// Appending raw VK pages (or recommendations) to this snapshot would
    /// violate the selected ordering or filters, even after all pages loaded.
    var allowsContinuation: Bool { !requiresAllPages }

    func visibleTracks(in tracks: [Track], availableOfflineIDs: Set<String> = []) -> [Track] {
        let matches: [Track]
        if isFiltered {
            matches = tracks.filter { track in
                (!downloadedOnly || availableOfflineIDs.contains(track.id))
                    && (query.isEmpty || track.title.localizedCaseInsensitiveContains(query)
                        || track.artist.localizedCaseInsensitiveContains(query))
            }
        } else {
            matches = tracks
        }
        guard sortOrder != .library else { return matches }
        return matches.enumerated().sorted { lhs, rhs in
            let result = sortOrder.comparison(lhs.element, rhs.element)
            // Preserve source order for equivalent values in both directions.
            if result == .orderedSame { return lhs.offset < rhs.offset }
            return result == .orderedAscending
        }.map(\.element)
    }
}

struct LibraryTrackDisplayRequest: Equatable {
    let policy: LibraryTrackDisplayPolicy
    let revision: Int
}
