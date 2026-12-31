import SwiftUI

struct QueueView: View {
    @Environment(AudioPlayer.self) private var player
    @Environment(AppSettings.self) private var settings
    @Environment(ListeningHistoryStore.self) private var history
    @Environment(\.dismiss) private var dismiss
    @State private var editMode: EditMode = .inactive
    @State private var showsEarlierTracks = false
    @State private var confirmsClear = false
    @State private var pendingUndo: QueueRemovalUndo?
    @State private var undoDismissTask: Task<Void, Never>?

    private var showsCatalogMixRadio: Bool {
        if case .mix = player.queueSource {
            return true
        }
        return false
    }

    private var upcomingOffsets: [Int] {
        QueuePresentationPolicy.upcomingOffsets(
            queueCount: player.queue.count,
            currentIndex: player.currentIndex
        )
    }

    private var earlierOffsets: [Int] {
        QueuePresentationPolicy.earlierOffsets(
            queueCount: player.queue.count, currentIndex: player.currentIndex
        )
    }

    var body: some View {
        NavigationStack {
            Group {
                if player.queue.isEmpty {
                    EmptyStateView(
                        title: "queue_is_empty",
                        systemImage: "text.line.first.and.arrowtriangle.forward",
                        description: "choose_a_track_to_start_playback"
                    )
                } else {
                    queueList
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if let pendingUndo, player.canUndoQueueRemoval(pendingUndo) {
                    UndoBanner(message: L10n.text("queue.removed"), actionTitle: L10n.text("action.undo")) {
                        player.undoQueueRemoval(pendingUndo)
                        self.pendingUndo = nil
                        undoDismissTask?.cancel()
                    }
                }
            }
            .background(ThemeBackground())
            .navigationTitle(L10n.text("player.queue"))
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if editMode.isEditing {
                        Button(L10n.text("done")) { editMode = .inactive }
                    } else {
                        Menu {
                            Button(L10n.text("queue.reorder"), systemImage: "arrow.up.arrow.down") {
                                editMode = .active
                            }
                            .disabled(upcomingOffsets.count < 2)
                            Button(L10n.text("queue.clear_upcoming"), role: .destructive) {
                                confirmsClear = true
                            }
                            .disabled(upcomingOffsets.isEmpty)
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                        .accessibilityLabel(L10n.text("player.queue"))
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.text("done")) { dismiss() }
                }
            }
        }
        .confirmationDialog(L10n.text("queue.clear_upcoming"), isPresented: $confirmsClear) {
            Button(L10n.text("queue.clear_upcoming"), role: .destructive) {
                player.clearUpcoming()
                editMode = .inactive
            }
            Button(L10n.text("action.cancel"), role: .cancel) {}
        } message: {
            Text(L10n.text("queue.clear_upcoming_detail"))
        }
        .onDisappear { undoDismissTask?.cancel(); pendingUndo = nil }
        .presentationDragIndicator(.visible)
    }

    private var queueList: some View {
        let expectedTrackID = player.currentTrack?.id
        return List {
            queueOverview

            if showsCatalogMixRadio {
                Section {
                    Picker(
                        L10n.text("mix_radio"),
                        selection: Binding(
                            get: { player.mixRadioMode },
                            set: { mode in
                                let artists = Set(
                                    history.entries.prefix(MixListeningHistoryWindow.ranking)
                                        .map(\.track.artist)
                                )
                                player.rerankUpcomingMix(
                                    mode: mode,
                                    historyArtists: artists
                                )
                            }
                        )
                    ) {
                        ForEach(MixRadioMode.allCases) { mode in
                            Text(mode.compactTitle).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .listRowBackground(Color.clear)
                } header: {
                    Text(L10n.text("mix_radio"))
                } footer: {
                    Text(
                        L10n.text(
                            "diversifies_the_queue_closer_to_track_and_more_novelty_pull_vk_recommend"
                        )
                    )
                }
            }

            if let currentIndex = player.currentIndex,
               player.queue.indices.contains(currentIndex) {
                Section(L10n.text("player.now_playing_kicker")) {
                    queueRow(
                        track: player.queue[currentIndex],
                        index: currentIndex,
                        isCurrent: true
                    )
                }
            }

            if !upcomingOffsets.isEmpty {
                Section(L10n.text("player.up_next")) {
                    ForEach(
                        upcomingOffsets.map { (offset: $0, element: player.queue[$0]) },
                        id: \.element.id
                    ) { index, track in
                        queueRow(
                            track: track,
                            index: index,
                            isCurrent: false
                        )
                    }
                    .onMove { offsets, destination in
                        player.moveUpcoming(
                            from: offsets, to: destination, after: expectedTrackID
                        )
                    }
                }
            } else {
                Section(L10n.text("player.up_next")) {
                    Text(L10n.text("queue.no_upcoming"))
                        .foregroundStyle(.secondary)
                        .listRowBackground(Color.clear)
                }
            }

            if !earlierOffsets.isEmpty {
                Section {
                    DisclosureGroup(isExpanded: $showsEarlierTracks) {
                        ForEach(
                            earlierOffsets.map { (offset: $0, element: player.queue[$0]) },
                            id: \.element.id
                        ) { index, track in
                            queueRowButton(track: track, index: index, isCurrent: false)
                                .moveDisabled(true)
                        }
                    } label: {
                        Label(
                            L10n.format("queue.earlier_count", L10n.trackCount(earlierOffsets.count)),
                            systemImage: "clock"
                        )
                    }
                    .listRowBackground(Color.clear)
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .environment(\.defaultMinListRowHeight, QueueRowMetrics.minRowHeight)
        .environment(\.editMode, $editMode)
    }

    private var queueOverview: some View {
        let overview = QueuePresentationPolicy.overview(
            durations: player.queue.map(\.duration), currentIndex: player.currentIndex
        )
        return Section {
            VStack(alignment: .leading, spacing: 8) {
                Text(player.queueContextTitle)
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                LabeledContent(L10n.text("queue.loaded_count"), value: L10n.trackCount(overview.loadedCount))
                if let position = overview.currentPosition {
                    LabeledContent(
                        L10n.text("playback_position"),
                        value: L10n.format("track_d0_of_d1", position, overview.loadedCount)
                    )
                }
                LabeledContent(L10n.text("player.up_next"), value: L10n.trackCount(overview.upcomingCount))
                if overview.upcomingCount > 0 {
                    LabeledContent(
                        L10n.text("queue.upcoming_duration"),
                        value: overview.upcomingDuration?.formattedDuration
                            ?? L10n.text("queue.duration_unknown")
                    )
                }
            }
            .font(.subheadline)
            .padding(.vertical, 8)
            .listRowBackground(Color.clear)
        }
    }

    private func queueRowButton(
        track: Track,
        index: Int,
        isCurrent: Bool
    ) -> some View {
        Button {
            guard !editMode.isEditing, player.queue.indices.contains(index),
                  player.queue[index].id == track.id else { return }
            player.jump(to: index)
            dismiss()
        } label: {
            TrackRowContent(
                artworkURL: track.artworkURL,
                title: usableMetadata(track.title),
                artist: usableMetadata(track.artist),
                titleColor: isCurrent ? settings.accent : .primary,
                showsLikedBadge: true,
                likedTrack: track,
                durationText: nil,
                showsPlaybackIndicator: isCurrent,
                isPlaying: player.isPlaying,
                playbackIndicatorColor: isCurrent ? settings.accent : .primary
            )
        }
        .buttonStyle(.plain)
        .listRowInsets(QueueRowMetrics.listRowInsets)
        .listRowSeparator(.hidden)
        .listRowBackground(isCurrent ? settings.accent.opacity(0.08) : Color.clear)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel(for: track))
        .accessibilityHint(L10n.text(isCurrent ? "current_track" : "play_from_queue"))
    }

    private func queueRow(
        track: Track,
        index: Int,
        isCurrent: Bool
    ) -> some View {
        queueRowButton(track: track, index: index, isCurrent: isCurrent)
        .modifier(
            CurrentQueueItemAccessibilityValueModifier(
                isCurrent: isCurrent
            )
        )
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
        .accessibilityAction(
            named: L10n.text("remove_from_queue")
        ) {
            removeFromQueue(at: index, expectedTrackID: track.id)
        }
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            if !isCurrent {
                Button {
                    Haptics.selection()
                    player.playNext(track)
                } label: {
                    Label(
                        L10n.text("play_next"),
                        systemImage: "text.line.first.and.arrowtriangle.forward"
                    )
                }
                .tint(settings.accent)
            }
        }
        // A full swipe on the playing row would skip the song by accident.
        .swipeActions(edge: .trailing, allowsFullSwipe: !isCurrent) {
            Button(role: .destructive) {
                removeFromQueue(at: index, expectedTrackID: track.id)
            } label: {
                Label(
                    L10n.text("remove_from_queue"),
                    systemImage: "trash"
                )
            }
        }
    }

    private func removeFromQueue(at index: Int, expectedTrackID: String) {
        Haptics.selection()
        pendingUndo = player.removeFromQueueUndoable(at: index, expectedTrackID: expectedTrackID)
        undoDismissTask?.cancel()
        undoDismissTask = Task {
            do { try await Task.sleep(for: .seconds(8)) } catch { return }
            pendingUndo = nil
        }
    }

    private func accessibilityLabel(for track: Track) -> String {
        let metadata = [
            usableMetadata(track.title),
            usableMetadata(track.artist)
        ]
            .compactMap { $0 }
            .joined(separator: " — ")
        return metadata.isEmpty ? L10n.text("track_singular") : metadata
    }

    private func usableMetadata(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

private struct CurrentQueueItemAccessibilityValueModifier: ViewModifier {
    let isCurrent: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if isCurrent {
            content.accessibilityValue(L10n.text("current_track"))
        } else {
            content
        }
    }
}
