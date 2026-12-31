import SwiftUI
import UniformTypeIdentifiers

/// Files pickers live on the parent screen, not on a lazily displayed list
/// row: scrolling the section off-screen must not dismiss a pending import.
@MainActor
@Observable
final class AudioPresetTransferState {
    var isImporting = false
    var isExporting = false
    private(set) var exportDocument: AudioPresetDocument?
    private var importTask: Task<Void, Never>?
    private(set) var pendingPreset: AudioSettingsPreset?
    private(set) var statusKey: String?

    var isReading: Bool { importTask != nil }
    var isBusy: Bool { isReading || pendingPreset != nil }

    func beginExport(settings: AppSettings) {
        statusKey = nil
        do {
            beginExport(preset: try settings.makeAudioSettingsPreset())
        } catch {
            statusKey = "audio_preset.export_error"
        }
    }

    func beginExport(preset: AudioSettingsPreset) {
        statusKey = nil
        exportDocument = AudioPresetDocument(preset: preset)
        isExporting = true
    }

    func finishExport(_ result: Result<URL, Error>) {
        exportDocument = nil
        switch result {
        case .success: statusKey = "audio_preset.exported"
        case .failure: statusKey = "audio_preset.export_error"
        }
    }

    func beginImport() {
        statusKey = nil
        isImporting = true
    }

    func finishImport(_ result: Result<URL, Error>) {
        switch result {
        case let .success(url): readPreset(url)
        case .failure: statusKey = "audio_preset.read_error"
        }
    }

    func applyPending(to settings: AppSettings) {
        guard let pendingPreset else { return }
        settings.applyAudioSettingsPreset(pendingPreset)
        self.pendingPreset = nil
        statusKey = "audio_preset.applied"
    }

    func didSaveNamedImport(_ preset: AudioSettingsPreset) {
        guard pendingPreset == preset else { return }
        pendingPreset = nil
        statusKey = "audio_preset_library.import_saved"
    }

    func cancelPending() {
        importTask?.cancel()
        importTask = nil
        pendingPreset = nil
        statusKey = nil
    }

    private func readPreset(_ url: URL) {
        cancelPending()
        importTask = Task { @MainActor in
            let reader = Task.detached(priority: .userInitiated) {
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                return try AudioSettingsPreset.read(from: url)
            }
            let result = await withTaskCancellationHandler {
                await reader.result
            } onCancel: {
                reader.cancel()
            }
            guard !Task.isCancelled else { return }
            importTask = nil
            switch result {
            case let .success(preset): pendingPreset = preset
            case let .failure(error):
                statusKey = Self.importErrorKey(error)
            }
        }
    }

    private static func importErrorKey(_ error: Error) -> String {
        guard let failure = error as? AudioSettingsPreset.Failure else {
            return "audio_preset.read_error"
        }
        switch failure {
        case .fileTooLarge: return "audio_preset.size_error"
        case .unsupportedVersion: return "audio_preset.version_error"
        case .invalidFormat, .invalidValues: return "audio_preset.read_error"
        }
    }
}

/// The selected file is validated completely before any settings change.
struct AudioPresetFileSection: View {
    @Environment(AppSettings.self) private var settings
    let transfer: AudioPresetTransferState
    let onProcessingEnabled: () -> Void
    let onSaveImported: (AudioSettingsPreset) -> Void

    var body: some View {
        Section {
            Button {
                transfer.beginExport(settings: settings)
            } label: {
                Label(L10n.text("audio_preset.export"), systemImage: "square.and.arrow.up")
            }
            .disabled(transfer.isBusy)

            Button(action: transfer.beginImport) {
                Label(L10n.text("audio_preset.import"), systemImage: "square.and.arrow.down")
            }
            .disabled(transfer.isBusy)

            if transfer.isReading {
                ProgressView(L10n.text("audio_preset.reading"))
                Button(L10n.text("action.cancel"), role: .cancel, action: transfer.cancelPending)
            }

            if let preset = transfer.pendingPreset {
                Text(L10n.text("audio_preset.confirm_detail"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Button {
                    let enablesProcessing = (preset.equalizerEnabled && !settings.equalizerEnabled)
                        || (preset.spatialAudioEnabled && !settings.spatialAudioEnabled)
                        || (preset.crossfeedEnabled && !settings.headphoneCrossfeedEnabled)
                    transfer.applyPending(to: settings)
                    if enablesProcessing { onProcessingEnabled() }
                } label: {
                    Label(L10n.text("audio_preset.apply"), systemImage: "checkmark.circle")
                }
                Button {
                    onSaveImported(preset)
                } label: {
                    Label(L10n.text("audio_preset_library.save_imported"), systemImage: "plus.circle")
                }
                Button(L10n.text("action.cancel"), role: .cancel, action: transfer.cancelPending)
            }

            if let statusKey = transfer.statusKey {
                Text(L10n.text(statusKey))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text(L10n.text("audio_preset.title"))
        } footer: {
            Text(L10n.text("audio_preset.footer"))
        }
    }
}

struct AudioPresetFilePresentation: ViewModifier {
    @Bindable var transfer: AudioPresetTransferState

    func body(content: Content) -> some View {
        content
            .fileExporter(
                isPresented: $transfer.isExporting,
                document: transfer.exportDocument,
                contentType: .json,
                defaultFilename: "PrivateMusic-Audio-Preset",
                onCompletion: transfer.finishExport
            )
            .fileImporter(
                isPresented: $transfer.isImporting,
                allowedContentTypes: [.json],
                onCompletion: transfer.finishImport
            )
            .onDisappear { transfer.cancelPending() }
    }
}

struct AudioPresetDocument: FileDocument {
    static let readableContentTypes: [UTType] = [.json]
    let preset: AudioSettingsPreset

    init(preset: AudioSettingsPreset) {
        self.preset = preset
    }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else {
            throw AudioSettingsPreset.Failure.invalidFormat
        }
        preset = try AudioSettingsPreset.decode(data)
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: try preset.encoded())
    }
}
