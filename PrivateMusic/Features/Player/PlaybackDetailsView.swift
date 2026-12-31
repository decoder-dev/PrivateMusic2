import SwiftUI

struct PlaybackDetailsView: View {
    @Environment(\.dismiss) private var dismiss
    let track: Track
    let snapshot: PlaybackDetailsSnapshot?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(track.title)
                            .font(.headline)
                        Text(track.artist)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    if let album = track.albumTitle, Album.isUsableTitle(album) {
                        LabeledContent(L10n.text("album"), value: album)
                    }
                    LabeledContent(L10n.text("duration"), value: durationText)
                }
                Section {
                    LabeledContent(
                        L10n.text("player.details_source"),
                        value: snapshot?.source.map { L10n.text($0.localizationKey) } ?? unavailable
                    )
                    LabeledContent(L10n.text("player.details_audio_bitrate"), value: bitrateText)
                    if let snapshot {
                        LabeledContent(
                            L10n.text("playback_position"),
                            value: L10n.format("track_d0_of_d1", snapshot.queuePosition, snapshot.loadedQueueCount)
                        )
                    }
                } footer: {
                    Text(L10n.text("player.details_snapshot"))
                }
            }
            .scrollContentBackground(.hidden)
            .background(ThemeBackground())
            .navigationTitle(L10n.text("player.playback_details"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.text("done")) { dismiss() }
                }
            }
        }
        .presentationDragIndicator(.visible)
    }

    private var unavailable: String { L10n.text("player.details_unavailable") }

    private var durationText: String {
        (snapshot?.measuredDuration ?? PlaybackDetailsPolicy.duration(track.duration))?.formattedDuration
            ?? unavailable
    }

    private var bitrateText: String {
        guard let bitrate = snapshot?.reportedAudioBitrateKbps else { return unavailable }
        return L10n.format("player.details_kbps", bitrate)
    }
}
