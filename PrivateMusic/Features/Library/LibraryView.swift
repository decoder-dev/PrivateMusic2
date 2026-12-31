import SwiftUI

enum LibrarySection: String, CaseIterable {
    case all, tracks, playlists, albums

    var title: String { L10n.text(self == .all ? "library.filter.all" : "library.\(rawValue)") }
}

struct LibraryView: View {
    @Environment(AppEnvironment.self) private var environment
    @Environment(SessionStore.self) private var sessionStore
    /// Highlight only: observing `AudioPlayer` would rebuild the library
    /// list on every buffering / duration tick. Actions go through
    /// `environment.player`.
    @Environment(PlaybackHighlightModel.self) private var highlight
    @Environment(LikedAlbumsStore.self) private var likedAlbumsStore
    @Environment(OfflineTrackStore.self) private var offlineStore
    @Environment(AppSettings.self) private var settings
    @Environment(NetworkMonitor.self) private var networkMonitor
    @Environment(MainTabScrollCoordinator.self) private var scrollCoordinator
    @Environment(PinnedMixStore.self) private var pinnedMixStore
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    /// Reserve two title lines and a metadata line for every collection.
    /// Accessibility sizes grow the shelf instead of clipping the titles.
    @ScaledMetric(relativeTo: .subheadline) private var shelfCaptionHeight: CGFloat = 60
    private let offlinePlaylists =
        OfflinePlaylistStore.shared
    @State private var tracks = TrackCollectionViewModel(source: .library)
    @State private var playlists = PlaylistLibraryViewModel()
    @State private var trackSearchQuery = ""
    @State private var trackSortOrder: LibraryTrackSortOrder = .library
    @State private var downloadedOnly = false
    @State private var trackSelection = LibraryTrackSelection()
    @State private var selectionQueueMessage: String?
    @State private var pendingTrackDownload: PendingTrackDownload?
    @State private var showsSelectedDownloadJob = false
    @State private var section: LibrarySection
    @AppStorage("library.collectionGrid") private var collectionGrid = true

    @State private var showingEditor = false
    @State private var showingUpload = false
    @State private var showingImport = false
    @State private var pendingCellularDownload: Track?
    @State private var sharingTrack: Track?
    @State private var loadingPlayAlbumID: String?
    @State private var loadingPlayPlaylistID: Playlist.ID?
    @State private var shelfPlaybackTask: Task<Void, Never>?
    @State private var playbackErrorMessage: String?
    @State private var playlistPendingDeletion: Playlist?
    @State private var playlistDeleteErrorMessage: String?
    /// Row `onAppear` fires in bursts while scrolling. Holding the in-flight
    /// page request keeps a burst from queueing a dozen identical loads.
    @State private var paginationTask: Task<Void, Never>?
    @State private var playlistPaginationTask: Task<Void, Never>?
    @State private var addedTrackReloadTask: Task<Void, Never>?
    /// Tracks just removed from the library, offered for a few seconds as one
    /// undo. Removing a second track must not make the first one permanent.
    @State private var removedTracks: [Track] = []
    @State private var undoDismissTask: Task<Void, Never>?
    @State private var undoErrorMessage: String?
    /// Observe width only, never the scroll offset. Flexible grid columns
    /// keep the content from expanding this measurement on narrow phones.
    @State private var containerWidth: CGFloat = 390

    private struct PendingTrackDownload {
        let context: LibraryTrackSelectionContext
        let ids: [String]
    }

    init(section: LibrarySection = .all, playlistModel: PlaylistLibraryViewModel? = nil) {
        _section = State(initialValue: section)
        _playlists = State(initialValue: playlistModel ?? PlaylistLibraryViewModel())
    }

    var body: some View {
        ScrollViewReader { proxy in
            let shelfWidth = containerWidth
            // One projection feeds row identity, the selected count and all
            // actions; observing player progress is unnecessary.
            let visible = searchesTracks ? filteredTracks : []
            let selecting = isSelectingTracks
            ScrollView {
                // Section gaps are per-section padding rather than stack
                // spacing: the track rows share this stack (a nested lazy
                // stack recycles them out of order), so stack spacing would
                // also push every row and divider 24pt apart.
                LazyVStack(alignment: .leading, spacing: 0) {
                    libraryFilters
                        .librarySectionSpacing()
                    if section == .all {
                        pinnedCollectionsSection.disabled(selecting)
                        listenLaterSection.disabled(selecting)
                    }
                    // Storage is an overview action. Collection filters and
                    // search should open directly on their matching content.
                    if section == .all, normalizedTrackQuery.isEmpty,
                       !environment.isShareSessionActive {
                        OfflineLibrarySummary().librarySectionSpacing()
                        NavigationLink { LocalAudioLibraryView() } label: {
                            Label(L10n.text("local_audio.title"), systemImage: "folder")
                                .font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, 12)
                        }
                        .buttonStyle(.plain)
                        .librarySectionSpacing()
                    }
                    if section == .playlists || section == .albums {
                        collectionResults(width: shelfWidth)
                    }

                    if section == .all {
                        if playlists.isLoading && playlists.playlists.isEmpty {
                            playlistSkeleton(width: shelfWidth)
                                .librarySectionSpacing()
                        } else if !playlists.playlists.isEmpty,
                                  !shelfPlaylists.isEmpty {
                            playlistShelf(width: shelfWidth)
                                .disabled(selecting)
                                .librarySectionSpacing()
                        }
                        if !likedAlbumsStore.albums.isEmpty {
                            albumShelf(width: shelfWidth)
                                .disabled(selecting)
                                .librarySectionSpacing()
                        }

                    }

                    if section == .all || section == .tracks {
                        HStack(spacing: 12) {
                            Text(L10n.text("library.tracks"))
                                .font(BubbleType.section)
                            Spacer()
                            Text("\(trackDisplayPolicy.requiresAllPages ? visible.count : tracks.totalCount)")
                                .font(.subheadline.monospacedDigit())
                                .foregroundStyle(.secondary)
                            if !selecting {
                                shuffleLibraryButton(isEmpty: visible.isEmpty)
                            }
                        }
                        .padding(.bottom, LibraryShelfMetrics.headerSpacing)

                        libraryTrackSelectionOptions(visible: visible)
                        if isLibraryDisplayIncomplete && !tracks.tracks.isEmpty {
                            Text(L10n.format("library.track_scope.partial", tracks.tracks.count, tracks.totalCount))
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .padding(.bottom, 8)
                        }

                        if tracks.isLoading && tracks.tracks.isEmpty {
                            trackSkeleton
                        } else if let error = tracks.errorMessage,
                                  tracks.tracks.isEmpty {
                            VStack(spacing: 14) {
                                EmptyStateView(
                                    title: "could_not_load_tracks",
                                    systemImage: "wifi.exclamationmark",
                                    description: error,
                                    descriptionIsLocalizedKey: false
                                )
                                Button(L10n.text("action.retry")) {
                                    Task { await loadTracks(force: true) }
                                }
                                .buttonStyle(PremiumProminentButtonStyle())
                            }
                            .frame(minHeight: 260)
                        } else if tracks.tracks.isEmpty && !isSearchingLibrary {
                            EmptyStateView(
                                title: "your_library_is_empty",
                                systemImage: "music.note",
                                description: "tracks_added_to_your_vk_library_will_appear_here"
                            )
                            .frame(minHeight: 260)
                        } else if visible.isEmpty && isSearchingLibrary {
                            ProgressView(L10n.text(trackDisplayPolicy.query.isEmpty ? "library.track_scope.loading" : "searching"))
                                .frame(maxWidth: .infinity, minHeight: 220)
                        } else if visible.isEmpty && tracks.errorMessage == nil {
                            EmptyStateView(
                                title: trackDisplayPolicy.downloadedOnly ? "library.track_filter.no_offline" : "no_results",
                                systemImage: trackDisplayPolicy.downloadedOnly ? "arrow.down.circle" : "magnifyingglass",
                                description: trackDisplayPolicy.downloadedOnly
                                    ? "library.track_filter.empty_hint" : "try_changing_your_query"
                            )
                            .frame(minHeight: 220)
                        } else {
                            // Keep tracks in the same LazyVStack as the shelves —
                            // a nested LazyVStack inside ScrollView recycles rows
                            // out of order and looks like a scrambled library.
                            ForEach(
                                Array(visible.enumerated()),
                                id: \.element.id
                            ) { index, track in
                                libraryRow(
                                    track,
                                    selecting: selecting,
                                    selected: selecting && trackSelection.selectedIDs.contains(track.id)
                                )
                                    .onAppear {
                                        loadMoreIfNeeded(after: track)
                                    }
                                if index < visible.count - 1 {
                                    Divider().padding(.leading, 66)
                                }
                            }
                        }
                        if let error = tracks.errorMessage, !tracks.tracks.isEmpty {
                            VStack(spacing: 10) {
                                Text(error)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                Button(L10n.text("action.retry")) {
                                    Task {
                                        if tracks.nextPageOffset == nil {
                                            await loadTracks(force: true)
                                        }
                                        if trackDisplayPolicy.requiresAllPages {
                                            await searchRemainingLibrary()
                                        } else {
                                            await loadNextTrackPage()
                                        }
                                    }
                                }
                                .buttonStyle(.bordered)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 16)
                        } else if !visible.isEmpty && isSearchingLibrary {
                            ProgressView(L10n.text(trackDisplayPolicy.query.isEmpty ? "library.track_scope.loading" : "searching"))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 16)
                        } else if !trackDisplayPolicy.requiresAllPages,
                                  tracks.nextPageOffset != nil {
                            // Returning to VK order can leave the final row
                            // onscreen without firing its onAppear again.
                            Button(L10n.text("library.track_scope.more")) {
                                Task { await loadNextTrackPage() }
                            }
                            .buttonStyle(.bordered)
                            .disabled(tracks.isLoading || tracks.isLoadingMore || sessionStore.accessToken == nil)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 16)
                        }
                    }
                }
                .id(MainTabScrollDestination.library)
                .padding(.horizontal, PremiumLayout.screenPadding)
                // The always-visible search drawer sits directly above the
                // first section — without this the playlist shelf is jammed
                // under the header.
                .padding(.top, LibraryShelfMetrics.contentTopPadding)
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(spacing: 0) {
                    if selecting {
                        libraryTrackSelectionBar(visible: visible)
                            .padding(.horizontal, PremiumLayout.screenPadding)
                            .padding(.top, 8)
                            .background(.regularMaterial)
                    }
                    if !removedTracks.isEmpty {
                        UndoBanner(
                            message: removedTracks.count > 1
                                ? "\(L10n.text("library.removed_toast")) · \(removedTracks.count)"
                                : L10n.text("library.removed_toast"),
                            actionTitle: L10n.text("action.undo"),
                            onUndo: undoRemoval
                        )
                    }
                }
            }
            .softBottomScrollEdge()
            .clearsMiniPlayer()
            .onGeometryChange(for: CGFloat.self) { geometry in
                geometry.size.width.rounded()
            } action: { width in
                if width > 0, abs(width - containerWidth) >= 1 {
                    containerWidth = width
                }
            }
            .onChange(of: scrollCoordinator.request) { _, request in
                guard request?.destination == .library else { return }
                proxy.scrollTo(MainTabScrollDestination.library, anchor: .top)
            }
            .onChange(of: selecting ? visible.map(\.id) : []) { _, ids in
                trackSelection.retainVisible(ids, in: selectionContext)
            }
        }
        .background(ThemeBackground())
        .navigationTitle(L10n.text("tab.library"))
        .navigationBarTitleDisplayMode(.inline)
        .searchable(
            text: $trackSearchQuery,
            placement: .navigationBarDrawer(displayMode: .always),
            prompt: L10n.text(section == .playlists || section == .albums ? "library.search.collections" : "track_or_artist")
        )
        .trackShareSheet(track: $sharingTrack)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Group {
                    if OfflineDownloadsFeature.showsControls,
                       !environment.isShareSessionActive,
                       section != .all || !normalizedTrackQuery.isEmpty {
                        NavigationLink {
                            OfflineDownloadsView()
                        } label: {
                            Image(systemName: "arrow.down.circle")
                                .frame(width: 28, height: 28)
                                .overlay(alignment: .topTrailing) {
                                    if isOfflineActivityActive {
                                        ProgressView()
                                            .controlSize(.mini)
                                    } else if offlineStore
                                        .downloadedTrackCount > 0 {
                                        Text(
                                            "\(min(validDownloadCount, 99))"
                                        )
                                        // dynamic-type-exempt: 9pt badge on a 28pt icon
                                        .font(.system(size: 9, weight: .bold))
                                        .foregroundStyle(settings.onAccent)
                                        .padding(.horizontal, 3)
                                        .padding(.vertical, 1)
                                        .background(
                                            Capsule()
                                                .fill(settings.accent)
                                        )
                                    }
                                }
                        }
                        .accessibilityLabel(L10n.text("downloads"))
                    }
                    NavigationLink {
                        ListeningHistoryView()
                    } label: {
                        Image(systemName: "clock.arrow.circlepath")
                    }
                    .accessibilityLabel(L10n.text("listening_history"))
                    Menu {
                        NavigationLink { LocalAudioLibraryView() } label: {
                            Label(L10n.text("local_audio.title"), systemImage: "folder")
                        }
                        Button { showingEditor = true } label: {
                            Label(L10n.text("new_playlist"), systemImage: "plus")
                        }
                        NavigationLink { FriendsMusicView() } label: {
                            Label(L10n.text("features.friends"), systemImage: "person.2")
                        }
                        if !environment.isShareSessionActive {
                            Button { showingUpload = true } label: {
                                Label(L10n.text("features.upload.title"), systemImage: "square.and.arrow.up")
                            }
                            Button { showingImport = true } label: {
                                Label(L10n.text("playlist_import.title"), systemImage: "square.and.arrow.down.on.square")
                            }
                            if OfflineDownloadsFeature.isEnabled {
                                NavigationLink { LibraryDownloadView() } label: {
                                    Label(L10n.text("features.download.title"), systemImage: "arrow.down.to.line")
                                }
                            }
                        }
                    } label: { Image(systemName: "plus.circle") }
                    .accessibilityLabel(L10n.text("features.library.actions"))
                }
                .tint(.primary)
            }
        }
        .sheet(isPresented: $showingUpload) {
            AudioUploadView { Task { await load(force: true) } }
        }
        .sheet(isPresented: $showingImport) {
            PlaylistImportView { Task { await load(force: true) } }
        }
        .sheet(isPresented: $showingEditor) {
            PlaylistEditorView(playlist: nil) {
                Task { await load(force: true) }
            }
        }
        .alert(
            L10n.text("download_over_cellular"),
            isPresented: Binding(
                get: { pendingCellularDownload != nil },
                set: { if !$0 { pendingCellularDownload = nil } }
            )
        ) {
            Button(L10n.text("download_2")) {
                if let track = pendingCellularDownload {
                    pendingCellularDownload = nil
                    performDownload(track)
                }
            }
            Button(L10n.text("action.cancel"), role: .cancel) {
                pendingCellularDownload = nil
            }
        } message: {
            Text(
                L10n.text("you_are_on_a_cellular_network_downloading_may_use_mobile_data")
            )
        }
        .alert(L10n.text("could_not_undo_removal"),
            isPresented: Binding(
                get: { undoErrorMessage != nil },
                set: { if !$0 { undoErrorMessage = nil } }
            )
        ) {
            Button(L10n.text("action.ok"), role: .cancel) {}
        } message: {
            Text(undoErrorMessage ?? "")
        }
        .alert(L10n.text("could_not_start_playback"),
            isPresented: Binding(
                get: { playbackErrorMessage != nil },
                set: { if !$0 { playbackErrorMessage = nil } }
            )
        ) {
            Button(L10n.text("action.ok"), role: .cancel) {}
        } message: {
            Text(playbackErrorMessage ?? "")
        }
        .alert(
            L10n.text("library.track_selection.actions"),
            isPresented: Binding(
                get: { selectionQueueMessage != nil },
                set: { if !$0 { selectionQueueMessage = nil } }
            )
        ) {
            Button(L10n.text("action.ok"), role: .cancel) {}
        } message: {
            Text(selectionQueueMessage ?? "")
        }
        .confirmationDialog(
            L10n.text("features.download.selection.title"),
            isPresented: Binding(
                get: { pendingTrackDownload != nil },
                set: { if !$0 { pendingTrackDownload = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingTrackDownload
        ) { request in
            Button(L10n.text("features.download.selection.prepare")) {
                confirmSelectedDownload(request)
            }
        } message: { request in
            Text(L10n.format("features.download.selection.confirm", request.ids.count))
        }
        .navigationDestination(isPresented: $showsSelectedDownloadJob) {
            LibraryDownloadView()
        }
        .onChange(of: selectionContext) { _, context in
            trackSelection.dismissIfChanged(to: context)
            selectionQueueMessage = nil
            pendingTrackDownload = nil
        }
        .task(id: sessionStore.accessToken) {
            await load(force: true)
        }
        .task(id: LibraryTrackDisplayRequest(
            policy: searchesTracks ? trackDisplayPolicy : LibraryTrackDisplayPolicy(),
            revision: tracks.revision
        )) {
            guard searchesTracks, trackDisplayPolicy.requiresAllPages, sessionStore.accessToken != nil else { return }
            do { try await Task.sleep(for: .milliseconds(300)) }
            catch { return }
            await searchRemainingLibrary()
        }
        .refreshable { await load(force: true) }
        .onDisappear {
            trackSelection.end()
            selectionQueueMessage = nil
            pendingTrackDownload = nil
            shelfPlaybackTask?.cancel()
            paginationTask?.cancel()
            playlistPaginationTask?.cancel()
            addedTrackReloadTask?.cancel()
        }
        .onReceive(
            NotificationCenter.default.publisher(
                for: MusicLibraryEvents.didAddTrack
            )
        ) { notification in
            guard let track = notification.userInfo?[
                MusicLibraryEvents.trackKey
            ] as? Track else {
                return
            }
            tracks.insertAdded(track)
            libraryStore.markAdded(source: track, stored: track)
            // Adding several tracks in a row posts several notifications.
            // Coalesce them into one reload instead of one per track.
            addedTrackReloadTask?.cancel()
            addedTrackReloadTask = Task {
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled else { return }
                await loadTracks(force: true)
            }
        }
        .onReceive(
            NotificationCenter.default.publisher(
                for: MusicLibraryEvents.didRemoveTrack
            )
        ) { notification in
            guard let track = notification.userInfo?[
                MusicLibraryEvents.trackKey
            ] as? Track else {
                return
            }
            tracks.removeLocally(track)
            libraryStore.markRemoved(track)
        }
        .onReceive(
            NotificationCenter.default.publisher(for: .likedAlbumsDidChange)
        ) { _ in
            Task { await loadAlbums() }
        }
        .onReceive(
            NotificationCenter.default.publisher(
                for: MusicLibraryEvents.didChangePlaylists
            )
        ) { notification in
            if let playlist = notification.userInfo?[
                MusicLibraryEvents.playlistKey
            ] as? Playlist {
                playlists.removeLocally(playlist)
            }
            Task { await reloadPlaylists(force: true) }
        }
        .confirmationDialog(
            playlistDeleteConfirmationTitle,
            isPresented: Binding(
                get: { playlistPendingDeletion != nil },
                set: { if !$0 { playlistPendingDeletion = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let playlist = playlistPendingDeletion {
                Button(
                    playlistDeleteActionTitle(for: playlist),
                    role: .destructive
                ) {
                    Task { await deletePlaylist(playlist) }
                }
            }
            Button(L10n.text("action.cancel"), role: .cancel) {
                playlistPendingDeletion = nil
            }
        } message: {
            if let playlist = playlistPendingDeletion {
                Text(playlistDeleteConfirmationMessage(for: playlist))
            }
        }
        .alert(
            L10n.text("couldn_t_delete_playlist"),
            isPresented: Binding(
                get: { playlistDeleteErrorMessage != nil },
                set: { if !$0 { playlistDeleteErrorMessage = nil } }
            )
        ) {
            Button(L10n.text("action.ok"), role: .cancel) {}
        } message: {
            Text(playlistDeleteErrorMessage ?? "")
        }
    }

    private var pins: PinnedCollectionsStore { environment.pinnedCollectionsStore }

    @ViewBuilder
    private func pinButton(_ identity: String) -> some View {
        Button {
            if let playlist = shelfPlaylists.first(where: { PinnedCollectionsStore.playlistKey($0) == identity })
                ?? pins.playlistSnapshots.first(where: { PinnedCollectionsStore.playlistKey($0) == identity }) {
                pins.toggle(playlist: playlist)
            } else if let album = likedAlbumsStore.albums.first(where: { PinnedCollectionsStore.albumKey($0) == identity })
                ?? pins.albumSnapshots.first(where: { PinnedCollectionsStore.albumKey($0) == identity }) {
                pins.toggle(album: album)
            } else { pins.toggle(identity) }
        } label: {
            Label(L10n.text(pins.contains(identity) ? "collections.unpin" : "collections.pin"),
                  systemImage: pins.contains(identity) ? "pin.slash" : "pin")
        }
        .disabled(!pins.contains(identity) && pins.identities.count >= PinnedCollectionsStore.limit)
        if !pins.contains(identity) && pins.identities.count >= PinnedCollectionsStore.limit {
            Text(L10n.text("collections.pin_limit"))
        }
    }

    @ViewBuilder
    private var pinnedCollectionsSection: some View {
        let allPlaylists = pins.availablePlaylists(shelfPlaylists)
        let allAlbums = pins.availableAlbums(likedAlbumsStore.albums)
        let pinnedPlaylists = pins.ordered(allPlaylists, identity: PinnedCollectionsStore.playlistKey)
            .filter { pins.contains(PinnedCollectionsStore.playlistKey($0)) }
        let pinnedAlbums = pins.ordered(allAlbums, identity: PinnedCollectionsStore.albumKey)
            .filter { pins.contains(PinnedCollectionsStore.albumKey($0)) }
        if !pinnedPlaylists.isEmpty || !pinnedAlbums.isEmpty {
            VStack(alignment: .leading, spacing: BubbleSpacing.xs) {
                Label(L10n.text("collections.pinned"), systemImage: "pin.fill").font(BubbleType.section)
                    .padding(.bottom, BubbleSpacing.xs)
                ForEach(pinnedPlaylists, id: \.libraryIdentity) { playlist in
                    NavigationLink { PlaylistDetailView(playlist: playlist) } label: {
                        collectionRow(title: playlist.title, subtitle: L10n.trackCount(playlist.count)) {
                            PlaylistArtworkView(playlist: playlist, size: 56)
                        }
                    }
                    .buttonStyle(PremiumPressStyle())
                    .contextMenu { pinButton(PinnedCollectionsStore.playlistKey(playlist)) }
                }
                ForEach(pinnedAlbums) { album in
                    NavigationLink { AlbumDetailView(album: album) } label: {
                        collectionRow(title: Album.isUsableTitle(album.title) ? album.title : L10n.text("album"), subtitle: album.artistText) {
                            AsyncArtwork(url: album.artworkURL, size: 56)
                        }
                    }
                    .buttonStyle(PremiumPressStyle())
                    .contextMenu { pinButton(PinnedCollectionsStore.albumKey(album)) }
                }
            }
            .librarySectionSpacing()
        }
    }

    private var libraryFilters: some View {
        AdaptiveCategoryPicker(items: LibrarySection.allCases, title: { $0.title },
                               label: L10n.text("tab.library"), selection: $section)
    }

    @ViewBuilder
    private func collectionResults(width: CGFloat) -> some View {
        let query = normalizedTrackQuery
        let visiblePlaylists = pins.ordered(pins.availablePlaylists(shelfPlaylists), identity: PinnedCollectionsStore.playlistKey).filter {
            query.isEmpty || $0.title.localizedCaseInsensitiveContains(query)
        }
        let visibleAlbums = pins.ordered(pins.availableAlbums(likedAlbumsStore.albums), identity: PinnedCollectionsStore.albumKey).filter {
            query.isEmpty || $0.title.localizedCaseInsensitiveContains(query)
                || $0.artistText.localizedCaseInsensitiveContains(query)
        }
        let isPlaylists = section == .playlists
        let count = isPlaylists ? visiblePlaylists.count : visibleAlbums.count
        HStack {
            Text(section.title).font(BubbleType.section)
            Spacer()
            if !dynamicTypeSize.isAccessibilitySize {
                Button { collectionGrid.toggle() } label: {
                    Image(systemName: collectionGrid ? "list.bullet" : "square.grid.2x2")
                        .frame(width: PremiumLayout.minimumTapTarget, height: PremiumLayout.minimumTapTarget)
                }
                .buttonStyle(PremiumPressStyle())
                .accessibilityLabel(L10n.text(collectionGrid ? "library.layout.list" : "library.layout.grid"))
            }
        }
        .padding(.bottom, LibraryShelfMetrics.headerSpacing)
        if count == 0 && !(isPlaylists && playlists.canLoadMore) {
            if isPlaylists && playlists.isLoading {
                ProgressView().frame(maxWidth: .infinity, minHeight: 180)
            } else if isPlaylists, let error = playlists.errorMessage {
                Text(error).font(.callout).foregroundStyle(.secondary)
                Button(L10n.text("action.retry")) { Task { await load(force: true) } }
                    .buttonStyle(PremiumSecondaryButtonStyle())
            } else {
                EmptyStateView(title: "no_results", systemImage: isPlaylists ? "music.note.list" : "square.stack",
                               description: "library.collections.empty")
                    .frame(minHeight: 220)
            }
        }
        if collectionGrid && !dynamicTypeSize.isAccessibilitySize {
            let edge = LibraryShelfMetrics.gridArtworkSize(for: width)
            let columns = Array(repeating: GridItem(.flexible(minimum: 0), spacing: LibraryShelfMetrics.cardSpacing,
                                                   alignment: .topLeading),
                                count: AdaptiveLayout.columnCount(for: width))
            LazyVGrid(columns: columns, alignment: .leading, spacing: BubbleSpacing.l) {
                if isPlaylists {
                    ForEach(Array(visiblePlaylists.enumerated()), id: \.element.libraryIdentity) { index, playlist in
                        playlistCard(playlist, index: index, isLast: index == visiblePlaylists.count - 1,
                                     width: width, artworkSize: edge)
                    }
                } else {
                    ForEach(visibleAlbums) { album in albumCard(album, width: width, artworkSize: edge) }
                }
            }
        } else if isPlaylists {
            ForEach(visiblePlaylists, id: \.libraryIdentity) { playlist in
                NavigationLink { PlaylistDetailView(playlist: playlist) } label: {
                    collectionRow(title: playlist.title, subtitle: L10n.trackCount(playlist.count)) {
                        PlaylistArtworkView(playlist: playlist, size: 56)
                    }
                }
                .buttonStyle(PremiumPressStyle())
                .contextMenu {
                    pinButton(PinnedCollectionsStore.playlistKey(playlist))
                    Button(role: .destructive) { playlistPendingDeletion = playlist } label: {
                        Label(playlistDeleteActionTitle(for: playlist), systemImage: "trash")
                    }
                }
                .onAppear { if playlist.libraryIdentity == visiblePlaylists.last?.libraryIdentity { loadMorePlaylistsIfNeeded() } }
            }
        } else {
            ForEach(visibleAlbums) { album in
                NavigationLink { AlbumDetailView(album: album) } label: {
                    collectionRow(title: Album.isUsableTitle(album.title) ? album.title : L10n.text("album"), subtitle: album.artistText) {
                        AsyncArtwork(url: album.artworkURL, size: 56)
                    }
                }
                .buttonStyle(PremiumPressStyle())
                .contextMenu { pinButton(PinnedCollectionsStore.albumKey(album)) }
            }
        }
        // A query can match only on a page not yet loaded. Offer pagination even
        // when filtering removed the last card that normally triggers it.
        if isPlaylists && playlists.canLoadMore {
            Button(L10n.text("library.collections.more")) { loadMorePlaylistsIfNeeded() }
                .buttonStyle(PremiumSecondaryButtonStyle())
                .padding(.top, BubbleSpacing.m)
        }
    }

    private func collectionRow<Artwork: View>(title: String, subtitle: String, @ViewBuilder artwork: () -> Artwork) -> some View {
        HStack(spacing: BubbleSpacing.m) {
            artwork()
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                Text(subtitle).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
        }
        .padding(.vertical, 8)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var listenLaterSection: some View {
        if let pin = pinnedMixStore.pin, !pin.tracks.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                Text(L10n.text("listen_later"))
                    .font(BubbleType.section)
                Button {
                    resumePinned(pin)
                } label: {
                    HStack(spacing: 14) {
                        AsyncArtwork(url: pin.artworkURL, size: 64)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(pin.mixTitle)
                                .font(.headline)
                                .foregroundStyle(.primary)
                                .lineLimit(2)
                                .fixedSize(horizontal: false, vertical: true)
                            Text(
                                L10n.format(
                                    "d0_tracks_resume",
                                    L10n.trackCount(pin.tracks.count)
                                )
                            )
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "play.fill")
                            .foregroundStyle(.primary)
                    }
                    .padding(12)
                    .background(
                        RoundedRectangle(
                            cornerRadius: PremiumLayout.cardRadius,
                            style: .continuous
                        )
                        .fill(.primary.opacity(0.06))
                    )
                }
                .buttonStyle(PremiumPressStyle())
                .contextMenu {
                    Button {
                        resumePinned(pin)
                    } label: {
                        Label(L10n.text("resume"), systemImage: "play.fill")
                    }
                    Button(role: .destructive) {
                        pinnedMixStore.clear()
                    } label: {
                        Label(L10n.text("remove"), systemImage: "bookmark.slash")
                    }
                }
            }
            .librarySectionSpacing()
        }
    }

    private func resumePinned(_ pin: PinnedMixSnapshot) {
        let mix = pin.mix
        let cursor = MixTrackContinuationCursor(mix: mix)
        environment.player.resumePinned(pin) {
            let more = try await environment.withAuthorizedToken { token in
                try await cursor.next(
                    accessToken: token,
                    musicService: environment.musicService
                )
            }
            return await MainActor.run {
                environment.continuationTracks(more)
            }
        }
    }

    /// Shuffles the visible track list and nothing else.
    ///
    /// `playShuffled` is a per-collection entry point: it leaves the
    /// player's shuffle control and the persisted preference alone, so the
    /// next tap on a row still queues Медиатека in the order it is shown.
    ///
    /// Spelled out with `Label` rather than a bare icon: a screenshot report
    /// showed people missing an icon-only glyph next to «Треки», so the
    /// control now carries its own visible caption instead of relying on
    /// the accessibility label alone.
    private func shuffleLibraryButton(isEmpty: Bool) -> some View {
        Button {
            Haptics.selection()
            shuffleLibrary()
        } label: {
            Label(L10n.text("shuffle"), systemImage: "shuffle")
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .buttonStyle(.bordered)
        .tint(settings.accent)
        .disabled(isEmpty)
        .accessibilityLabel(L10n.text("shuffle"))
        .accessibilityHint(
            L10n.text("starts_playing_tracks_in_random_order")
        )
    }

    private func shuffleLibrary() {
        guard !isSelectingTracks else { return }
        let queue = filteredTracks
        guard !queue.isEmpty else { return }
        let continuation = libraryContinuation(after: queue)
        environment.player.playShuffled(
            in: queue,
            continuation: continuation?.advance,
            prefetchContinuation: continuation?.prefetch,
            source: .library,
            allowsContinuation: trackDisplayPolicy.allowsContinuation
        )
    }

    private var searchesTracks: Bool { section == .all || section == .tracks }

    private var normalizedTrackQuery: String {
        LibrarySearchPolicy.normalized(trackSearchQuery)
    }

    private var trackDisplayPolicy: LibraryTrackDisplayPolicy {
        LibraryTrackDisplayPolicy(
            query: trackSearchQuery,
            sortOrder: trackSortOrder,
            downloadedOnly: OfflineDownloadsFeature.showsControls && downloadedOnly
        )
    }

    private var selectionContext: LibraryTrackSelectionContext {
        LibraryTrackSelectionContext(
            accountRevision: sessionStore.accountRevision,
            section: section.rawValue,
            display: trackDisplayPolicy,
            sharingSession: environment.isShareSessionActive
        )
    }

    private var isSelectingTracks: Bool {
        searchesTracks && trackSelection.isActive(in: selectionContext)
    }

    @ViewBuilder
    private func libraryTrackSelectionOptions(visible: [Track]) -> some View {
        let options = LibraryTrackOptionsBar(
            sortOrder: $trackSortOrder,
            downloadedOnly: $downloadedOnly,
            showsOfflineFilter: OfflineDownloadsFeature.showsControls
        )
        if isSelectingTracks {
            options
            Text(L10n.text("library.track_selection.select_shown_hint"))
                .font(.footnote)
                .foregroundStyle(.secondary)
                .padding(.bottom, 8)
        } else {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 8) {
                    options
                    Spacer(minLength: 4)
                    beginSelectionButton(available: !visible.isEmpty)
                }
                .fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 4) {
                    options
                    beginSelectionButton(available: !visible.isEmpty)
                }
            }
        }
    }

    private func libraryTrackSelectionBar(visible: [Track]) -> some View {
        let context = selectionContext
        let selectedCount = trackSelection.selectedTracks(visible: visible, in: context).count
        return LibraryTrackSelectionBar(
            selectedCount: selectedCount,
            allVisibleSelected: !visible.isEmpty && visible.allSatisfy { trackSelection.selectedIDs.contains($0.id) },
            hasVisibleTracks: !visible.isEmpty,
            onSelectAll: {
                guard context == selectionContext else { return }
                trackSelection.selectAll(visible: filteredTracks, in: context)
            },
            onClear: { trackSelection.clear(in: context) },
            onDone: { trackSelection.end() },
            onPlayNext: { queueSelectedTracks(playNext: true, context: context) },
            onAppend: { queueSelectedTracks(playNext: false, context: context) },
            onDownload: OfflineDownloadsFeature.showsControls && !environment.isShareSessionActive
                ? { requestSelectedDownload(context: context) } : nil
        )
    }

    private func beginSelectionButton(available: Bool) -> some View {
        Button {
            guard sessionStore.accessToken != nil, searchesTracks, !filteredTracks.isEmpty else { return }
            Haptics.selection()
            trackSelection.begin(in: selectionContext)
        } label: {
            Label(L10n.text("select"), systemImage: "checkmark.circle")
                .font(.subheadline.weight(.semibold))
                .frame(minHeight: 44)
        }
        .disabled(!available || sessionStore.accessToken == nil)
        .accessibilityHint(L10n.text("library.track_selection.enter_hint"))
    }

    private func queueSelectedTracks(playNext: Bool, context: LibraryTrackSelectionContext) {
        guard context == selectionContext else { return }
        guard sessionStore.accessToken != nil else {
            trackSelection.end()
            return
        }
        let selected = trackSelection.selectedTracks(visible: filteredTracks, in: context)
        guard !selected.isEmpty else { return }
        let player = environment.player
        // Both existing single-item queue APIs start playback when no
        // current track exists. A batch editor must not do that.
        guard player.currentTrack != nil else {
            selectionQueueMessage = L10n.text("library.track_selection.start_first")
            return
        }
        let accepted: Int
        if playNext {
            accepted = player.enqueueCollectionNext(selected)
        } else {
            let previousCount = player.queue.count
            player.appendToQueue(selected)
            accepted = max(player.queue.count - previousCount, 0)
        }
        selectionQueueMessage = L10n.format(
            playNext ? "library.track_selection.next_result" : "library.track_selection.append_result",
            accepted, selected.count
        )
        if accepted > 0 {
            Haptics.success()
            trackSelection.end()
        }
    }

    private func selectedRemoteTracks(context: LibraryTrackSelectionContext) -> [Track] {
        trackSelection.selectedTracks(visible: filteredTracks, in: context).filter {
            !$0.isLocal && $0.trackID > 0 && $0.ownerID != 0
        }
    }

    private func requestSelectedDownload(context: LibraryTrackSelectionContext) {
        guard context == selectionContext, OfflineDownloadsFeature.isEnabled,
              !environment.isShareSessionActive, sessionStore.accessToken != nil,
              sessionStore.resolvedOfflineAccountID != nil else { return }
        let tracks = selectedRemoteTracks(context: context)
        guard !tracks.isEmpty else { return }
        pendingTrackDownload = PendingTrackDownload(context: context, ids: tracks.map(\.id))
    }

    private func confirmSelectedDownload(_ request: PendingTrackDownload) {
        pendingTrackDownload = nil
        // The confirmation belongs to the exact account and visible selected
        // IDs. A refresh/scope change before accepting must not add anything.
        guard request.context == selectionContext,
              OfflineDownloadsFeature.isEnabled, !environment.isShareSessionActive,
              sessionStore.accessToken != nil,
              let accountID = sessionStore.resolvedOfflineAccountID else { return }
        let selected = selectedRemoteTracks(context: request.context)
        guard selected.map(\.id) == request.ids else {
            selectionQueueMessage = L10n.text("features.download.selection.changed")
            return
        }
        do {
            try environment.libraryDownloadJob.prepareSelection(selected, accountID: accountID)
            trackSelection.end()
            // Preparation only; the management screen has its own explicit
            // Start button and a Wi-Fi-only constrained-network guard.
            showsSelectedDownloadJob = true
        } catch {
            selectionQueueMessage = error.localizedDescription
        }
    }

    private var hasPendingLibraryPages: Bool {
        tracks.isLoading || tracks.isLoadingMore || tracks.nextPageOffset != nil
    }

    private var isLibraryDisplayIncomplete: Bool {
        trackDisplayPolicy.requiresAllPages
            && (hasPendingLibraryPages || tracks.tracks.count < tracks.totalCount)
    }

    private var isSearchingLibrary: Bool {
        trackDisplayPolicy.requiresAllPages && tracks.errorMessage == nil
            && hasPendingLibraryPages
    }

    /// Scan remaining pages independently of visible rows. Check files once
    /// per snapshot; a manifest record alone does not prove offline access.
    private var filteredTracks: [Track] {
        let policy = trackDisplayPolicy
        let availableOfflineIDs = policy.downloadedOnly
            ? Set(offlineStore.availableRecords.map(\.track.id)) : []
        return policy.visibleTracks(in: tracks.tracks, availableOfflineIDs: availableOfflineIDs)
    }

    /// Reached through `AppEnvironment` on purpose. Observing the index
    /// directly rebuilt the whole list every time a page folded into it —
    /// the heart badge on each row observes it and refreshes on its own.
    private var libraryStore: MusicLibraryStore { environment.libraryStore }

    private func isCurrent(_ track: Track) -> Bool {
        highlight.isCurrent(track.id)
    }

    private func albumQueueSource(for album: Album) -> QueueSource {
        .album(title: albumPlaybackTitle(album))
    }

    private func albumPlaybackTitle(_ album: Album) -> String {
        Album.isUsableTitle(album.title) ? album.title : L10n.text("album")
    }

    private func albumPlaybackAction(
        for album: Album
    ) -> QueueSourcePlaybackAction {
        QueueSourcePlaybackAction.resolve(
            target: albumQueueSource(for: album),
            isPlaying: highlight.isPlaying,
            queueSource: highlight.queueSource
        )
    }

    private func performAlbumPlaybackAction(
        _ action: QueueSourcePlaybackAction,
        for album: Album
    ) {
        switch action {
        case .start:
            playAlbum(album)
        case .resume:
            environment.player.resume()
        case .pause:
            environment.player.pause()
        }
    }

    private func playAlbum(_ album: Album) {
        guard sessionStore.accessToken != nil,
              loadingPlayAlbumID == nil, loadingPlayPlaylistID == nil else { return }
        loadingPlayAlbumID = album.id
        shelfPlaybackTask = Task {
            defer { loadingPlayAlbumID = nil }
            do {
                let page = try await environment.withAuthorizedToken { token in
                    try await environment.musicService.albumTracks(
                        album,
                        accessToken: token,
                        offset: 0,
                        count: 100
                    )
                }
                guard let first = page.items.first else { return }
                environment.player.play(
                    first,
                    in: page.items,
                    source: albumQueueSource(for: album)
                )
            } catch is CancellationError {
                return
            } catch {
                playbackErrorMessage = error.localizedDescription
            }
        }
    }

    private func playlistQueueSource(for playlist: Playlist) -> QueueSource {
        .playlist(title: playlist.title)
    }

    private func playlistPlaybackAction(
        for playlist: Playlist
    ) -> QueueSourcePlaybackAction {
        QueueSourcePlaybackAction.resolve(
            target: playlistQueueSource(for: playlist),
            isPlaying: highlight.isPlaying,
            queueSource: highlight.queueSource
        )
    }

    private func performPlaylistPlaybackAction(
        _ action: QueueSourcePlaybackAction,
        for playlist: Playlist
    ) {
        switch action {
        case .start:
            playPlaylist(playlist)
        case .resume:
            environment.player.resume()
        case .pause:
            environment.player.pause()
        }
    }

    private func playPlaylist(_ playlist: Playlist) {
        guard sessionStore.accessToken != nil,
              loadingPlayAlbumID == nil, loadingPlayPlaylistID == nil else { return }
        loadingPlayPlaylistID = playlist.id
        shelfPlaybackTask = Task {
            defer { loadingPlayPlaylistID = nil }
            do {
                let page = try await environment.withAuthorizedToken { token in
                    try await environment.musicService.playlistTracks(
                        playlist,
                        accessToken: token,
                        offset: 0,
                        count: 100
                    )
                }
                guard let first = page.items.first else { return }
                environment.player.play(
                    first,
                    in: page.items,
                    source: playlistQueueSource(for: playlist)
                )
            } catch is CancellationError {
                return
            } catch {
                playbackErrorMessage = error.localizedDescription
            }
        }
    }

    private func isOwnedPlaylist(_ playlist: Playlist) -> Bool {
        playlist.ownerID == sessionStore.session?.userID
    }

    private var playlistDeleteConfirmationTitle: String {
        guard let playlist = playlistPendingDeletion else {
            return L10n.text("delete_playlist")
        }
        return L10n.text(
            isOwnedPlaylist(playlist)
                ? "delete_playlist"
                : "remove_playlist_from_library"
        )
    }

    private func playlistDeleteActionTitle(for playlist: Playlist) -> String {
        L10n.text(
            isOwnedPlaylist(playlist)
                ? "remove_playlist"
                : "remove_from_library_2"
        )
    }

    private func playlistDeleteConfirmationMessage(
        for playlist: Playlist
    ) -> String {
        L10n.text(
            isOwnedPlaylist(playlist)
                ? "the_playlist_will_be_deleted_from_vk_this_can_t_be_undone"
                : "the_playlist_will_leave_your_library_but_stay_with_its_owner"
        )
    }

    private func deletePlaylist(_ playlist: Playlist) async {
        playlistPendingDeletion = nil
        guard sessionStore.accessToken != nil else { return }
        do {
            try await environment.withAuthorizedToken { token in
                try await environment.musicService.deletePlaylist(
                    playlist,
                    accessToken: token
                )
            }
            offlinePlaylists.remove(playlist)
            let pinID = PinnedCollectionsStore.playlistKey(playlist)
            if pins.contains(pinID) { pins.toggle(pinID) }
            playlists.removeLocally(playlist)
            MusicLibraryEvents.postPlaylistsChanged(removed: playlist)
            Haptics.success()
        } catch is CancellationError {
            return
        } catch {
            playlistDeleteErrorMessage = error.localizedDescription
            Haptics.error()
        }
    }

    /// Defect 12: the badge must reflect both in-flight track downloads and
    /// active playlist batches, and the counter must be file-backed.
    private var isOfflineActivityActive: Bool {
        if !offlineStore.downloadingTrackIDs.isEmpty {
            return true
        }
        return offlinePlaylists.records.values.contains {
            OfflinePlaylistStatus.status(for: $0).isActive
        }
    }

    private var validDownloadCount: Int {
        offlineStore.availableRecords.count
    }

    private var currentTrackColor: Color {
        settings.accent
    }

    private var shelfPlaylists: [Playlist] {
        LibraryPlaylistShelfPolicy.excludingLikedAlbums(
            playlists.playlists,
            likedAlbumCompositeIDs: Set(
                likedAlbumsStore.albums.map(\.compositeID)
            )
        )
    }

    private func playlistShelf(width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.text("library.playlists"))
                .font(BubbleType.section)
            ScrollView(.horizontal, showsIndicators: false) {
                // Deliberately not lazy: nested inside the library's
                // LazyVStack, a lazy row left off-screen cards
                // unmaterialized, so playlists past the first screenful
                // never appeared and the trailing card's onAppear never
                // asked for the next page.
                HStack(
                    alignment: .top,
                    spacing: LibraryShelfMetrics.cardSpacing
                ) {
                    // VK playlist ids repeat across owners, so identify cards
                    // by owner+id. Colliding ForEach ids let SwiftUI reuse one
                    // card for several playlists and drop their artwork.
                    ForEach(
                        Array(shelfPlaylists.enumerated()),
                        id: \.element.libraryIdentity
                    ) { index, playlist in
                        playlistCard(
                            playlist,
                            index: index,
                            isLast: index == shelfPlaylists.count - 1,
                            width: width
                        )
                    }
                }
                .padding(.vertical, LibraryShelfMetrics.shelfPadding)
            }
            // A lazy row has no intrinsic height: pin it so the cards keep
            // their artwork instead of collapsing to caption-only chips.
            .frame(
                height: LibraryShelfMetrics.shelfHeight(
                    for: width,
                    captionHeight: shelfCaptionHeight
                )
            )
        }
    }

    private func playlistCard(
        _ playlist: Playlist,
        index: Int,
        isLast: Bool,
        width: CGFloat,
        artworkSize: CGFloat? = nil
    ) -> some View {
        let edge = artworkSize ?? LibraryShelfMetrics.artworkSize(for: width)
        return VStack(
            alignment: .leading,
            spacing: LibraryShelfMetrics.captionSpacing
        ) {
            ZStack(alignment: .bottomTrailing) {
                NavigationLink {
                    PlaylistDetailView(playlist: playlist)
                } label: {
                    PlaylistArtworkView(
                        playlist: playlist,
                        size: edge
                    )
                }
                .buttonStyle(PremiumPressStyle())

                playlistPlayChip(playlist)
            }
            NavigationLink {
                PlaylistDetailView(playlist: playlist)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(playlist.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .frame(height: shelfCaptionHeight * 2 / 3, alignment: .topLeading)
                    Text(L10n.trackCount(playlist.count))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .frame(
                    maxWidth: .infinity,
                    minHeight: shelfCaptionHeight,
                    alignment: .topLeading
                )
            }
            .buttonStyle(.plain)
        }
        .frame(
            width: edge,
            height: edge + LibraryShelfMetrics.captionSpacing + shelfCaptionHeight,
            alignment: .topLeading
        )
        .contextMenu {
            pinButton(PinnedCollectionsStore.playlistKey(playlist))
            Button {
                performPlaylistPlaybackAction(
                    playlistPlaybackAction(for: playlist),
                    for: playlist
                )
            } label: {
                Label(
                    L10n.text("listen"),
                    systemImage: "play.fill"
                )
            }
            Button(
                role: .destructive,
                action: {
                    playlistPendingDeletion = playlist
                }
            ) {
                Label(
                    playlistDeleteActionTitle(for: playlist),
                    systemImage: "trash"
                )
            }
        }
        .onAppear {
            guard isLast else { return }
            loadMorePlaylistsIfNeeded()
        }
    }

    private func playlistPlayChip(_ playlist: Playlist) -> some View {
        let action = playlistPlaybackAction(for: playlist)
        return Button {
            performPlaylistPlaybackAction(action, for: playlist)
        } label: {
            Group {
                if loadingPlayPlaylistID == playlist.id {
                    ProgressView()
                        .tint(.black)
                } else {
                    Image(systemName: action.systemImage)
                }
            }
            .font(.caption.weight(.bold))
            .foregroundStyle(.black)
            .frame(width: 32, height: 32)
            .background(.white, in: Circle())
            .minimumHitTarget(visualSize: 32)
        }
        .buttonStyle(PremiumPressStyle())
        .padding(8)
        .disabled(
            loadingPlayPlaylistID != nil || loadingPlayAlbumID != nil
        )
        .accessibilityLabel(
            L10n.text(
                action.accessibilityLabelKey(playKey: "play_playlist")
            )
        )
    }

    private func albumShelf(width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.text("library.albums"))
                .font(BubbleType.section)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(
                    alignment: .top,
                    spacing: LibraryShelfMetrics.cardSpacing
                ) {
                    ForEach(likedAlbumsStore.albums) { album in
                        albumCard(album, width: width)
                    }
                }
                .padding(.vertical, LibraryShelfMetrics.shelfPadding)
            }
            .frame(
                height: LibraryShelfMetrics.shelfHeight(
                    for: width,
                    captionHeight: shelfCaptionHeight
                )
            )
        }
    }

    private func albumCard(_ album: Album, width: CGFloat, artworkSize: CGFloat? = nil) -> some View {
        let edge = artworkSize ?? LibraryShelfMetrics.artworkSize(for: width)
        return VStack(
            alignment: .leading,
            spacing: LibraryShelfMetrics.captionSpacing
        ) {
            ZStack(alignment: .bottomTrailing) {
                NavigationLink {
                    AlbumDetailView(album: album)
                } label: {
                    AsyncArtwork(
                        url: album.artworkURL,
                        size: edge
                    )
                }
                .buttonStyle(PremiumPressStyle())

                albumPlayChip(album)
            }
            NavigationLink {
                AlbumDetailView(album: album)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(
                        Album.isUsableTitle(album.title)
                            ? album.title
                            : L10n.text("album")
                    )
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .frame(height: shelfCaptionHeight * 2 / 3, alignment: .topLeading)
                    Text(album.artistText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .frame(
                    maxWidth: .infinity,
                    minHeight: shelfCaptionHeight,
                    alignment: .topLeading
                )
            }
            .buttonStyle(.plain)
        }
        .frame(
            width: edge,
            height: edge + LibraryShelfMetrics.captionSpacing + shelfCaptionHeight,
            alignment: .topLeading
        )
        .contextMenu { pinButton(PinnedCollectionsStore.albumKey(album)) }
    }

    private func albumPlayChip(_ album: Album) -> some View {
        let action = albumPlaybackAction(for: album)
        return Button {
            performAlbumPlaybackAction(action, for: album)
        } label: {
            Group {
                if loadingPlayAlbumID == album.id {
                    ProgressView()
                        .tint(.black)
                } else {
                    Image(systemName: action.systemImage)
                }
            }
            .font(.caption.weight(.bold))
            .foregroundStyle(.black)
            .frame(width: 32, height: 32)
            .background(.white, in: Circle())
            .minimumHitTarget(visualSize: 32)
        }
        .buttonStyle(PremiumPressStyle())
        .padding(8)
        .disabled(
            loadingPlayAlbumID != nil || loadingPlayPlaylistID != nil
        )
        .accessibilityLabel(
            L10n.text(
                action.accessibilityLabelKey(playKey: "play_album")
            )
        )
    }

    private func libraryRow(_ track: Track, selecting: Bool, selected: Bool) -> some View {
        // Photo-1 composition: art | title+artist | heart | duration | … 
        // Title column must flex; trailing cluster stays fixed so rows align.
        HStack(spacing: 12) {
            Button {
                Haptics.selection()
                // If selection ended or started between render and tap, do
                // not turn a selection gesture into playback.
                if selecting {
                    trackSelection.toggle(track.id, visible: filteredTracks, in: selectionContext)
                } else if !isSelectingTracks {
                    performLibraryTrackPrimaryAction(track)
                }
            } label: {
                HStack(spacing: 12) {
                    AsyncArtwork(url: track.artworkURL, size: 48)

                    VStack(alignment: .leading, spacing: 3) {
                        if let title = libraryUsableMetadata(track.title) {
                            Text(title)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(
                                    isCurrent(track)
                                        ? currentTrackColor
                                        : Color.primary
                                )
                                // Two lines at accessibility sizes: with one
                                // the title column collapsed to a few letters
                                // and tracks could not be told apart.
                                .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                        }
                        if let artist = libraryUsableMetadata(track.artist) {
                            Text(artist)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .layoutPriority(1)

                    HStack(spacing: 8) {
                        if selecting {
                            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                .font(.title3)
                                .foregroundStyle(selected ? settings.accent : Color.secondary)
                                .frame(width: 26)
                        } else {
                            LikedTrackBadge(track: track)
                            if !dynamicTypeSize.isAccessibilitySize {
                                Text(track.duration.formattedDuration)
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .frame(minWidth: 36, alignment: .trailing)
                            }
                            if isCurrent(track) {
                                Image(
                                    systemName: highlight.isPlaying
                                        ? "pause.fill"
                                        : "play.fill"
                                )
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(currentTrackColor)
                                .frame(width: 14, alignment: .center)
                            }
                        }
                    }
                    .fixedSize(horizontal: true, vertical: false)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(libraryRowAccessibilityLabel(track))
            .accessibilityHint(
                selecting ? L10n.text(selected ? "library.track_selection.deselect_hint" : "library.track_selection.select_hint")
                    : libraryRowAccessibilityHint(track)
            )
            .accessibilityAddTraits(selected && selecting ? .isSelected : [])

            if !selecting {
                libraryRowMenu(track)
            }
        }
        .padding(.vertical, 6)
    }

    private func libraryRowMenu(_ track: Track) -> some View {
        Menu {
            Button {
                guard !isSelectingTracks else { return }
                environment.player.playNext(track)
            } label: {
                Label(L10n.text("play_next"), systemImage: "text.badge.plus")
            }
            Button {
                guard !isSelectingTracks else { return }
                Haptics.open()
                sharingTrack = track
            } label: {
                Label(L10n.text("share_audio_file"),
                    systemImage: "square.and.arrow.up"
                )
            }
            if OfflineDownloadsFeature.showsControls {
                Button(
                    role: offlineStore.contains(track) ? .destructive : nil
                ) {
                    guard !isSelectingTracks else { return }
                    toggleOffline(track)
                } label: {
                    Label(
                        offlineStore.contains(track)
                            ? "remove_download"
                            : "download",
                        systemImage: offlineStore.contains(track)
                            ? "trash"
                            : "arrow.down.circle"
                    )
                }
                .disabled(
                    offlineStore.downloadingTrackIDs.contains(track.id)
                )
            }
            Button(role: .destructive) {
                guard !isSelectingTracks, let token = sessionStore.accessToken else { return }
                Task {
                    if await tracks.remove(
                        track,
                        accessToken: token
                    ) {
                        libraryStore.markRemoved(track)
                        offerUndo(for: track)
                    }
                }
            } label: {
                Label(L10n.text("action.delete"), systemImage: "trash")
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.body.weight(.medium))
                .foregroundStyle(.secondary)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(L10n.text("more"))
    }

    private func offerUndo(for track: Track) {
        removedTracks.removeAll { $0.id == track.id }
        removedTracks.append(track)
        undoDismissTask?.cancel()
        undoDismissTask = Task {
            try? await Task.sleep(for: .seconds(6))
            guard !Task.isCancelled else { return }
            removedTracks = []
        }
    }

    private func undoRemoval() {
        let tracks = removedTracks
        guard !tracks.isEmpty else { return }
        removedTracks = []
        undoDismissTask?.cancel()
        Task {
            var firstError: Error?
            // Newest first: the last removal is the one the user most likely
            // wants back if the later requests fail.
            for track in tracks.reversed() {
                do {
                    try await environment.withAuthorizedToken { token in
                        try await environment.musicService.restoreToLibrary(
                            track,
                            accessToken: token
                        )
                    }
                    // The add event re-inserts the row and refreshes the index.
                    MusicLibraryEvents.postAdded(track)
                } catch is CancellationError {
                    return
                } catch {
                    firstError = firstError ?? error
                }
            }
            if let firstError {
                undoErrorMessage = firstError.localizedDescription
            } else {
                Haptics.success()
            }
        }
    }

    private func performLibraryTrackPrimaryAction(_ track: Track) {
        guard isCurrent(track) else {
            playLibraryTrack(track)
            return
        }

        if highlight.isPlaying {
            environment.player.pause()
        } else {
            environment.player.resume()
        }
    }

    /// Plays the library the way it is on screen: the queue is the visible
    /// list, in the visible order, positioned on the tapped track. Nothing
    /// here reorders or reseeds it — «они играют в разнобой» was this path
    /// inheriting a shuffle another screen had turned on, and then
    /// continuing into recommendations instead of the next library page.
    private func playLibraryTrack(_ track: Track) {
        let queue = filteredTracks
        guard queue.contains(where: { $0.id == track.id }) else { return }
        let continuation = libraryContinuation(after: queue)
        environment.player.play(
            track,
            in: queue,
            continuation: continuation?.advance,
            prefetchContinuation: continuation?.prefetch,
            source: .library,
            allowsContinuation: trackDisplayPolicy.allowsContinuation
        )
    }

    /// Continues in VK library order once the loaded window runs out. Never
    /// append an unfiltered/unsorted page behind a custom display snapshot.
    private func libraryContinuation(
        after queue: [Track]
    ) -> (
        advance: () async throws -> [Track],
        prefetch: () async throws -> [Track]
    )? {
        guard trackDisplayPolicy.allowsContinuation,
              queue.count == tracks.tracks.count,
              let offset = tracks.nextPageOffset else {
            return nil
        }
        let cursor = LibraryTrackContinuationCursor(
            startingOffset: offset,
            knownTracks: queue
        )
        // The player outlives this view, so the closure holds the
        // environment itself rather than reading the EnvironmentObject
        // wrapper later.
        let appEnvironment = environment
        let advance = {
            try await appEnvironment.withAuthorizedToken { token in
                try await cursor.next(
                    accessToken: token,
                    musicService: appEnvironment.musicService
                )
            }
        }
        let prefetch = {
            try await appEnvironment.withAuthorizedToken { token in
                try await cursor.nextLibraryPage(
                    accessToken: token,
                    musicService: appEnvironment.musicService
                )
            }
        }
        return (advance: advance, prefetch: prefetch)
    }

    private func libraryUsableMetadata(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func libraryRowAccessibilityLabel(_ track: Track) -> String {
        let metadata = [
            libraryUsableMetadata(track.title),
            libraryUsableMetadata(track.artist)
        ]
            .compactMap { $0 }
            .joined(separator: " — ")
        let duration = track.duration.formattedDuration
        guard !metadata.isEmpty else { return duration }
        return "\(metadata), \(duration)"
    }

    private func libraryRowAccessibilityHint(_ track: Track) -> String {
        guard isCurrent(track) else {
            return L10n.text("play_track")
        }
        return L10n.text(
            highlight.isPlaying ? "pause_now" : "resume_playback"
        )
    }

    private func toggleOffline(_ track: Track) {
        if offlineStore.contains(track) {
            offlineStore.remove(track)
            Haptics.selection()
            return
        }
        if networkMonitor.transport == .cellular {
            pendingCellularDownload = track
        } else {
            performDownload(track)
        }
    }

    private func performDownload(_ track: Track) {
        Task {
            do {
                try await environment.downloadForOffline(track)
                Haptics.success()
                DownloadNotifications.notifyDownloadComplete(
                    title: "\(track.artist) — \(track.title)"
                )
            } catch is CancellationError {
                return
            } catch {
                Haptics.error()
                environment.player.errorMessage = L10n.format(
                    "could_not_save_the_track_offline_0",
                    error.localizedDescription
                )
                DownloadNotifications.notifyDownloadError(
                    title: "\(track.artist) — \(track.title)"
                )
            }
        }
    }

    private func playlistSkeleton(width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: LibraryShelfMetrics.headerSpacing) {
            PremiumSectionHeader("library.playlists")
            LoadingShelf(width: width, captionHeight: shelfCaptionHeight)
        }
    }

    private var trackSkeleton: some View {
        LoadingTrackList()
    }

    /// Tracks, playlists and albums are independent VK lists. Loading them
    /// one after the other left the shelves empty until a 100-track page had
    /// finished, which is most of the stall people notice on Медиатека.
    private func load(force: Bool = false) async {
        guard sessionStore.accessToken != nil else { return }
        async let loadedTracks: Void = loadTracks(force: force)
        async let loadedPlaylists: Void = reloadPlaylists(force: force)
        async let loadedAlbums: Void = loadAlbums()
        _ = await (loadedTracks, loadedPlaylists, loadedAlbums)
    }

    private func reloadPlaylists(force: Bool) async {
        playlists.configure(
            // The resolved account id, not the session field alone: a
            // session restored before the profile lands carries no user id.
            ownerID: sessionStore.resolvedOfflineAccountID
        )
        await playlists.load(force: force) { offset in
            try await playlistPage(offset: offset)
        }
    }

    private func playlistPage(offset: Int) async throws -> MusicPage<Playlist> {
        try await environment.withAuthorizedToken { token in
            try await environment.musicService.playlists(
                accessToken: token,
                offset: offset,
                count: LibraryPlaylistPagePolicy.pageSize
            )
        }
    }

    /// The Albums shelf is filled by the shared refresh the tab shell also
    /// runs, so opening Медиатека no longer repeats a ten-page walk that the
    /// app just finished.
    private func loadAlbums() async {
        await environment.refreshLikedAlbums()
    }

    private func loadTracks(force: Bool) async {
        guard sessionStore.accessToken != nil else { return }
        tracks.configure(service: environment.musicService)
        let loaded = await tracks.load(force: force) {
            try await environment.withAuthorizedToken { token in
                try await environment.musicService.library(
                    accessToken: token,
                    offset: 0,
                    count: 100
                )
            }
        }
        if loaded {
            // Only fold this page in. The authoritative index comes from
            // `AppEnvironment.refreshLibraryIndex()`, which walks every
            // page — replacing it from here blanked the heart on every
            // track past the first hundred.
            libraryStore.include(tracks.tracks)
        }
    }

    private func loadMoreIfNeeded(after track: Track) {
        guard !trackDisplayPolicy.requiresAllPages,
              track.id == tracks.tracks.last?.id,
              sessionStore.accessToken != nil,
              paginationTask == nil else {
            return
        }
        paginationTask = Task {
            defer { paginationTask = nil }
            await loadNextTrackPage()
        }
    }

    private func trackPage(offset: Int) async throws -> MusicPage<Track> {
        try await environment.withAuthorizedToken { token in
            try await environment.musicService.library(
                accessToken: token, offset: offset, count: 100
            )
        }
    }

    private func loadNextTrackPage() async {
        if await tracks.loadMore(operation: trackPage) {
            libraryStore.include(tracks.tracks)
        }
    }

    private func searchRemainingLibrary() async {
        await tracks.loadAllForSearch(operation: trackPage)
        guard !Task.isCancelled else { return }
        libraryStore.include(tracks.tracks)
    }

    private func loadMorePlaylistsIfNeeded() {
        guard sessionStore.accessToken != nil,
              playlistPaginationTask == nil else {
            return
        }
        playlistPaginationTask = Task {
            defer { playlistPaginationTask = nil }
            await playlists.loadMore { offset in
                try await playlistPage(offset: offset)
            }
        }
    }
}


