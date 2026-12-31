import SwiftUI

struct PlaybackDetailsView: View {
    @Environment(\.dismiss) private var dismiss
    let track: Track
    let snapshot: PlaybackDetailsSnapshot?
    let localFileURL: URL?
    @State private var localFormat: LocalAudioFormatDetails? = nil

    init(track: Track, snapshot: PlaybackDetailsSnapshot?, localFileURL: URL? = nil) {
        self.track = track
        self.snapshot = snapshot
        self.localFileURL = localFileURL
    }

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
                if let localFormat {
                    Section(L10n.text("player.local_format")) {
                        LabeledContent(L10n.text("player.codec"), value: localFormat.codec ?? unavailable)
                        LabeledContent(L10n.text("player.sample_rate"), value: localFormat.sampleRateHz.map {
                            L10n.format("player.sample_rate_hz", $0)
                        } ?? unavailable)
                        LabeledContent(L10n.text("player.channels"), value: localFormat.channels.map { String($0) } ?? unavailable)
                        LabeledContent(L10n.text("player.source_bit_depth"), value: localFormat.sourceBitDepth.map {
                            L10n.format("player.bit_depth_bits", $0)
                        } ?? unavailable)
                    }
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
        .task(id: localFileURL) {
            localFormat = nil
            guard let localFileURL else { return }
            let reader = Task.detached(priority: .utility) { LocalAudioFormatReader.read(from: localFileURL) }
            let format = await withTaskCancellationHandler { await reader.value } onCancel: { reader.cancel() }
            guard !Task.isCancelled else { return }
            localFormat = format
        }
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
