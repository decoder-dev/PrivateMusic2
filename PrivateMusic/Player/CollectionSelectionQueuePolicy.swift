struct CollectionNextPlan {
    let queue: [Track]
    let promoted: [Track]
}

/// Explicit batch edits preserve the historical/current prefix. An item
/// already upcoming is moved, not duplicated. Only new IDs consume capacity.
enum CollectionSelectionQueuePolicy {
    static func planNext(
        queue: [Track],
        currentIndex: Int?,
        selected: [Track],
        upcomingLimit: Int
    ) -> CollectionNextPlan {
        guard let currentIndex, queue.indices.contains(currentIndex) else {
            return CollectionNextPlan(queue: queue, promoted: [])
        }
        let head = Array(queue.prefix(currentIndex + 1))
        let upcoming = Array(queue.dropFirst(currentIndex + 1))
        let played = Set(head.map(\.id))
        var byID: [String: Track] = [:]
        for track in upcoming where byID[track.id] == nil {
            byID[track.id] = track
        }
        var available = max(max(upcomingLimit, 0) - upcoming.count, 0)
        var promoted: [Track] = []
        var chosen = Set<String>()
        for candidate in selected where !played.contains(candidate.id) {
            guard !chosen.contains(candidate.id) else { continue }
            if let existing = byID[candidate.id] {
                // Keep the queue's current metadata for an already queued ID.
                promoted.append(existing)
            } else {
                guard available > 0 else { continue }
                promoted.append(candidate)
                available -= 1
            }
            chosen.insert(candidate.id)
        }
        return CollectionNextPlan(
            queue: head + promoted + upcoming.filter { !chosen.contains($0.id) },
            promoted: promoted
        )
    }

    /// Retain the unshuffled order of unrelated tracks while preserving the
    /// user's explicit play-next block when shuffle is later disabled.
    static func restoringSourceOrder(
        liveQueue: [Track],
        sourceOrder: [Track],
        currentID: String,
        promoted: [Track]
    ) -> [Track] {
        let chosen = Set(promoted.map(\.id))
        var restored = PlaybackShuffleOrder.restored(queue: liveQueue, sourceOrder: sourceOrder)
            .filter { !chosen.contains($0.id) }
        guard let current = restored.firstIndex(where: { $0.id == currentID }) else {
            return liveQueue
        }
        restored.insert(contentsOf: promoted, at: current + 1)
        return restored
    }
}
