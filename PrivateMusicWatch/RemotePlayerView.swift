import Foundation
import SwiftUI

struct RemotePlayerView: View {
    @Environment(WatchRemoteViewModel.self) private var remote
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var crownElapsed: Double = 0
    @State private var isScrubbing = false
    @State private var seekTask: Task<Void, Never>?

    var body: some View {
        Group {
            if remote.state.trackID == nil {
                emptyState
            } else {
                player
            }
        }
        .containerBackground(.black.gradient, for: .navigation)
        .onChange(of: remote.state.trackID) { _, _ in
            cancelSeek()
        }
        .onChange(of: remote.isReachable) { _, reachable in
            if !reachable { cancelSeek() }
        }
        .onChange(of: remote.state.duration) { _, _ in
            if !canSeek { cancelSeek() }
        }
        .onDisappear(perform: cancelSeek)
    }

    private var player: some View {
        ScrollView {
            VStack(spacing: 8) {
                artwork

                Text(remote.state.title)
                    .font(.headline)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                    .multilineTextAlignment(.center)

                Text(remote.state.artist)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                    .multilineTextAlignment(.center)

                // Cached metadata remains visible when the phone is away.
                // Make that limitation visible before the disabled controls.
                connectionStatus

                TimelineView(.periodic(from: .now, by: 1)) { timeline in
                    progress(at: timeline.date)
                }

                controls
                queueList
            }
            .padding(.horizontal, 6)
        }
    }

    private var artwork: some View {
        AsyncImage(url: remote.state.artworkURL) { phase in
            switch phase {
            case let .success(image):
                image
                    .resizable()
                    .scaledToFill()
            default:
                Image(systemName: "music.note")
                    .font(.system(size: 34, weight: .semibold))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(.white.opacity(0.1))
            }
        }
        .frame(width: 88, height: 88)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private var connectionStatus: some View {
        if !remote.isReachable {
            VStack(spacing: 3) {
                Label(WatchL10n.text("iphone_unavailable"), systemImage: "iphone.slash")
                    .font(.caption2.weight(.semibold))
                Text(WatchL10n.text("showing_last_known_track"))
                    .font(.caption2)
            }
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .combine)
        } else if remote.commandFailed {
            Label(
                WatchL10n.text("command_failed"),
                systemImage: "exclamationmark.circle"
            )
            .font(.caption2)
            .foregroundStyle(.orange)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var canSeek: Bool {
        WatchProgressPresentation.seekTarget(
            0, expectedTrackID: remote.state.trackID, state: remote.state, reachable: remote.isReachable
        ) != nil
    }

    private func displayedElapsed(at date: Date) -> Double {
        if isScrubbing { return crownElapsed }
        // Extrapolate only while connected. The cached snapshot isn't
        // evidence that audio is still advancing on an unavailable phone.
        return WatchProgressPresentation.elapsed(
            state: remote.state, reachable: remote.isReachable, at: date
        )
    }

    private var crownBinding: Binding<Double> {
        let trackID = remote.state.trackID
        return Binding(
            get: { clampedElapsed(displayedElapsed(at: .now)) },
            set: { seconds in
                guard remote.state.trackID == trackID else { return }
                scheduleSeek(seconds)
            }
        )
    }

    private func clampedElapsed(_ elapsed: Double) -> Double {
        WatchProgressPresentation.clamped(elapsed, duration: remote.state.duration)
    }

    private func progress(at date: Date) -> some View {
        let duration = remote.state.duration
        let elapsed = clampedElapsed(displayedElapsed(at: date))
        return VStack(spacing: 3) {
            if duration.isFinite, duration > 0 {
                if canSeek {
                    progressBar(elapsed, duration: duration)
                        .focusable()
                        .digitalCrownRotation(
                            crownBinding,
                            from: 0,
                            through: duration,
                            by: 1,
                            sensitivity: .medium,
                            isContinuous: false,
                            isHapticFeedbackEnabled: true
                        )
                        .accessibilityAdjustableAction { direction in
                            switch direction {
                            case .increment: scheduleSeek(elapsed + 5)
                            case .decrement: scheduleSeek(elapsed - 5)
                            @unknown default: break
                            }
                        }
                } else {
                    progressBar(elapsed, duration: duration)
                }
                HStack {
                    Text(format(elapsed))
                    Spacer(minLength: 4)
                    Text("-\(format(max(0, duration - elapsed)))")
                }
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            } else if remote.state.isBuffering, remote.isReachable {
                ProgressView()
                    .accessibilityLabel(WatchL10n.text("loading"))
            } else {
                Text(WatchL10n.text("duration_unavailable"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 4)
    }

    private func progressBar(_ elapsed: Double, duration: Double) -> some View {
        ProgressView(value: elapsed, total: duration)
            .tint(.white)
            .accessibilityLabel(WatchL10n.text("playback_progress"))
            .accessibilityValue("\(format(elapsed)) / \(format(duration))")
    }

    private func scheduleSeek(_ seconds: TimeInterval) {
        guard let trackID = remote.state.trackID,
              let target = WatchProgressPresentation.seekTarget(
                  seconds, expectedTrackID: trackID, state: remote.state, reachable: remote.isReachable
              ) else { return }
        // The binding reads the live position; only actual Crown/VoiceOver
        // adjustments enter this path, never a programmatic snapshot update.
        isScrubbing = true
        crownElapsed = target
        seekTask?.cancel()
        seekTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(280))
            guard !Task.isCancelled else { return }
            defer {
                isScrubbing = false
                seekTask = nil
            }
            guard let acceptedTarget = WatchProgressPresentation.seekTarget(
                target, expectedTrackID: trackID, state: remote.state, reachable: remote.isReachable
            ) else { return }
            // Bind to the original track, not whatever became current
            // during the debounce; the phone also validates this ID.
            remote.send(.seek, trackID: trackID, seekTime: acceptedTarget)
        }
    }

    private func cancelSeek() {
        seekTask?.cancel()
        seekTask = nil
        isScrubbing = false
    }

    private var controls: some View {
        VStack(spacing: 10) {
            if remote.state.isMixQueue {
                Text(WatchL10n.text("mix_queue"))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 4)
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 2) {
                    previousButton
                    playPauseButton
                    nextButton
                }
                .fixedSize(horizontal: true, vertical: false)

                VStack(spacing: 4) {
                    playPauseButton
                    HStack(spacing: 4) {
                        previousButton
                        nextButton
                    }
                }
            }
            .font(.title3)
            .padding(.vertical, 4)

            Button {
                remote.send(
                    remote.state.isLiked ? .unlikeCurrent : .likeCurrent
                )
            } label: {
                Label(
                    WatchL10n.text(
                        remote.state.isLiked ? "unlike_track" : "like_track"
                    ),
                    systemImage: remote.state.isLiked
                        ? "heart.fill"
                        : "heart"
                )
                .font(.caption.weight(.semibold))
            }
            .buttonStyle(.bordered)
            .tint(remote.state.isLiked ? .pink : .white)
        }
        // Buffering must not lock the transport: a stalled track is exactly
        // when pause and skip are needed.
        .disabled(!remote.isReachable)
        .opacity(remote.isReachable ? 1 : 0.45)
    }

    private var previousButton: some View {
        Button {
            remote.send(.previous)
        } label: {
            Image(systemName: "backward.fill")
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(WatchL10n.text("previous_track"))
    }

    private var playPauseButton: some View {
        Button {
            remote.send(.togglePlayPause)
        } label: {
            ZStack {
                Image(systemName: remote.state.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                    .font(.system(size: 42))
                if remote.state.isBuffering && remote.isReachable {
                    ProgressView()
                        .controlSize(.mini)
                        .accessibilityHidden(true)
                }
            }
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(WatchL10n.text(remote.state.isPlaying ? "pause" : "play"))
        .accessibilityValue(
            remote.state.isBuffering && remote.isReachable ? WatchL10n.text("loading") : ""
        )
    }

    private var nextButton: some View {
        Button {
            remote.send(.next)
        } label: {
            Image(systemName: "forward.fill")
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(WatchL10n.text("next_track"))
    }

    private var queueList: some View {
        let items = remote.state.queue
        return Group {
            if !items.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text(WatchL10n.text("queue"))
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)

                    ForEach(
                        Array(items.enumerated()),
                        id: \.offset
                    ) { index, item in
                        let isCurrent = index == remote.state.currentQueueIndex
                        Button {
                            remote.send(
                                .playQueueItem,
                                trackID: item.trackID
                            )
                        } label: {
                            VStack(alignment: .leading, spacing: 1) {
                                if isCurrent {
                                    Text(WatchL10n.text("now_playing_row"))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Text(item.title)
                                    .font(
                                        .caption.weight(
                                            isCurrent ? .semibold : .regular
                                        )
                                    )
                                    .foregroundStyle(.primary)
                                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                                Text(item.artist)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                            }
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(isCurrent || !remote.isReachable)
                        .accessibilityLabel(
                            String(
                                format: WatchL10n.text("spoken_metadata_0_1"),
                                item.title,
                                item.artist
                            )
                        )
                        .accessibilityValue(
                            isCurrent
                                ? WatchL10n.text("now_playing_row")
                                : ""
                        )
                        .accessibilityAddTraits(
                            isCurrent ? .isSelected : []
                        )
                        .accessibilityHint(
                            isCurrent || !remote.isReachable
                                ? ""
                                : WatchL10n.text("play_from_queue")
                        )
                    }
                }
                .padding(.top, 4)
            }
        }
    }

    private var emptyState: some View {
        ScrollView {
            VStack(spacing: 10) {
                Image(systemName: "iphone.and.arrow.forward")
                    .font(.system(size: 36))
                    .accessibilityHidden(true)
                Text(WatchL10n.text("open_on_iphone"))
                    .font(.headline)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                Text(WatchL10n.text("start_track_hint"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity)
            .padding()
        }
    }

    private func format(_ interval: TimeInterval) -> String {
        guard interval.isFinite, interval >= 0, interval < Double(Int.max) else { return "0:00" }
        let seconds = max(0, Int(interval.rounded(.down)))
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}

#Preview {
    RemotePlayerView()
        .environment(WatchRemoteViewModel())
}
