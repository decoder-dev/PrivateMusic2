import SwiftUI

struct AudioPresetNameRequest: Identifiable {
    enum Action {
        case save(AudioSettingsPreset, imported: Bool)
        case rename(UUID)
    }

    let id = UUID()
    let action: Action
    let initialTitle: String

    var headingKey: String {
        switch action {
        case .save(_, false): "audio_preset_library.save_current"
        case .save(_, true): "audio_preset_library.save_imported"
        case .rename: "audio_preset_library.rename"
        }
    }
}

/// The presentation state belongs to the settings screen, not to a lazy row.
@MainActor
@Observable
final class AudioPresetLibraryActions {
    var nameRequest: AudioPresetNameRequest?
    var deleteRequest: SavedAudioPreset?
    private(set) var statusKey: String?

    func beginSaveCurrent(settings: AppSettings) {
        do {
            beginSave(try settings.makeAudioSettingsPreset(), imported: false)
        } catch {
            statusKey = "audio_preset_library.write_error"
        }
    }

    func beginSave(_ preset: AudioSettingsPreset, imported: Bool) {
        statusKey = nil
        nameRequest = AudioPresetNameRequest(action: .save(preset, imported: imported), initialTitle: "")
    }

    func beginRename(_ saved: SavedAudioPreset) {
        statusKey = nil
        nameRequest = AudioPresetNameRequest(action: .rename(saved.id), initialTitle: saved.title)
    }

    func commitName(
        request: AudioPresetNameRequest,
        title: String,
        library: AudioPresetLibraryStore,
        transfer: AudioPresetTransferState
    ) throws {
        switch request.action {
        case let .save(preset, imported):
            try library.save(title: title, preset: preset)
            if imported {
                transfer.didSaveNamedImport(preset)
            }
            statusKey = "audio_preset_library.saved"
        case let .rename(id):
            try library.rename(id: id, title: title)
            statusKey = "audio_preset_library.renamed"
        }
    }

    /// Return whether the existing route advisory should be displayed.
    func apply(id: UUID, library: AudioPresetLibraryStore, settings: AppSettings) -> Bool {
        guard let saved = library.preset(id: id) else {
            statusKey = "audio_preset_library.not_found"
            return false
        }
        let preset = saved.preset
        let enablesProcessing = (preset.equalizerEnabled && !settings.equalizerEnabled)
            || (preset.spatialAudioEnabled && !settings.spatialAudioEnabled)
            || (preset.crossfeedEnabled && !settings.headphoneCrossfeedEnabled)
        settings.applyAudioSettingsPreset(preset)
        statusKey = "audio_preset.applied"
        return enablesProcessing
    }

    func delete(id: UUID, library: AudioPresetLibraryStore) {
        do {
            try library.delete(id: id)
            statusKey = "audio_preset_library.deleted"
        } catch {
            statusKey = Self.errorKey(error)
        }
        deleteRequest = nil
    }

    static func errorKey(_ error: Error) -> String {
        guard let failure = error as? AudioPresetLibraryStore.Failure else {
            return "audio_preset_library.write_error"
        }
        switch failure {
        case .invalidTitle: return "audio_preset_library.invalid_title"
        case .duplicateTitle: return "audio_preset_library.duplicate_title"
        case .libraryFull: return "audio_preset_library.full"
        case .missingPreset: return "audio_preset_library.not_found"
        case .unreadableLibrary: return "audio_preset_library.read_error"
        case .storageLimit: return "audio_preset_library.write_error"
        }
    }
}

struct AudioPresetLibrarySection: View {
    @Environment(AppSettings.self) private var settings
    let library: AudioPresetLibraryStore
    let actions: AudioPresetLibraryActions
    let transfer: AudioPresetTransferState
    let onProcessingEnabled: () -> Void

    var body: some View {
        let current = try? settings.makeAudioSettingsPreset()
        Section {
            Button {
                actions.beginSaveCurrent(settings: settings)
            } label: {
                Label(L10n.text("audio_preset_library.save_current"), systemImage: "plus.circle")
            }
            .disabled(library.isFull || library.loadFailed)

            if library.loadFailed {
                Text(L10n.text("audio_preset_library.read_error"))
                    .foregroundStyle(.secondary)
                    .font(.footnote)
            } else if library.presets.isEmpty {
                Text(L10n.text("audio_preset_library.empty"))
                    .foregroundStyle(.secondary)
                    .font(.footnote)
            }

            ForEach(library.presets) { saved in
                presetRow(saved, matchesCurrent: saved.preset == current)
            }

            if library.isFull {
                Text(L10n.text("audio_preset_library.full"))
                    .foregroundStyle(.secondary)
                    .font(.footnote)
            }
            if let statusKey = actions.statusKey {
                Text(L10n.text(statusKey))
                    .foregroundStyle(.secondary)
                    .font(.footnote)
            }
        } header: {
            Text(L10n.text("audio_preset_library.title"))
        } footer: {
            Text(L10n.text("audio_preset_library.footer"))
        }
    }

    private func presetRow(_ saved: SavedAudioPreset, matchesCurrent: Bool) -> some View {
        HStack(spacing: 8) {
            Button {
                if actions.apply(id: saved.id, library: library, settings: settings) {
                    onProcessingEnabled()
                }
            } label: {
                HStack {
                    Image(systemName: matchesCurrent ? "checkmark.circle.fill" : "waveform")
                        .foregroundStyle(matchesCurrent ? settings.accent : Color.secondary)
                        .accessibilityHidden(true)
                    Text(saved.title)
                        .foregroundStyle(.primary)
                    Spacer(minLength: 0)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(saved.title)
            .accessibilityHint(L10n.text("audio_preset_library.apply_hint"))
            .accessibilityValue(matchesCurrent ? L10n.text("audio_preset_library.matches") : "")

            Menu {
                Button {
                    actions.beginRename(saved)
                } label: {
                    Label(L10n.text("audio_preset_library.rename"), systemImage: "pencil")
                }
                Button {
                    transfer.beginExport(preset: saved.preset)
                } label: {
                    Label(L10n.text("audio_preset.export"), systemImage: "square.and.arrow.up")
                }
                .disabled(transfer.isBusy)
                Button(role: .destructive) {
                    actions.deleteRequest = saved
                } label: {
                    Label(L10n.text("action.delete"), systemImage: "trash")
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(L10n.format("audio_preset_library.actions", saved.title))
        }
    }
}

struct AudioPresetLibraryPresentation: ViewModifier {
    @Bindable var actions: AudioPresetLibraryActions
    let library: AudioPresetLibraryStore
    let transfer: AudioPresetTransferState

    func body(content: Content) -> some View {
        content
            .sheet(item: $actions.nameRequest) { request in
                AudioPresetNameEditor(request: request) { title in
                    try actions.commitName(request: request, title: title, library: library, transfer: transfer)
                }
            }
            .confirmationDialog(
                L10n.text("audio_preset_library.delete_title"),
                isPresented: Binding(
                    get: { actions.deleteRequest != nil },
                    set: { if !$0 { actions.deleteRequest = nil } }
                ),
                titleVisibility: .visible,
                presenting: actions.deleteRequest
            ) { saved in
                Button(L10n.text("action.delete"), role: .destructive) {
                    actions.delete(id: saved.id, library: library)
                }
                Button(L10n.text("action.cancel"), role: .cancel) {}
            } message: { saved in
                Text(L10n.format("audio_preset_library.delete_detail", saved.title))
            }
    }
}

private struct AudioPresetNameEditor: View {
    @Environment(\.dismiss) private var dismiss
    let request: AudioPresetNameRequest
    let onSave: (String) throws -> Void
    @State private var title: String
    @State private var errorKey: String?
    @FocusState private var titleFocused: Bool

    init(request: AudioPresetNameRequest, onSave: @escaping (String) throws -> Void) {
        self.request = request
        self.onSave = onSave
        _title = State(initialValue: request.initialTitle)
    }

    var body: some View {
        NavigationStack {
            AppForm {
                Section {
                    TextField(L10n.text("audio_preset_library.name"), text: $title)
                        .textInputAutocapitalization(.words)
                        .submitLabel(.done)
                        .focused($titleFocused)
                        .onChange(of: title) { _, _ in errorKey = nil }
                        .onSubmit(save)
                    if let errorKey {
                        Text(L10n.text(errorKey))
                            .foregroundStyle(BubbleGamut.destructive.color)
                            .font(.footnote)
                    }
                } header: {
                    Text(L10n.text("audio_preset_library.name"))
                } footer: {
                    Text(L10n.text("audio_preset_library.name_hint"))
                }
            }
            .navigationTitle(L10n.text(request.headingKey))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.text("action.cancel")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.text("action.save"), action: save)
                        .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .onAppear { titleFocused = true }
    }

    private func save() {
        do {
            try onSave(title)
            dismiss()
        } catch {
            errorKey = AudioPresetLibraryActions.errorKey(error)
        }
    }
}
