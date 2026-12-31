import SwiftUI

struct LibraryDownloadView: View {
    @Environment(AppEnvironment.self) private var environment
    @State private var wifiOnly = true
    @State private var confirmsCancel = false

    var body: some View {
        let job = environment.libraryDownloadJob
        let selection = job.hasJob && job.snapshot.isSelection
        AppForm {
            Section {
                Text(L10n.text(selection ? "features.download.selection.explanation" : "features.download.explanation"))
                Toggle(L10n.text("features.download.wifi"), isOn: $wifiOnly)
                    .disabled(job.running || selection)
            }
            if job.hasJob {
                Section {
                    if job.snapshot.finished {
                        Label(
                            L10n.text(selection ? "features.download.selection.done" : "features.download.done"),
                            systemImage: "checkmark.circle"
                        )
                    } else {
                        ProgressView(value: Double(job.snapshot.completed),
                            total: Double(max(1, job.snapshot.total, job.snapshot.completed)))
                    }
                    Text(L10n.format("features.download.progress", job.snapshot.completed, job.snapshot.total))
                        .monospacedDigit()
                    if let error = job.error { Text(error).foregroundStyle(.secondary) }
                }
            } else if let error = job.error {
                Section { Text(error).foregroundStyle(.secondary) }
            }
            Section {
                if job.running {
                    Button(L10n.text("features.download.pause")) { job.pause() }
                } else if selection && job.snapshot.finished {
                    Button(L10n.text("features.download.selection.dismiss_completed")) {
                        job.cancel()
                    }
                } else {
                    Button(L10n.text(job.hasJob && !job.snapshot.finished && (!selection || job.snapshot.completed > 0)
                                     ? "features.download.resume" : "features.download.start")) {
                        job.start(environment: environment, wifiOnly: wifiOnly)
                    }
                    .disabled(environment.isShareSessionActive || !OfflineDownloadsFeature.isEnabled)
                }
                if job.hasJob && !job.snapshot.finished {
                    Button(L10n.text("features.download.cancel"), role: .destructive) { confirmsCancel = true }
                }
                NavigationLink { OfflineDownloadsView() } label: { Text(L10n.text("downloads")) }
            }
        }
        .navigationTitle(L10n.text(selection ? "features.download.selection.title" : "features.download.title"))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { wifiOnly = selection || job.snapshot.wifiOnly }
        .onChange(of: selection) { _, selected in
            wifiOnly = selected || job.snapshot.wifiOnly
        }
        .confirmationDialog(L10n.text("features.download.cancel_hint"), isPresented: $confirmsCancel) {
            Button(L10n.text("features.download.cancel"), role: .destructive) { job.cancel() }
        }
    }
}
