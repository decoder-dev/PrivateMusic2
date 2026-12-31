import SwiftUI

/// Shared native controls in the playback sheet and full audio settings.
/// Preserve pitch uses AVFoundation time stretching; switching it off changes
/// pitch together with speed, not an independent arbitrary pitch adjustment.
struct PlaybackSpeedControls: View {
    @Environment(AppSettings.self) private var settings

    var body: some View {
        @Bindable var settings = settings
        Group {
            Picker(selection: $settings.playbackSpeed) {
                ForEach(PlaybackSpeedPolicy.rates, id: \.self) { rate in
                    Text(L10n.format("player.speed_multiplier", rate.formatted(.number.precision(.fractionLength(0...2)))))
                        .tag(rate)
                }
            } label: {
                Label(L10n.text("player.playback_speed"), systemImage: "speedometer")
            }
            .pickerStyle(.menu)
            .frame(minHeight: 44)

            Toggle(isOn: $settings.preservesPlaybackPitch) {
                Label(L10n.text("player.preserve_pitch"), systemImage: "waveform")
            }
            .frame(minHeight: 44)
            Text(L10n.text("player.preserve_pitch_hint"))
                .font(.footnote)
                .foregroundStyle(.secondary)

            if !PlaybackSpeedPolicy.allowsCrossfade(userEnabled: true, speed: settings.playbackSpeed), settings.crossfadeEnabled {
                Label(L10n.text("player.crossfade_speed_hint"), systemImage: "info.circle")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
