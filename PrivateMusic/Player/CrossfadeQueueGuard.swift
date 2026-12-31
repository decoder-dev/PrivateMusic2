/// A prepared crossfade belongs to one upcoming queue position and identity.
/// If a queue/policy edit invalidates it, never commit the old incoming item.
enum CrossfadeQueueGuard {
    static func targetMatches(capturedIndex: Int, capturedID: String,
                              currentIndex: Int?, currentID: String?) -> Bool {
        capturedIndex == currentIndex && capturedID == currentID
    }

    static func pendingCompletionOnSoftPause(currentID: String?, previousPendingID: String?,
                                             outgoingEnded: Bool, playbackIntended: Bool) -> String? {
        guard playbackIntended, let currentID,
              outgoingEnded || previousPendingID == currentID else { return nil }
        return currentID
    }

    static func shouldAdvanceAfterCancellation(outgoingEnded: Bool, isPlaying: Bool,
                                               playbackIntended: Bool, isInterrupted: Bool) -> Bool {
        outgoingEnded && isPlaying && playbackIntended && !isInterrupted
    }
}
