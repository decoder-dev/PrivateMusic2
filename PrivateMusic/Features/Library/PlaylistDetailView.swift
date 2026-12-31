import SwiftUI

struct PlaylistDetailView: View {
    @Environment(AppEnvironment.self) private var environment
    @Environment(SessionStore.self) private var sessionStore
    @Environment(AppSettings.self) private var settings
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(AudioPlayer.self) private var player
    @Environment(\.dismiss) private var dismiss
    private let offlinePlaylists =
        OfflinePlaylistStore.shared
    @State private var playlist: Playlist
    @State private var showingEditor = false
    init(playlist: Playlist, loadedTracks: [Track]? = nil) {
        _playlist = State(initialValue: playlist)
        _model = State(initialValue: CollectionDetailTrackModel(loadedTracks: loadedTracks))
    }
    @State private var model = CollectionDetailTrackModel()
    @State private var showsNavTitle = false
    @State private var trackSearchQuery = ""
    @State private var trackSortOrder: LibraryTrackSortOrder = .library
    @State private var searchRetry = 0
    @State private var selection = CollectionDetailSelection()
    @State private var selectionMessage: String?
    @State private var showsDeleteConfirmation = false
    @State private var isDeletingPlaylist = false
    @State private var deleteErrorMessage: String?
    @State private var refreshErrorMessage: String?

    var body: some View {
        Group {
            if model.tracks.isEmpty && (!model.hasLoaded || model.isLoading) && !model.hasMorePages {
                ProgressView(L10n.text("loading_tracks"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let error = model.errorMessage, model.tracks.isEmpty, !model.hasMorePages {
                EmptyStateView(
                    title: "could_not_open_playlist",
                    systemImage: "wifi.exclamationmark",
                    description: error,
                    descriptionIsLocalizedKey: false,
                    actionTitle: "action.retry",
                    action: { Task { await load(force: true) } }
                )
            } else if model.hasLoaded && model.tracks.isEmpty && !model.hasMorePages {
                EmptyStateView(
                    title: playlist.title,
                    systemImage: "music.note",
                    description: "this_playlist_has_no_available_tracks",
                    titleIsLocalizedKey: false
                )
            } else {
                playlistList
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ThemeBackground())
        .searchable(
            text: $trackSearchQuery,
            placement: .navigationBarDrawer(displayMode: .always),
            prompt: L10n.text("collection.search.playlist")
        )
        .clearsMiniPlayer(includingWhenDockReservesSpace: true)
        .onChange(of: trackSearchQuery) { _, _ in selection.clear() }
        .onChange(of: trackSortOrder) { _, _ in selection.clear() }
        .onChange(of: sessionStore.accountRevision) { _, _ in selection.clear() }
        .onChange(of: model.revision) { _, _ in selection.clear() }
        .onDisappear { selection.clear() }
        .alert(
            L10n.text("collection.selection.queue"),
            isPresented: Binding(
                get: { selectionMessage != nil },
                set: { if !$0 { selectionMessage = nil } }
            )
        ) {
            Button(L10n.text("action.ok"), role: .cancel) {}
        } message: {
            Text(selectionMessage ?? "")
        }
        .collapsingInlineNavigationTitle(
            playlist.title,
            isVisible: $showsNavTitle
        )
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if selection.isActive {
                    CollectionDetailSelectionMenu(
                        selection: $selection, displayedTracks: visibleTracks,
                        showMessage: { selectionMessage = $0 }
                    )
                    Button(L10n.text("done")) { selection.clear() }
                } else {
                    if !visibleTracks.isEmpty {
                        Button(L10n.text("select")) {
                            selection.begin(accountRevision: sessionStore.accountRevision)
                            Haptics.selection()
                        }
                    }
                    if OfflineDownloadsFeature.showsControls,
                       !model.tracks.isEmpty {
                        offlineButton
                    }
                    if canManagePlaylist {
                        Menu {
                            if isOwnedPlaylist {
                                Button { showingEditor = true } label: {
                                    Label(L10n.text("edit_playlist"), systemImage: "pencil")
                                }
                            }
                            Button(
                                role: .destructive,
                                action: { showsDeleteConfirmation = true }
                            ) {
                                Label(
                                    deleteActionTitle,
                                    systemImage: "trash"
                                )
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                        .disabled(isDeletingPlaylist)
                        .accessibilityLabel(L10n.text("playlist_actions"))
                    }
                }
            }
        }
        .sheet(isPresented: $showingEditor) {
            PlaylistEditorView(playlist: playlist) { Task { await refreshMetadata() } }
        }
        .confirmationDialog(
            deleteConfirmationTitle,
            isPresented: $showsDeleteConfirmation,
            titleVisibility: .visible
        ) {
            Button(deleteActionTitle, role: .destructive) {
                Task { await deletePlaylist() }
            }
            Button(L10n.text("action.cancel"), role: .cancel) {}
        } message: {
            Text(deleteConfirmationMessage)
        }
        .alert(
            L10n.text("couldn_t_update_playlist"),
            isPresented: Binding(
                get: { refreshErrorMessage != nil },
                set: { if !$0 { refreshErrorMessage = nil } }
            )
        ) {
            Button(L10n.text("action.ok"), role: .cancel) {}
        } message: {
            Text(refreshErrorMessage ?? "")
        }
        .alert(
            L10n.text("couldn_t_delete_playlist"),
            isPresented: Binding(
                get: { deleteErrorMessage != nil },
                set: { if !$0 { deleteErrorMessage = nil } }
            )
        ) {
            Button(L10n.text("action.ok"), role: .cancel) {}
        } message: {
            Text(deleteErrorMessage ?? "")
        }
        .task { await load() }
        .task(id: sessionStore.resolvedOfflineAccountID) {
            offlinePlaylists.configure(
                accountID: sessionStore.resolvedOfflineAccountID
            )
        }
        .refreshable { await load(force: true) }
    }

    private func refreshMetadata() async {
        do {
            let updated = try await environment.withAuthorizedToken { token in
                try await environment.musicService.playlistDetails(playlist, accessToken: token)
            }
            try Task.checkCancellation()
            playlist = updated
            await load(force: true)
        } catch {
            refreshErrorMessage = error.localizedDescription
        }
    }

    private var isOwnedPlaylist: Bool {
        playlist.ownerID == sessionStore.session?.userID
    }

    /// Owned playlists can be deleted; followed ones use the same VK method
    /// to leave the library.
    private var canManagePlaylist: Bool {
        sessionStore.accessToken != nil
    }

    private var deleteActionTitle: String {
        L10n.text(
            isOwnedPlaylist
                ? "remove_playlist"
                : "remove_from_library_2"
        )
    }

    private var deleteConfirmationTitle: String {
        L10n.text(
            isOwnedPlaylist
                ? "delete_playlist"
                : "remove_playlist_from_library"
        )
    }

    private var deleteConfirmationMessage: String {
        L10n.text(
            isOwnedPlaylist
                ? "the_playlist_will_be_deleted_from_vk_this_can_t_be_undone"
                : "the_playlist_will_leave_your_library_but_stay_with_its_owner"
        )
    }

    private var isSearching: Bool {
        !CollectionDetailSearchPolicy.normalized(trackSearchQuery).isEmpty
    }

    private var displayPolicy: CollectionDetailDisplayPolicy {
        CollectionDetailDisplayPolicy(query: trackSearchQuery, sortOrder: trackSortOrder)
    }

    private var visibleTracks: [Track] {
        displayPolicy.visibleTracks(in: model.tracks)
    }

    private var searchRequest: CollectionDetailSearchRequest {
        CollectionDetailSearchRequest(
            display: displayPolicy,
            revision: model.revision,
            retry: searchRetry
        )
    }

    /// A filtered queue is still from this collection, but is not the whole
    /// playlist/album; clearing the query lets the header start the full list.
    private var searchQueueSource: QueueSource {
        guard isSearching else { return currentSource }
        return .playlist(title: L10n.format("collection.search.queue", playlist.title))
    }

    private func retrySearchOrPage() {
        if displayPolicy.requiresAllPages {
            searchRetry += 1
        } else {
            Task { await loadMore() }
        }
    }

    private var playlistList: some View {
        let results = visibleTracks
        let source = searchQueueSource
        let allowsContinuation = displayPolicy.allowsContinuation
        return List {
            if !isSearching && !selection.isActive {
                Section {
                    playlistHeader
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 6, leading: PremiumLayout.screenPadding,
                                                 bottom: 6, trailing: PremiumLayout.screenPadding))
                        .listRowSeparator(.hidden)
                }
            }
            if !selection.isActive && (!results.isEmpty || trackSortOrder != .library) {
                CollectionDetailSortMenu(order: $trackSortOrder)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 6, leading: PremiumLayout.screenPadding,
                                             bottom: 6, trailing: PremiumLayout.screenPadding))
                    .listRowSeparator(.hidden)
            }
            if trackSortOrder != .library && model.hasMorePages {
                Text(L10n.text("collection.sort.partial"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 6, leading: PremiumLayout.screenPadding,
                                             bottom: 6, trailing: PremiumLayout.screenPadding))
                    .listRowSeparator(.hidden)
            }
            ForEach(results) { track in
                Group {
                    if selection.isActive {
                        CollectionSelectableTrackRow(
                            track: track, isSelected: selection.contains(track)
                        ) {
                            selection.toggle(track)
                            Haptics.selection()
                        }
                    } else {
                        TrackRow(
                            track: track,
                            queue: results,
                            source: source,
                            allowsContinuation: allowsContinuation
                        )
                        .swipeActions(edge: .trailing) {
                            if playlist.ownerID
                                == sessionStore.session?.userID {
                                Button(role: .destructive) {
                                    Task {
                                        await remove(track)
                                    }
                                } label: {
                                    Label(L10n.text("remove"), systemImage: "minus")
                                }
                            }
                        }
                    }
                }
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 6, leading: PremiumLayout.screenPadding,
                                         bottom: 6, trailing: PremiumLayout.screenPadding))
                .onAppear {
                    guard !displayPolicy.requiresAllPages, model.paginationErrorMessage == nil,
                          track.id == model.tracks.last?.id else {
                        return
                    }
                    Task { await loadMore() }
                }
            }
            if model.isLoading || model.isLoadingMore || model.hasMorePages
                || model.errorMessage != nil || model.paginationErrorMessage != nil
                || (isSearching && results.isEmpty) {
                CollectionDetailSearchFooter(
                    model: model,
                    isSearching: displayPolicy.requiresAllPages,
                    resultsAreEmpty: results.isEmpty,
                    searchingTitle: isSearching ? "collection.search.scanning.playlist" : "collection.sort.scanning",
                    loadMore: retrySearchOrPage,
                    retryPage: retrySearchOrPage,
                    reload: { Task { await load(force: true) } }
                )
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 6, leading: PremiumLayout.screenPadding,
                                         bottom: 6, trailing: PremiumLayout.screenPadding))
                .listRowSeparator(.hidden)
            }
        }
        .listStyle(.plain)
        .contentMargins(.top, 0, for: .scrollContent)
        .scrollContentBackground(.hidden)
        .scrollDismissesKeyboard(.interactively)
        .task(id: searchRequest) {
            guard displayPolicy.requiresAllPages, sessionStore.accessToken != nil else { return }
            await model.loadAllForSearch(operation: trackPage)
        }
    }

    private var playlistHeader: some View {
        VStack(spacing: 14) {
            PlaylistArtworkView(playlist: playlist, size: 190)
                .shadow(color: .black.opacity(0.22), radius: 16, y: 8)
            VStack(spacing: 5) {
                Text(playlist.title)
                    .font(.title2.weight(.bold))
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .heroTitleScrollAnchor()
                Label(
                    L10n.format(
                        "imported_from_0",
                        playlist.source.title
                    ),
                    systemImage: "arrow.down.circle"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                Text(L10n.trackCount(playlist.count))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if OfflineDownloadsFeature.showsControls,
                   let record = offlinePlaylists.record(for: playlist) {
                    let status = OfflinePlaylistStatus.status(for: record)
                    if status.isActive {
                        VStack(spacing: 3) {
                            if let progress = status.progress {
                                ProgressView(value: progress)
                                    .frame(width: 120)
                            }
                            if let statusText = status.localizedText?
                                .trimmingCharacters(in: .whitespacesAndNewlines),
                               !statusText.isEmpty {
                                Text(statusText)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        .padding(.top, 2)
                    }
                }
            }
            headerActions
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
    }

    @ViewBuilder
    private var headerActions: some View {
        if dynamicTypeSize.isAccessibilitySize || ContrastPolicy.flattensCustomGlass(
            reduceTransparency: reduceTransparency, increaseContrast: colorSchemeContrast == .increased,
            prefersClassicChrome: settings.classicChrome
        ) {
            verticalHeaderActions
        } else {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    listenButton.frame(minWidth: 152)
                    secondaryHeaderActions
                }
                verticalHeaderActions
            }
        }
    }

    private var verticalHeaderActions: some View {
        VStack(spacing: 12) {
            listenButton
            secondaryHeaderActions
        }
    }

    private var secondaryHeaderActions: some View {
        HStack(spacing: 12) {
                shuffleButton
            }
    }

    /// Keep the playback icon and title together as the available width changes.
    private var listenButtonLabel: some View {
        HStack(spacing: 8) {
            Image(systemName: listenAction.systemImage).accessibilityHidden(true)
            Text(L10n.text(listenAction == .pause ? "pause_2" : "listen"))
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.headline)
        .frame(maxWidth: .infinity, minHeight: PremiumLayout.minimumTapTarget)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var listenButton: some View {
        if #available(iOS 26.0, *), !ContrastPolicy.flattensCustomGlass(
            reduceTransparency: reduceTransparency, increaseContrast: colorSchemeContrast == .increased,
            prefersClassicChrome: settings.classicChrome
        ) {
            Button(action: toggleListen) {
                listenButtonLabel
            }
            .buttonStyle(.glassProminent)
            .tint(settings.accent)
            .disabled(model.tracks.isEmpty)
        } else {
            Button(action: toggleListen) {
                listenButtonLabel
            }
            .buttonStyle(PremiumProminentButtonStyle())
            .tint(settings.accent)
            .disabled(model.tracks.isEmpty)
        }
    }

    private var shuffleButton: some View {
        Button(action: shufflePlaylist) {
            Image(systemName: "shuffle")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(settings.accent)
                .frame(width: 46, height: 46)
                .contentShape(Circle())
                .adaptiveGlass(in: Circle(), interactive: true)
        }
        .buttonStyle(.borderless)
        .disabled(model.tracks.isEmpty)
        .accessibilityLabel(L10n.text("shuffle"))
    }

    private var currentSource: QueueSource {
        let title = trackSortOrder == .library
            ? playlist.title
            : L10n.format("collection.sort.queue", playlist.title, displayPolicy.sortTitle)
        return .playlist(title: title)
    }

    private var listenAction: QueueSourcePlaybackAction {
        QueueSourcePlaybackAction.resolve(
            target: currentSource,
            isPlaying: player.isPlaying,
            queueSource: player.queueSource
        )
    }

    private func toggleListen() {
        switch listenAction {
        case .start:
            playPlaylist()
        case .resume:
            environment.player.resume()
        case .pause:
            environment.player.pause()
        }
    }

    private func playPlaylist() {
        let tracks = visibleTracks
        guard let first = tracks.first else { return }
        environment.player.play(
            first,
            in: tracks,
            source: currentSource,
            allowsContinuation: displayPolicy.allowsContinuation
        )
    }

    private func shufflePlaylist() {
        environment.player.playShuffled(
            in: visibleTracks,
            source: currentSource,
            allowsContinuation: displayPolicy.allowsContinuation
        )
    }

    private enum OfflineButtonState {
        case active
        case downloaded
        case needsDownload
    }

    /// Defect 5: derived from the playlist status AND the real track files,
    /// never from stale metadata alone. If files were deleted locally the
    /// button flips back to download even when the record still says
    /// `.available`.
    private var offlineButtonState: OfflineButtonState {
        guard let record = offlinePlaylists.record(for: playlist) else {
            return .needsDownload
        }
        if OfflinePlaylistStatus.status(for: record).isActive {
            return .active
        }
        if record.state == .available || record.state == .partial {
            let missing = record.tracks.contains {
                !environment.offlineStore.contains($0)
            }
            return missing ? .needsDownload : .downloaded
        }
        return .needsDownload
    }

    @ViewBuilder
    private var offlineButton: some View {
        switch offlineButtonState {
        case .active:
            Button {
                offlinePlaylists.cancelDownload(for: playlist)
            } label: {
                Label(L10n.text("cancel_download"), systemImage: "xmark.circle")
            }
        case .downloaded:
            Menu {
                Button(role: .destructive) {
                    offlinePlaylists.remove(playlist)
                } label: {
                    Label(L10n.text("remove_playlist"), systemImage: "trash")
                }
            } label: {
                Image(systemName: "arrow.down.circle.fill")
            }
        case .needsDownload:
            Button {
                startOfflineDownload()
            } label: {
                Label(L10n.text("download_playlist"), systemImage: "arrow.down.circle")
            }
        }
    }

    private func startOfflineDownload() {
        guard sessionStore.accessToken != nil else { return }
        offlinePlaylists.startDownload(
            playlist: playlist,
            fetchPage: { offset in
                try await environment.withAuthorizedToken { token in
                    try await environment.musicService.playlistTracks(
                        playlist,
                        accessToken: token,
                        offset: offset,
                        count: 100
                    )
                }
            },
            downloadTrack: { track in
                try await environment.downloadForOffline(track)
            }
        )
    }

    private func remove(_ track: Track) async {
        guard sessionStore.accessToken != nil else { return }
        let removed = await model.remove(track) {
            try await environment.withAuthorizedToken { token in
                try await environment.musicService.remove(
                    track, from: playlist, accessToken: token
                )
            }
        }
        if removed { MusicLibraryEvents.postPlaylistsChanged() }
    }

    private func deletePlaylist() async {
        guard !isDeletingPlaylist,
              sessionStore.accessToken != nil else { return }
        isDeletingPlaylist = true
        defer { isDeletingPlaylist = false }
        do {
            try await environment.withAuthorizedToken { token in
                try await environment.musicService.deletePlaylist(
                    playlist,
                    accessToken: token
                )
            }
            offlinePlaylists.remove(playlist)
            MusicLibraryEvents.postPlaylistsChanged(removed: playlist)
            Haptics.success()
            dismiss()
        } catch is CancellationError {
            return
        } catch {
            deleteErrorMessage = error.localizedDescription
            Haptics.error()
        }
    }

    private func load(force: Bool = false) async {
        guard sessionStore.accessToken != nil else { return }
        await model.load(force: force) {
            try await environment.withAuthorizedToken { token in
                try await environment.musicService.playlistTracks(
                    playlist,
                    accessToken: token,
                    offset: 0,
                    count: 100
                )
            }
        }
    }

    private func loadMore() async {
        guard sessionStore.accessToken != nil else { return }
        await model.loadMore(operation: trackPage)
    }

    private func trackPage(offset: Int) async throws -> MusicPage<Track> {
        try await environment.withAuthorizedToken { token in
            try await environment.musicService.playlistTracks(
                playlist, accessToken: token, offset: offset, count: 100
            )
        }
    }
}
