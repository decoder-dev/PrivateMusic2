import Foundation

/// A timed stop is based on the existing deadline, not a rounded countdown.
/// Keep user-entered durations bounded before multiplying or converting them.
enum SleepTimerDeadlinePolicy {
    static let maximumMinutes = 480
    static let maximumSeconds = TimeInterval(maximumMinutes * 60)

    static func deadline(afterMinutes minutes: Int, now: Date) -> Date {
        let bounded = min(max(minutes, 1), maximumMinutes)
        return now.addingTimeInterval(TimeInterval(bounded * 60))
    }

    static func extendedDeadline(current: Date?, now: Date, addingMinutes minutes: Int) -> Date? {
        guard let current, minutes > 0 else { return nil }
        let remaining = current.timeIntervalSince(now)
        guard remaining.isFinite, remaining > 0, remaining < maximumSeconds else { return nil }
        let added = TimeInterval(min(minutes, maximumMinutes) * 60)
        return now.addingTimeInterval(min(maximumSeconds, remaining + added))
    }

    static func displayMinutes(seconds: TimeInterval) -> Int {
        guard seconds.isFinite, seconds > 0 else { return 1 }
        return max(1, Int(ceil(min(seconds, maximumSeconds) / 60)))
    }
}
