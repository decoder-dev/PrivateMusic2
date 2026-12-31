import SwiftUI

struct LibraryTrackSelectionBar: View {
    let selectedCount: Int
    let allVisibleSelected: Bool
    let hasVisibleTracks: Bool
    let onSelectAll: () -> Void
    let onClear: () -> Void
    let onDone: () -> Void
    let onPlayNext: () -> Void
    let onAppend: () -> Void
    let onDownload: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(L10n.format("selected_d0", selectedCount))
                    .font(.subheadline.weight(.semibold))
                    .monospacedDigit()
                Spacer(minLength: 4)
                Button(L10n.text("done"), action: onDone)
                    .frame(minHeight: 44)
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    selectAllButton
                    clearButton
                }
                .fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 6) {
                    selectAllButton
                    clearButton
                }
            }

            Menu {
                Button(action: onPlayNext) {
                    Label(L10n.text("play_next"), systemImage: "text.badge.plus")
                }
                Button(action: onAppend) {
                    Label(L10n.text("play_last"), systemImage: "text.line.last.and.arrowtriangle.forward")
                }
                if let onDownload {
                    Button(action: onDownload) {
                        Label(L10n.text("features.download.selection.title"), systemImage: "arrow.down.circle")
                    }
                }
            } label: {
                Label(L10n.text(onDownload == nil ? "library.track_selection.queue" : "library.track_selection.actions"),
                      systemImage: "music.note.list")
                    .font(.subheadline.weight(.semibold))
                    .frame(minHeight: 44)
            }
            .disabled(selectedCount == 0)
            .accessibilityHint(L10n.text(onDownload == nil ? "library.track_selection.queue_hint" : "library.track_selection.actions_hint"))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.bottom, 8)
    }

    private var selectAllButton: some View {
        Button(action: onSelectAll) {
            Text(L10n.text("library.track_selection.select_shown"))
                .frame(minHeight: 44)
        }
        .buttonStyle(.bordered)
        .disabled(!hasVisibleTracks || allVisibleSelected)
    }

    private var clearButton: some View {
        Button(action: onClear) {
            Text(L10n.text("library.track_selection.clear"))
                .frame(minHeight: 44)
        }
        .buttonStyle(.bordered)
        .disabled(selectedCount == 0)
    }
}
