import SwiftUI

struct CollectionSelectableTrackRow: View {
    @Environment(AppSettings.self) private var settings
    let track: Track
    let isSelected: Bool
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: BubbleSpacing.m) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(isSelected ? settings.accent : Color.secondary)
                    .accessibilityHidden(true)
                TrackRowContent(
                    artworkURL: track.artworkURL,
                    title: metadata(track.title),
                    artist: metadata(track.artist),
                    showsLikedBadge: false,
                    durationText: track.duration.formattedDuration
                )
            }
            .frame(minHeight: PremiumLayout.minimumTapTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityHint(L10n.text(isSelected ? "collection.selection.deselect_track" : "collection.selection.select_track"))
    }

    private var accessibilityLabel: String {
        let text = [metadata(track.title), metadata(track.artist)].compactMap { $0 }
        if text.isEmpty { return L10n.text("track_singular") }
        return text.joined(separator: " — ")
    }

    private func metadata(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

struct CollectionDetailSelectionMenu: View {
    @Environment(AppEnvironment.self) private var environment
    @Environment(SessionStore.self) private var sessionStore
    @Binding var selection: CollectionDetailSelection
    let displayedTracks: [Track]
    let showMessage: (String) -> Void

    private var selectedTracks: [Track] { selection.selectedTracks(in: displayedTracks) }

    var body: some View {
        Menu {
            Button {
                selection.toggleVisible(in: displayedTracks)
                Haptics.selection()
            } label: {
                Label(
                    L10n.text(selection.allVisibleSelected(in: displayedTracks)
                              ? "collection.selection.deselect_visible" : "collection.selection.select_visible"),
                    systemImage: selection.allVisibleSelected(in: displayedTracks)
                        ? "circle" : "checkmark.circle"
                )
            }
            .disabled(displayedTracks.isEmpty)
            Section {
                Button {
                    enqueue(next: true)
                } label: {
                    Label(L10n.text("play_next"), systemImage: "text.line.first.and.arrowtriangle.forward")
                }
                .disabled(selectedTracks.isEmpty)
                Button {
                    enqueue(next: false)
                } label: {
                    Label(L10n.text("play_last"), systemImage: "text.line.last.and.arrowtriangle.forward")
                }
                .disabled(selectedTracks.isEmpty)
            }
        } label: {
            Label(String(selectedTracks.count), systemImage: "checkmark.circle")
        }
        .accessibilityLabel(L10n.format("selected_d0", selectedTracks.count))
    }

    private func enqueue(next: Bool) {
        let tracks = selectedTracks
        guard !tracks.isEmpty else { return }
        guard selection.belongsToAccount(revision: sessionStore.accountRevision) else {
            selection.clear()
            showMessage(L10n.text("collection.selection.changed"))
            return
        }
        guard sessionStore.accessToken != nil else {
            showMessage(L10n.text("intent.sign_in_required"))
            selection.clear()
            return
        }
        let player = environment.player
        guard let current = player.currentIndex, player.queue.indices.contains(current),
              player.currentTrack != nil else {
            showMessage(L10n.text("collection.selection.start_first"))
            return
        }
        let count: Int
        if next {
            count = player.enqueueCollectionNext(tracks)
        } else {
            let previousCount = player.queue.count
            player.appendToQueue(tracks)
            count = player.queue.count - previousCount
        }
        if count > 0 {
            selection.clear()
            Haptics.success()
        }
        showMessage(L10n.format(next ? "collection.selection.next_result" : "collection.selection.append_result",
                                count, tracks.count))
    }
}

struct CollectionDetailSortMenu: View {
    @Binding var order: LibraryTrackSortOrder

    private var title: String {
        L10n.text(order == .library ? "collection.sort.original" : order.localizationKey)
    }

    var body: some View {
        Menu {
            Picker(L10n.text("library.track_sort.title_label"), selection: $order) {
                ForEach(LibraryTrackSortOrder.allCases, id: \.self) { value in
                    Text(L10n.text(value == .library ? "collection.sort.original" : value.localizationKey))
                        .tag(value)
                }
            }
        } label: {
            Label(title, systemImage: "arrow.up.arrow.down")
                .frame(minHeight: PremiumLayout.minimumTapTarget, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityLabel(L10n.text("library.track_sort.title_label"))
        .accessibilityValue(title)
    }
}
