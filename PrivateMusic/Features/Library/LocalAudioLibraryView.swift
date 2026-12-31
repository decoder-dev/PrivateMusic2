import SwiftUI
import UniformTypeIdentifiers

struct LocalAudioLibraryView: View {
    @Environment(AppEnvironment.self) private var environment
    @Environment(AppSettings.self) private var settings
    @State private var query = ""
    @State private var choosing = false
    @State private var importTask: Task<Void, Never>?
    @State private var pendingRemoval: LocalAudioEntry?
    @State private var editingEntry: LocalAudioEntry?

    private var library: LocalAudioLibrary { environment.localAudioLibrary }
    private var visible: [LocalAudioEntry] { library.matchingEntries(query) }

    var body: some View {
        let displayed = visible
        let queue = displayed.map { $0.track(in: library.directory) }
        List {
            Section {
                Text(L10n.text("local_audio.description"))
                    .font(.subheadline).foregroundStyle(.secondary)
                if library.isImporting {
                    ProgressView(L10n.text("local_audio.importing"))
                }
                if let error = library.errorMessage {
                    Text(error).font(.footnote).foregroundStyle(.secondary)
                }
            }
            .listRowBackground(settings.surfaceColor)
            if library.entries.isEmpty, !library.isImporting {
                Section {
                    EmptyStateView(title: "local_audio.empty", systemImage: "music.note",
                                   description: "local_audio.empty_hint")
                    Button(L10n.text("local_audio.import")) { choosing = true }
                        .buttonStyle(PremiumProminentButtonStyle())
                }
                .listRowBackground(settings.surfaceColor)
            } else {
                Section(L10n.trackCount(displayed.count)) {
                    ForEach(displayed) { entry in
                        HStack(spacing: BubbleSpacing.s) {
                            TrackRow(track: entry.track(in: library.directory), queue: queue,
                                     source: .localFiles, allowsContinuation: false,
                                     showsOfflineState: false, showsLikedBadge: false)
                            Button { editingEntry = entry } label: {
                                Image(systemName: "square.and.pencil")
                                    .frame(width: 44, height: 44)
                                    .foregroundStyle(settings.accent)
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel(L10n.format("local_audio.metadata.edit_for", entry.title))
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) { pendingRemoval = entry } label: {
                                Label(L10n.text("action.delete"), systemImage: "trash")
                            }
                            Button { editingEntry = entry } label: {
                                Label(L10n.text("local_audio.metadata.edit"), systemImage: "square.and.pencil")
                            }
                            .tint(settings.accent)
                        }
                    }
                }
                .listRowBackground(settings.surfaceColor)
                if displayed.isEmpty {
                    Text(L10n.text("no_results")).foregroundStyle(.secondary)
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(ThemeBackground())
        .navigationTitle(L10n.text("local_audio.title"))
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, prompt: L10n.text("local_audio.search_prompt"))
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { choosing = true } label: { Image(systemName: "plus") }
                    .accessibilityLabel(L10n.text("local_audio.import"))
                    .disabled(library.isImporting)
            }
        }
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.audio], allowsMultipleSelection: true) { result in
            switch result {
            case let .success(urls): importTask = Task { await library.importFiles(urls) }
            case let .failure(error): library.errorMessage = error.localizedDescription
            }
        }
        .sheet(item: $editingEntry) { entry in
            LocalAudioMetadataEditorView(entry: entry, library: library)
        }
        .confirmationDialog(L10n.text("local_audio.remove_title"), isPresented: Binding(
            get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }
        ), titleVisibility: .visible) {
            if let pendingRemoval {
                Button(L10n.text("action.delete"), role: .destructive) { remove(pendingRemoval) }
            }
        } message: { Text(L10n.text("local_audio.remove_hint")) }
        .onDisappear { importTask?.cancel() }
    }

    private func remove(_ entry: LocalAudioEntry) {
        pendingRemoval = nil
        Task {
            do {
                let id = entry.track(in: library.directory).id
                for index in environment.player.queue.indices.reversed() where environment.player.queue[index].id == id {
                    environment.player.removeFromQueue(at: index)
                }
                try await library.remove(entry)
            } catch { library.errorMessage = error.localizedDescription }
        }
    }
}

/// The form edits a value-type draft. Cancelling or swiping it away never
/// changes the library or the currently playing queue.
private struct LocalAudioMetadataEditorView: View {
    @Environment(\.dismiss) private var dismiss
    let entry: LocalAudioEntry
    let library: LocalAudioLibrary
    @State private var draft: LocalAudioMetadataDraft
    @State private var saveError: String?

    init(entry: LocalAudioEntry, library: LocalAudioLibrary) {
        self.entry = entry
        self.library = library
        _draft = State(initialValue: LocalAudioMetadataDraft(entry: entry))
    }

    private var validationError: String? {
        do {
            _ = try draft.validated()
            return nil
        } catch { return error.localizedDescription }
    }

    var body: some View {
        NavigationStack {
            AppForm {
                Section(L10n.text("title")) {
                    TextField(L10n.text("title"), text: $draft.title)
                        .textInputAutocapitalization(.words)
                        .accessibilityLabel(L10n.text("title"))
                }
                Section(L10n.text("artist")) {
                    TextField(L10n.text("artist"), text: $draft.artist)
                        .textInputAutocapitalization(.words)
                        .accessibilityLabel(L10n.text("artist"))
                }
                Section {
                    TextField(L10n.text("local_audio.metadata.optional_album"), text: $draft.album)
                        .textInputAutocapitalization(.words)
                        .accessibilityLabel(L10n.text("local_audio.metadata.optional_album"))
                } header: {
                    Text(L10n.text("album"))
                } footer: {
                    Text(L10n.text("local_audio.metadata.hint"))
                }
                if let validationError {
                    Section {
                        Text(validationError)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .background(ThemeBackground())
            .navigationTitle(L10n.text("local_audio.metadata.edit"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.text("action.cancel")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.text("action.save"), action: save)
                        .disabled(validationError != nil)
                }
            }
        }
        .alert(L10n.text("could_not_save"), isPresented: Binding(
            get: { saveError != nil }, set: { if !$0 { saveError = nil } }
        )) {
            Button(L10n.text("action.ok"), role: .cancel) {}
        } message: { Text(saveError ?? "") }
    }

    private func save() {
        do {
            try library.updateMetadata(id: entry.id, draft: draft)
            Haptics.selection()
            dismiss()
        } catch {
            saveError = error.localizedDescription
        }
    }
}
