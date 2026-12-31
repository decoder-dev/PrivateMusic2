import Foundation

/// Position and aggregate metadata for tracks already loaded in the queue.
/// The upcoming duration excludes the current/earlier tracks and deliberately
/// does not predict tracks which automatic continuation may append later.
struct QueueOverview: Equatable {
    let loadedCount: Int
    let currentPosition: Int?
    let earlierCount: Int
    let upcomingCount: Int
    let upcomingDuration: TimeInterval?
}

/// Splits the playback queue into the earlier, current and upcoming tracks.
enum QueuePresentationPolicy {
    static func upcomingOffsets(
        queueCount: Int,
        currentIndex: Int?
    ) -> [Int] {
        guard queueCount > 0 else { return [] }
        let start = validIndex(currentIndex, queueCount: queueCount).map { $0 + 1 } ?? 0
        return Array(start..<queueCount)
    }

    static func earlierOffsets(queueCount: Int, currentIndex: Int?) -> [Int] {
        guard let index = validIndex(currentIndex, queueCount: queueCount) else { return [] }
        return Array(0..<index)
    }

    static func overview(durations: [TimeInterval], currentIndex: Int?) -> QueueOverview {
        let index = validIndex(currentIndex, queueCount: durations.count)
        let start = index.map { $0 + 1 } ?? 0
        let upcoming = durations[start...]
        return QueueOverview(
            loadedCount: durations.count,
            currentPosition: index.map { $0 + 1 },
            earlierCount: index ?? 0,
            upcomingCount: upcoming.count,
            upcomingDuration: totalDuration(upcoming)
        )
    }

    private static func validIndex(_ index: Int?, queueCount: Int) -> Int? {
        guard let index, index >= 0, index < queueCount else { return nil }
        return index
    }

    private static func totalDuration(_ durations: ArraySlice<TimeInterval>) -> TimeInterval? {
        var total: TimeInterval = 0
        for duration in durations {
            // Zero, negative and non-finite media durations mean unknown. Avoid
            // presenting a partial sum as the definitive remaining play time.
            guard duration > 0, duration.isFinite else { return nil }
            total += duration
            guard total.isFinite, total < Double(Int.max) else { return nil }
        }
        return total
    }
}
