/// Selection is local UI state. The order of taps never reorders the
/// collection, and only tracks in the currently displayed results can be sent.
struct CollectionDetailSelection {
    private(set) var ids: Set<String>?
    private var accountRevision: Int?
    var isActive: Bool { ids != nil }

    mutating func begin(accountRevision: Int) {
        ids = []
        self.accountRevision = accountRevision
    }

    mutating func clear() {
        ids = nil
        accountRevision = nil
    }

    func belongsToAccount(revision: Int) -> Bool {
        isActive && accountRevision == revision
    }

    func contains(_ track: Track) -> Bool {
        ids?.contains(track.id) == true
    }

    mutating func toggle(_ track: Track) {
        guard var current = ids else { return }
        if current.contains(track.id) {
            current.remove(track.id)
        } else {
            current.insert(track.id)
        }
        ids = current
    }

    func allVisibleSelected(in tracks: [Track]) -> Bool {
        let visible = Set(tracks.map(\.id))
        guard let ids, !visible.isEmpty else { return false }
        return visible.isSubset(of: ids)
    }

    mutating func toggleVisible(in tracks: [Track]) {
        guard var current = ids else { return }
        let visible = Set(tracks.map(\.id))
        if allVisibleSelected(in: tracks) {
            current.subtract(visible)
        } else {
            current.formUnion(visible)
        }
        ids = current
    }

    func selectedTracks(in displayed: [Track]) -> [Track] {
        guard let ids else { return [] }
        var seen = Set<String>()
        return displayed.filter {
            ids.contains($0.id) && seen.insert($0.id).inserted
        }
    }
}
