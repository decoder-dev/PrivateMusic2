import SwiftUI

struct HeadphoneCrossfeedSection: View {
    @Environment(AppSettings.self) private var settings
    @Environment(AudioPlayer.self) private var player
    let onProcessingEnabled: () -> Void

    var body: some View {
        @Bindable var settings = settings
        Section {
            Toggle(isOn: crossfeedBinding) {
                Label(L10n.text("audio.crossfeed.enable"), systemImage: "headphones")
            }

            VStack(spacing: 8) {
                HStack {
                    Text(L10n.text("settings.intensity"))
                    Spacer()
                    Text(settings.headphoneCrossfeedIntensity, format: .percent.precision(.fractionLength(0)))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Slider(value: $settings.headphoneCrossfeedIntensity, in: 0...1, step: 0.05)
                    .accessibilityLabel(L10n.text("audio.crossfeed.intensity"))
            }
            .disabled(!settings.headphoneCrossfeedEnabled)

            if settings.headphoneCrossfeedEnabled && !player.crossfeedRouteAvailable {
                Label(L10n.text("audio.crossfeed.route_unavailable"), systemImage: "pause.circle")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text(L10n.text("audio.crossfeed.title"))
        } footer: {
            Text(L10n.text("audio.crossfeed.info"))
        }
    }

    private var crossfeedBinding: Binding<Bool> {
        Binding(
            get: { settings.headphoneCrossfeedEnabled },
            set: { enabled in
                let wasEnabled = settings.headphoneCrossfeedEnabled
                settings.headphoneCrossfeedEnabled = enabled
                if enabled && !wasEnabled && player.crossfeedRouteAvailable { onProcessingEnabled() }
            }
        )
    }
}
