import SwiftUI

struct AlbumDetailView: View {
    @Environment(AppEnvironment.self) private var environment
    @Environment(SessionStore.self) private var sessionStore
    @Environment(LikedAlbumsStore.self) private var likedAlbumsStore
    @Environment(AppSettings.self) private var settings
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(AudioPlayer.self) private var player
    let album: Album
    @State private var model = CollectionDetailTrackModel()
    @State private var resolvedAlbum: Album?
    @State private var isUpdatingFollow = false
    @State private var actionErrorMessage: String?
    @State private var showsNavTitle = false
    @State private var trackSearchQuery = ""
    @State private var trackSortOrder: LibraryTrackSortOrder = .library
    @State private var searchRetry = 0
    @State private var selection = CollectionDetailSelection()
    @State private var selectionMessage: String?

    /// A caller that already loaded the complete album can avoid an empty loading frame.
    init(album: Album, loadedTracks: [Track]? = nil) {
        self.album = album
        _model = State(initialValue: CollectionDetailTrackModel(loadedTracks: loadedTracks))
    }

    var body: some View {
        Group {
            if model.tracks.isEmpty && (!model.hasLoaded || model.isLoading) && !model.hasMorePages {
                ProgressView(L10n.text("loading_album"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if model.hasLoaded && model.tracks.isEmpty && !model.hasMorePages {
                VStack(spacing: 12) {
                    EmptyStateView(
                        title: model.errorMessage == nil
                            ? "album_has_no_available_tracks"
                            : "could_not_open_album",
                        systemImage: model.errorMessage == nil
                            ? "music.note.list"
                            : "lock.fill",
                        description: model.errorMessage
                            ?? "vk_returned_no_available_audio",
                        descriptionIsLocalizedKey: model.errorMessage == nil
                    )
                    Button(L10n.text("action.retry")) {
                        Task { await load(force: true) }
                    }
                    .buttonStyle(PremiumProminentButtonStyle())
                    .padding(.bottom, 32)
                }
            } else {
                albumList
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ThemeBackground())
        .searchable(
            text: $trackSearchQuery,
            placement: .navigationBarDrawer(displayMode: .always),
            prompt: L10n.text("collection.search.album")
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
            displayedTitle,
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
                } else if !visibleTracks.isEmpty {
                    Button(L10n.text("select")) {
                        selection.begin(accountRevision: sessionStore.accountRevision)
                        Haptics.selection()
                    }
                }
            }
        }
        .task { await load(force: false) }
        .refreshable { await load(force: true) }
        .alert(
            "could_not_update_album",
            isPresented: Binding(
                get: { actionErrorMessage != nil },
                set: { if !$0 { actionErrorMessage = nil } }
            )
        ) {
            Button(L10n.text("action.ok"), role: .cancel) {}
        } message: {
            Text(actionErrorMessage ?? "")
        }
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
        return .album(title: L10n.format("collection.search.queue", displayedTitle))
    }

    private func retrySearchOrPage() {
        if displayPolicy.requiresAllPages {
            searchRetry += 1
        } else {
            Task { await loadMore() }
        }
    }

    private var albumList: some View {
        let results = visibleTracks
        let source = searchQueueSource
        let allowsContinuation = displayPolicy.allowsContinuation
        return List {
            if !isSearching && !selection.isActive {
                Section {
                    albumHeader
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
                    }
                }
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 6, leading: PremiumLayout.screenPadding,
                                         bottom: 6, trailing: PremiumLayout.screenPadding))
                .onAppear {
                    if !displayPolicy.requiresAllPages, model.paginationErrorMessage == nil,
                       track.id == model.tracks.last?.id {
                        Task { await loadMore() }
                    }
                }
            }
            if model.isLoading || model.isLoadingMore || model.hasMorePages
                || model.errorMessage != nil || model.paginationErrorMessage != nil
                || (isSearching && results.isEmpty) {
                CollectionDetailSearchFooter(
                    model: model,
                    isSearching: displayPolicy.requiresAllPages,
                    resultsAreEmpty: results.isEmpty,
                    searchingTitle: isSearching ? "collection.search.scanning.album" : "collection.sort.scanning",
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

    private var albumHeader: some View {
        VStack(spacing: 14) {
            AsyncArtwork(url: displayedAlbum.artworkURL, size: 190)
                .shadow(color: .black.opacity(0.22), radius: 16, y: 8)
            VStack(spacing: 5) {
                Text(displayedTitle)
                    .font(.title2.weight(.bold))
                    .multilineTextAlignment(.center)
                    .heroTitleScrollAnchor()
                if !displayedAlbum.artists.isEmpty {
                    Text(displayedAlbum.artistText)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                if let releaseDate = displayedAlbum.releaseDate {
                    Text(releaseDate.formatted(date: .long, time: .omitted))
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                } else if let releaseYear = displayedAlbum.releaseYear {
                    Text(String(releaseYear))
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
                if displayedTrackCount > 0 {
                    Text(L10n.trackCount(displayedTrackCount))
                        .font(.caption)
                        .foregroundStyle(.secondary)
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
                Button(action: toggleFollow) {
                    Image(systemName: isFollowed ? "heart.fill" : "heart")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(
                            isFollowed
                                ? settings.accent
                                : settings.accent
                        )
                        .frame(width: 46, height: 46)
                        .contentShape(Circle())
                        .adaptiveGlass(in: Circle(), interactive: true)
                }
                .buttonStyle(.borderless)
                .disabled(isUpdatingFollow)
                .accessibilityLabel(
                    L10n.text(
                        isFollowed
                            ? "remove_album_from_library"
                            : "add_album_to_library"
                    )
                )
                .accessibilityAddTraits(isFollowed ? .isSelected : [])
                if let shareURL {
                    ShareLink(item: shareURL) {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(settings.accent)
                            .frame(width: 46, height: 46)
                            .contentShape(Circle())
                            .adaptiveGlass(in: Circle(), interactive: true)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(L10n.text("share_album"))
                }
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
        Button(action: shuffleAlbum) {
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

    private var isFollowed: Bool {
        likedAlbumsStore.isFollowed(displayedAlbum)
    }

    private var shareURL: URL? {
        AlbumShareLinkBuilder.url(for: displayedAlbum)
    }

    private var displayedTrackCount: Int {
        displayedAlbum.count
    }

    private var displayedAlbum: Album {
        (resolvedAlbum ?? album).normalized(using: model.tracks)
    }

    private var displayedTitle: String {
        Album.isUsableTitle(displayedAlbum.title)
            ? displayedAlbum.title
            : L10n.text("album")
    }

    private var currentSource: QueueSource {
        let title = trackSortOrder == .library
            ? displayedTitle
            : L10n.format("collection.sort.queue", displayedTitle, displayPolicy.sortTitle)
        return .album(title: title)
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
            playAlbum()
        case .resume:
            environment.player.resume()
        case .pause:
            environment.player.pause()
        }
    }

    private func playAlbum() {
        let tracks = visibleTracks
        guard let first = tracks.first else { return }
        environment.player.play(
            first,
            in: tracks,
            source: currentSource,
            allowsContinuation: displayPolicy.allowsContinuation
        )
    }

    private func shuffleAlbum() {
        environment.player.playShuffled(
            in: visibleTracks,
            source: currentSource,
            allowsContinuation: displayPolicy.allowsContinuation
        )
    }

    private func toggleFollow() {
        guard !isUpdatingFollow else { return }
        let album = displayedAlbum
        let desired = !likedAlbumsStore.isFollowed(album)
        isUpdatingFollow = true
        // Optimistic local update so the heart reacts immediately; revert
        // if VK rejects the followPlaylist toggle.
        if desired {
            likedAlbumsStore.markFollowed(album)
        } else {
            likedAlbumsStore.markUnfollowed(album)
        }
        Task {
            defer { isUpdatingFollow = false }
            do {
                try await environment.withAuthorizedToken { token in
                    try await environment.musicService.toggleAlbumFollow(
                        album,
                        follow: desired,
                        accessToken: token
                    )
                }
                NotificationCenter.default.post(
                    name: .likedAlbumsDidChange,
                    object: nil
                )
                Haptics.success()
            } catch {
                if desired {
                    likedAlbumsStore.markUnfollowed(album)
                } else {
                    likedAlbumsStore.markFollowed(album)
                }
                actionErrorMessage = error.localizedDescription
                Haptics.error()
            }
        }
    }

    private func load(force: Bool) async {
        guard sessionStore.accessToken != nil else { return }
        await model.load(force: force) {
            try await environment.withAuthorizedToken { token in
                let enriched = try await environment.musicService.resolvedAlbum(
                    album,
                    accessToken: token
                )
                try Task.checkCancellation()
                resolvedAlbum = enriched
                return try await environment.musicService.albumTracks(
                    enriched,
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
        let active = resolvedAlbum ?? album
        return try await environment.withAuthorizedToken { token in
            try await environment.musicService.albumTracks(
                active, accessToken: token, offset: offset, count: 100
            )
        }
    }
}
