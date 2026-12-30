import Foundation

/// Serializes all offline audio downloads (single tracks, playlist batches and
/// automatic caching) through one queue with a shared concurrency limit.
///
/// A request for an ID that is already running or waiting awaits the same
/// operation, so overlapping sources never download the same track twice.
@MainActor
final class DownloadCoordinator {
    static let shared = DownloadCoordinator()
    static let maximumConcurrentDownloads = 3

    private typealias Subscriber = CheckedContinuation<Void, Error>
    private typealias Operation = @MainActor () async throws -> Void

    private struct RunningEntry {
        let task: Task<Void, Never>
        var subscribers: [UUID: Subscriber]
        var acceptsSubscribers = true
    }

    private struct WaitingEntry {
        let id: String
        let operation: Operation
        var subscribers: [UUID: Subscriber]
    }

    private var running: [String: RunningEntry] = [:]
    private var waiters: [WaitingEntry] = []
    private var queueIsBlocked = false

    var isBusy: Bool {
        !running.isEmpty || !waiters.isEmpty
    }

    func download(
        id: String,
        operation: @escaping @MainActor () async throws -> Void
    ) async throws {
        let token = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (subscriber: Subscriber) in
                guard !Task.isCancelled, !queueIsBlocked else {
                    subscriber.resume(throwing: CancellationError())
                    return
                }
                enqueue(id: id, token: token, subscriber: subscriber, operation: operation)
            }
        } onCancel: { [weak self] in
            Task { @MainActor in
                self?.cancelSubscriber(id: id, token: token)
            }
        }
        try Task.checkCancellation()
    }

    /// Blocks new work, cancels every running download and wakes every waiter.
    /// Running entries stay visible until their tasks actually finish, so
    /// waitUntilIdle() still observes work which is cleaning up after cancel.
    func cancelAll() {
        queueIsBlocked = true
        for id in Array(running.keys) {
            running[id]?.acceptsSubscribers = false
            running[id]?.task.cancel()
        }
        for waiter in waiters {
            for subscriber in waiter.subscribers.values {
                subscriber.resume(throwing: CancellationError())
            }
        }
        waiters.removeAll()
    }

    func unblockQueue() {
        queueIsBlocked = false
        startWaitingDownloads()
    }

    /// Waits until every running download has finished. Used by delete-all
    /// before removing files, so cancelled work cannot resurrect a download.
    func waitUntilIdle() async {
        while let entry = running.first {
            await entry.value.task.value
        }
    }

    private func enqueue(
        id: String,
        token: UUID,
        subscriber: Subscriber,
        operation: @escaping Operation
    ) {
        if running[id]?.acceptsSubscribers == true {
            running[id]?.subscribers[token] = subscriber
        } else if let index = waiters.firstIndex(where: { $0.id == id }) {
            waiters[index].subscribers[token] = subscriber
        } else {
            waiters.append(WaitingEntry(
                id: id, operation: operation, subscribers: [token: subscriber]
            ))
        }
        startWaitingDownloads()
    }

    private func startWaitingDownloads() {
        guard !queueIsBlocked else { return }
        while running.count < Self.maximumConcurrentDownloads,
              let index = waiters.firstIndex(where: { running[$0.id] == nil }) {
            let entry = waiters.remove(at: index)
            let task = Task { @MainActor [weak self] in
                let result: Result<Void, Error>
                do {
                    try Task.checkCancellation()
                    try await entry.operation()
                    try Task.checkCancellation()
                    result = .success(())
                } catch {
                    result = .failure(error)
                }
                self?.finish(id: entry.id, result: result)
            }
            // Install the entry on the main actor before any subscriber
            // can be resumed. Slots belong to operations, not to callers
            // that might be cancelled or scheduled out of order.
            running[entry.id] = RunningEntry(
                task: task, subscribers: entry.subscribers
            )
        }
    }

    private func cancelSubscriber(id: String, token: UUID) {
        if var entry = running[id], let subscriber = entry.subscribers[token] {
            if entry.subscribers.count == 1 {
                // Keep the last subscriber until the cancellation has
                // drained. New requests wait for a fresh operation instead
                // of joining this cancelled task.
                entry.acceptsSubscribers = false
                entry.task.cancel()
            } else {
                entry.subscribers.removeValue(forKey: token)
                subscriber.resume(throwing: CancellationError())
            }
            running[id] = entry
            return
        }

        guard let index = waiters.firstIndex(where: { $0.id == id }),
              let subscriber = waiters[index].subscribers.removeValue(forKey: token)
        else { return }
        if waiters[index].subscribers.isEmpty {
            waiters.remove(at: index)
        }
        subscriber.resume(throwing: CancellationError())
    }

    private func finish(id: String, result: Result<Void, Error>) {
        guard let entry = running.removeValue(forKey: id) else { return }
        let finalResult: Result<Void, Error> = entry.acceptsSubscribers
            ? result : .failure(CancellationError())
        for subscriber in entry.subscribers.values {
            subscriber.resume(with: finalResult)
        }
        startWaitingDownloads()
    }
}
