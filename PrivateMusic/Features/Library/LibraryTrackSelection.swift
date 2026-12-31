/// A scope change invalidates the selection rather than leaving invisible
/// tracks or a previous account's metadata queued for a later action.
struct LibraryTrackSelectionContext: Equatable {
    let accountRevision: Int
    let section: String
    let display: LibraryTrackDisplayPolicy
    let sharingSession: Bool
}

struct LibraryTrackSelection {
    private(set) var context: LibraryTrackSelectionContext?
    private(set) var selectedIDs: Set<String> = []

    func isActive(in context: LibraryTrackSelectionContext) -> Bool {
        self.context == context
    }

    mutating func begin(in context: LibraryTrackSelectionContext) {
        self.context = context
        selectedIDs.removeAll()
    }

    mutating func end() {
        context = nil
        selectedIDs.removeAll()
    }

    mutating func dismissIfChanged(to context: LibraryTrackSelectionContext) {
        if self.context != context { end() }
    }

    mutating func toggle(
        _ id: String,
        visible: [Track],
        in context: LibraryTrackSelectionContext
    ) {
        guard isActive(in: context), visible.contains(where: { $0.id == id }) else { return }
        if selectedIDs.remove(id) == nil { selectedIDs.insert(id) }
    }

    /// Select only the tracks present in the current snapshot. Another page
    /// arriving later must not silently expand the user's explicit selection.
    mutating func selectAll(visible: [Track], in context: LibraryTrackSelectionContext) {
        guard isActive(in: context) else { return }
        selectedIDs = Set(visible.map(\.id))
    }

    mutating func clear(in context: LibraryTrackSelectionContext) {
        guard isActive(in: context) else { return }
        selectedIDs.removeAll()
    }

    /// Refreshes (or removing a download) can make a selected row disappear.
    /// Drop it so it cannot be selected again implicitly if it later returns.
    mutating func retainVisible(_ visibleIDs: [String], in context: LibraryTrackSelectionContext) {
        guard isActive(in: context) else { return }
        selectedIDs.formIntersection(visibleIDs)
    }

    /// Never queue stale metadata or tap order. Re-read the current visible
    /// tracks at the action, in the order they are presented to the listener.
    func selectedTracks(visible: [Track], in context: LibraryTrackSelectionContext) -> [Track] {
        guard isActive(in: context) else { return [] }
        var seen = Set<String>()
        return visible.filter { selectedIDs.contains($0.id) && seen.insert($0.id).inserted }
    }
}
