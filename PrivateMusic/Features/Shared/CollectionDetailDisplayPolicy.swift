/// A display-only order, preserving the album/playlist's server order in its
/// pager. Search remains diacritic-aware and includes album metadata.
struct CollectionDetailDisplayPolicy: Equatable {
    let query: String
    let sortOrder: LibraryTrackSortOrder

    init(query: String, sortOrder: LibraryTrackSortOrder) {
        self.query = CollectionDetailSearchPolicy.normalized(query)
        self.sortOrder = sortOrder
    }

    var requiresAllPages: Bool { !query.isEmpty || sortOrder != .library }
    var allowsContinuation: Bool { !requiresAllPages }

    func visibleTracks(in tracks: [Track]) -> [Track] {
        let matches = CollectionDetailSearchPolicy.matching(tracks, query: query)
        return LibraryTrackDisplayPolicy(sortOrder: sortOrder).visibleTracks(in: matches)
    }

    var sortTitle: String {
        L10n.text(sortOrder == .library ? "collection.sort.original" : sortOrder.localizationKey)
    }
}
