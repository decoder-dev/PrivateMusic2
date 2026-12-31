import SwiftUI

struct SearchView: View {
    @Environment(AppEnvironment.self) private var environment
    @Environment(SessionStore.self) private var sessionStore
    @Environment(NetworkMonitor.self) private var networkMonitor
    @Environment(AppSettings.self) private var settings
    @Environment(MusicLibraryStore.self) private var libraryStore
    @Environment(LikedAlbumsStore.self) private var likedAlbumsStore
    @Environment(MainTabScrollCoordinator.self) private var scrollCoordinator
    @State private var model = SearchViewModel()
    @State private var scope: SearchScope = .tracks
    @State private var pendingLibraryTrackIDs = Set<String>()
    @State private var pendingAlbumIDs = Set<String>()
    @State private var isSystemSearchPresented = false
    @FocusState private var isSearchFocused: Bool
    let isActive: Bool

    init(
        isActive: Bool = true, model: SearchViewModel? = nil, initialScope: SearchScope = .tracks
    ) {
        self.isActive = isActive
        if let model { _model = State(initialValue: model) }
        _scope = State(initialValue: initialScope)
    }

    var body: some View {
        // Keep `.searchable` on the NavigationStack root (outside
        // ScrollViewReader) so the regular Search tab still has a native
        // search field on iOS 26.0+ without detached tab-bar chrome.
        searchScrollRoot
            .softBottomScrollEdge()
            .clearsMiniPlayer()
            .background(ThemeBackground())
            .navigationTitle(L10n.text("tab.search"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .modifier(SystemSearchTabModifier(
                query: $model.query,
                isPresented: $isSystemSearchPresented,
                onSubmit: submitSearch,
                isEnabled: usesSystemSearchChrome
            ))
            .onChange(of: model.query) { _ in
                scheduleSearch()
            }
            .onChange(of: scope) { _ in
                loadSelectedScopeIfNeeded()
            }
            .task {
                if isActive { loadSelectedScopeIfNeeded() }
            }
            .onChange(of: isActive) { active in
                if active {
                    loadSelectedScopeIfNeeded()
                    // iOS 26 `Tab(role: .search)` already presents the
                    // system field. Forcing `isPresented` here races the
                    // role and misses the first activation because tab
                    // content is built lazily.
                    if !usesSystemSearchChrome {
                        isSearchFocused = true
                    }
                    return
                }
                isSearchFocused = false
                isSystemSearchPresented = false
            }
            .alert(L10n.text("could_not_update_library"),
                isPresented: Binding(
                    get: { model.actionErrorMessage != nil },
                    set: { if !$0 { model.actionErrorMessage = nil } }
                )
            ) {
                Button(L10n.text("action.ok"), role: .cancel) {}
            } message: {
                Text(model.actionErrorMessage ?? "")
            }
    }

    private var searchScrollRoot: some View {
        ScrollViewReader { proxy in
            searchLayout(showsCustomField: showsInlineSearchField)
                .onChange(of: scrollCoordinator.request) { _, request in
                    guard request?.destination == .search else { return }
                    isSearchFocused = false
                    isSystemSearchPresented = false
                    proxy.scrollTo(MainTabScrollDestination.search, anchor: .top)
                }
        }
    }

    /// Inline field when the legacy dock owns bottom chrome (pre–iOS 26 or
    /// classic player look on iOS 26). System tabs use `.searchable` instead.
    private var usesSystemSearchChrome: Bool {
        if #available(iOS 26.0, *) {
            return SearchChromePolicy.usesSystemSearchChrome(
                isIOS26OrLater: true,
                classicChrome: settings.classicChrome
            )
        }
        return false
    }

    private var showsInlineSearchField: Bool {
        !usesSystemSearchChrome
    }

    private func searchLayout(showsCustomField: Bool) -> some View {
        VStack(spacing: 0) {
            if showsCustomField {
                searchField
                    .padding(.horizontal, PremiumLayout.screenPadding)
                    .padding(.top, BubbleSpacing.s)
                    .padding(.bottom, BubbleSpacing.m)
            }

            if model.normalizedQuery.count >= SearchViewModel.minimumQueryLength {
                scopePicker
                    .padding(.horizontal, PremiumLayout.screenPadding)
                    .padding(.bottom, BubbleSpacing.s)
            }

            VStack(spacing: 0) {
                content
            }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var searchField: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            TextField(
                L10n.text("track_artist_album_or_playlist"),
                text: $model.query
            )
            .focused($isSearchFocused)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .submitLabel(.search)
            .onSubmit {
                submitSearch()
            }
            .accessibilityLabel(L10n.text("search_query"))
            .accessibilityHint(
                L10n.text("enter_at_least_two_characters")
            )

            if !model.query.isEmpty {
                Button {
                    model.query = ""
                    isSearchFocused = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L10n.text("clear_search"))
            }
        }
        .padding(.horizontal, BubbleSpacing.m)
        .frame(minHeight: 48)
        .background(
            settings.surfaceColor.opacity(0.82),
            in: searchFieldShape
        )
        .overlay {
            searchFieldShape.stroke(.primary.opacity(0.1), lineWidth: 0.7)
        }
        .clipShape(searchFieldShape)
        .contentShape(searchFieldShape)
        .onTapGesture {
            guard isActive else { return }
            isSearchFocused = true
        }
    }

    @ViewBuilder
    private var content: some View {
        let presentation = model.presentation(for: scope)
        switch presentation.state {
        case .idle:
            searchLanding
        case .needsMoreCharacters:
            statusWithSaved(records: []) {
                SearchStatusView(
                    title: "enter_one_more_character",
                    systemImage: "character.cursor.ibeam",
                    description: "search_requires_at_least_two_characters"
                )
            }
        case .loading:
            let records = savedRecords
            if records.isEmpty {
                searchLoading
            } else {
                statusWithSaved(records: records) {
                    ProgressView(L10n.text("search.searching"))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, BubbleSpacing.l)
                }
            }
        case .results:
            searchResults
        case .empty:
            statusWithSaved(records: savedRecords) {
                if presentation.canLoadMore {
                    SearchStatusView(
                        title: "search.no_matches_yet",
                        systemImage: scope.emptyIcon,
                        description: "search.continue_hint",
                        actionTitle: "features.load_more",
                        action: loadMoreInSelectedScope
                    )
                } else {
                    SearchStatusView(
                        title: scope.emptyTitle,
                        systemImage: scope.emptyIcon,
                        description: scope == .tracks
                            ? "try_the_albums_artists_or_playlists_tab"
                            : "try_changing_your_query"
                    )
                }
            }
        case let .failure(message):
            statusWithSaved(records: savedRecords) {
                searchFailure(message, presentation: presentation)
            }
        }
    }

    /// The status belongs to the selected scope, including while saved
    /// lyrics are already visible. Keep both in the same scrollable surface
    /// so the keyboard and accessibility-size text cannot hide retry.
    private func statusWithSaved<Status: View>(
        records: [SavedLyricsRecord], @ViewBuilder status: () -> Status
    ) -> some View {
        ScrollView {
            VStack(spacing: BubbleSpacing.m) {
                SavedLyricsResults(records: records, query: model.query, resolve: resolveSavedTrack)
                status()
            }
            .id(MainTabScrollDestination.search)
            .padding(.vertical, BubbleSpacing.m)
        }
        .scrollDismissesKeyboard(.interactively)
    }

    private var savedRecords: [SavedLyricsRecord] { environment.savedLyricsStore.search(model.query) }

    private func resolveSavedTrack(_ saved: Track) -> Track {
        libraryStore.storedTrack(for: saved)
            ?? environment.historyStore.entries.first { $0.track.id == saved.id }?.track
            ?? saved
    }

    @ViewBuilder
    private var savedLyricsSection: some View {
        let records = savedRecords
        if !records.isEmpty {
            let resolvedQueue = records.map { resolveSavedTrack($0.track) }
            Section {
                ForEach(Array(records.enumerated()), id: \.element.id) { index, record in
                    SavedLyricsResultRow(record: record, track: resolvedQueue[index],
                                         queue: resolvedQueue, query: model.query)
                        .listRowBackground(settings.surfaceColor)
                }
            } header: {
                PremiumSectionHeader("search.saved_lyrics", subtitle: "search.saved_lyrics_hint")
            }
        }
    }

    private func searchFailure(
        _ message: String, presentation: SearchScopePresentation
    ) -> some View {
        VStack(spacing: 12) {
            SearchStatusView(
                title: scope.errorTitle,
                systemImage: "wifi.exclamationmark",
                description: message,
                descriptionIsLocalizedKey: false,
                actionTitle: "action.retry",
                action: retrySelectedScope
            )
            if presentation.offersVPNHelp, networkMonitor.isReachable {
                VPNConnectionAdvice()
                    .padding(.horizontal, PremiumLayout.screenPadding)
            }
        }
    }

    private var searchTopAnchor: some View {
        Color.clear
            .frame(height: 0)
            .listRowInsets(EdgeInsets())
            .listRowSeparator(.hidden)
            .id(MainTabScrollDestination.search)
            .accessibilityHidden(true)
    }

    private var searchLanding: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: BubbleSpacing.section) {
                VStack(alignment: .leading, spacing: BubbleSpacing.s) {
                    PremiumSectionHeader(
                        "find_music",
                        subtitle:
                            "enter_a_track_title_or_artist_results_appear_automatically"
                    )
                }

                if !model.recentQueries.isEmpty {
                    recentQueries
                }
            }
            .id(MainTabScrollDestination.search)
            .padding(.horizontal, PremiumLayout.screenPadding)
            .padding(.top, BubbleSpacing.l)
            .padding(.bottom, BubbleSpacing.section)
        }
        .scrollDismissesKeyboard(.interactively)
    }

    private var recentQueries: some View {
        AppGroupedSection(title: "search.recent") {
            Button(L10n.text("clear")) {
                model.clearRecent()
            }
            .font(.footnote.weight(.semibold))
            .accessibilityLabel(L10n.text("clear_recent_searches"))
        } content: {
            ForEach(Array(model.recentQueries.enumerated()), id: \.element) {
                index, query in
                HStack(spacing: BubbleSpacing.s) {
                    Button {
                        model.useRecent(query)
                    } label: {
                        AppGroupedRow {
                            HStack(spacing: BubbleSpacing.s) {
                                Image(systemName: "clock")
                                    .foregroundStyle(.secondary)
                                    .frame(width: 18)
                                Text(query)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                            }
                        } trailing: {
                            Image(systemName: "arrow.up.left")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(L10n.format("search_again_for_0", query))

                    Button {
                        model.removeRecent(query)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 32, height: 32)
                            .minimumHitTarget(visualSize: 32)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(
                        L10n.format("remove_search_0", query)
                    )
                }
                .padding(.trailing, BubbleSpacing.m)
                if index < model.recentQueries.count - 1 {
                    Divider().padding(.leading, 38)
                }
            }
        }
    }

    private var searchLoading: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: BubbleSpacing.m) {
                Text(L10n.text("search.searching"))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(model.normalizedQuery)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                LoadingTrackList(label: "searching")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(L10n.text("searching"))
            .accessibilityValue(model.normalizedQuery)
            .id(MainTabScrollDestination.search)
            .padding(.horizontal, PremiumLayout.screenPadding)
            .padding(.top, BubbleSpacing.s)
        }
        .scrollIndicators(.hidden)
        .scrollDismissesKeyboard(.interactively)
    }

    @ViewBuilder
    private var searchResults: some View {
        let presentation = model.presentation(for: scope)
        VStack(spacing: 0) {
            if let error = presentation.errorMessage, !presentation.retryLoadsNextPage {
                inlineRetry(
                    message: error,
                    offersVPNHelp: presentation.offersVPNHelp,
                    action: retrySelectedScope
                )
                .padding(.horizontal, PremiumLayout.screenPadding)
                .padding(.bottom, BubbleSpacing.s)
            }
            switch scope {
            case .tracks: trackResults
            case .artists: artistResults
            case .albums: albumResults
            case .playlists: playlistResults
            }
        }
    }

    private var scopePicker: some View {
        AdaptiveCategoryPicker(items: SearchScope.allCases, title: { $0.title },
                               label: L10n.text("search_type"), selection: $scope)
    }

    private var trackResults: some View {
        List {
            searchTopAnchor
            savedLyricsSection
            ForEach(model.tracks) { track in
                TrackRow(track: track, queue: model.tracks)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 6, leading: PremiumLayout.screenPadding,
                                             bottom: 6, trailing: PremiumLayout.screenPadding))
                    .onAppear {
                        if track.id == model.tracks.last?.id {
                            loadMore()
                        }
                    }
                    .swipeActions(edge: .trailing) {
                        Button {
                            add(track)
                        } label: {
                            Label(
                                L10n.text(
                                    libraryStore.contains(track)
                                        ? "added"
                                        : "add_to_library"
                                ),
                                systemImage:
                                    libraryStore.contains(track)
                                    ? "checkmark"
                                    : "plus"
                            )
                        }
                        .tint(settings.accent)
                        .disabled(
                            libraryStore.contains(track)
                                || pendingLibraryTrackIDs.contains(track.id)
                        )
                    }
            }

            resultsFooter
        }
        .listStyle(.plain)
        .environment(\.defaultMinListRowHeight, 0)
        .contentMargins(.top, 0, for: .scrollContent)
        .scrollContentBackground(.hidden)
        .scrollDismissesKeyboard(.interactively)
    }

    private var artistResults: some View {
        List {
            searchTopAnchor
            savedLyricsSection
            ForEach(model.artists) { artist in
                NavigationLink {
                    ArtistView(artist: artist.name, selectedArtist: artist)
                } label: {
                    searchArtistRow(artist)
                }
                .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 6, leading: PremiumLayout.screenPadding,
                                             bottom: 6, trailing: PremiumLayout.screenPadding))
                .onAppear {
                    if artist.id == model.artists.last?.id {
                        loadMoreArtists()
                    }
                }
            }

            resultsFooter
        }
        .listStyle(.plain)
        .environment(\.defaultMinListRowHeight, 0)
        .contentMargins(.top, 0, for: .scrollContent)
        .scrollContentBackground(.hidden)
        .scrollDismissesKeyboard(.interactively)
    }

    private var albumResults: some View {
        List {
            searchTopAnchor
            savedLyricsSection
            ForEach(model.albums) { album in
                NavigationLink {
                    AlbumDetailView(album: album)
                } label: {
                    searchAlbumRow(album)
                }
                .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 6, leading: PremiumLayout.screenPadding,
                                             bottom: 6, trailing: PremiumLayout.screenPadding))
                .contextMenu {
                    Button {
                        toggleAlbum(album)
                    } label: {
                        Label(
                            likedAlbumsStore.isFollowed(album)
                                ? "remove_album_from_library"
                                : "add_album_to_library",
                            systemImage: likedAlbumsStore.isFollowed(album)
                                ? "heart.slash"
                                : "heart"
                        )
                    }
                    .disabled(pendingAlbumIDs.contains(album.compositeID))
                    if let url = AlbumShareLinkBuilder.url(for: album) {
                        ShareLink(item: url) {
                            Label(L10n.text("share_link"),
                                systemImage: "square.and.arrow.up"
                            )
                        }
                    }
                }
                .onAppear {
                    if album.id == model.albums.last?.id {
                        loadMoreAlbums()
                    }
                }
            }
            resultsFooter
        }
        .listStyle(.plain)
        .environment(\.defaultMinListRowHeight, 0)
        .contentMargins(.top, 0, for: .scrollContent)
        .scrollContentBackground(.hidden)
        .scrollDismissesKeyboard(.interactively)
    }

    private var playlistResults: some View {
        List {
            searchTopAnchor
            savedLyricsSection
            ForEach(
                Array(model.playlists.enumerated()),
                id: \.element.searchIdentity
            ) { index, playlist in
                NavigationLink {
                    PlaylistDetailView(playlist: playlist)
                } label: {
                    searchPlaylistRow(playlist)
                }
                .buttonStyle(PremiumPressStyle())
                .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 6, leading: PremiumLayout.screenPadding,
                                             bottom: 6, trailing: PremiumLayout.screenPadding))
                .onAppear {
                    if playlist.searchIdentity
                        == model.playlists.last?.searchIdentity {
                        loadMorePlaylists()
                    }
                }
            }
            resultsFooter
        }
        .listStyle(.plain)
        .environment(\.defaultMinListRowHeight, 0)
        .contentMargins(.top, 0, for: .scrollContent)
        .scrollContentBackground(.hidden)
        .scrollDismissesKeyboard(.interactively)
    }

    @ViewBuilder
    private var resultsFooter: some View {
        let presentation = model.presentation(for: scope)
        if presentation.isLoading {
            ProgressView(L10n.text("loading_more"))
                .frame(maxWidth: .infinity)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 6, leading: PremiumLayout.screenPadding,
                                         bottom: 6, trailing: PremiumLayout.screenPadding))
        } else if let error = presentation.errorMessage, presentation.retryLoadsNextPage {
            inlineRetry(
                message: error,
                offersVPNHelp: presentation.offersVPNHelp,
                action: retrySelectedScope
            )
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: 6, leading: PremiumLayout.screenPadding,
                                     bottom: 6, trailing: PremiumLayout.screenPadding))
            .listRowSeparator(.hidden)
        } else if presentation.canLoadMore, presentation.errorMessage == nil {
            // A filtered/duplicate-only page may leave the last row unchanged,
            // so onAppear cannot be the only way to advance its cursor.
            Button(L10n.text("features.load_more"), action: loadMoreInSelectedScope)
                .buttonStyle(PremiumSecondaryButtonStyle())
                .frame(maxWidth: .infinity, alignment: .center)
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
        }
    }

    private func inlineRetry(
        message: String,
        offersVPNHelp: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            AppInlineMessageCard(
                message: message,
                systemImage: "exclamationmark.circle",
                actionTitle: L10n.text("action.retry"),
                action: action
            )
            if offersVPNHelp, networkMonitor.isReachable { VPNConnectionAdvice() }
        }
    }

    private var searchFieldShape: RoundedRectangle {
        RoundedRectangle(
            cornerRadius: PremiumLayout.controlRadius,
            style: .continuous
        )
    }

    private func searchArtistRow(_ artist: VKArtist) -> some View {
        AppGroupedRow(minHeight: 64) {
            HStack(spacing: BubbleSpacing.m) {
                ArtistArtwork(name: artist.name, url: ArtistArtworkPolicy.portraitURL(for: artist))
                VStack(alignment: .leading, spacing: BubbleSpacing.xs) {
                    Text(artist.name)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(L10n.text("artist"))
                        .font(BubbleType.metadata)
                        .foregroundStyle(.secondary)
                }
            }
        } trailing: {
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
    }

    private func searchAlbumRow(_ album: Album) -> some View {
        AppGroupedRow(minHeight: 64) {
            HStack(spacing: BubbleSpacing.m) {
                AsyncArtwork(url: album.artworkURL, size: 56)
                VStack(alignment: .leading, spacing: BubbleSpacing.xs) {
                    Text(
                        Album.isUsableTitle(album.title)
                            ? album.title
                            : L10n.text("album")
                    )
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    Text(album.artistText)
                        .font(BubbleType.metadata)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Text(L10n.trackCount(album.count))
                        .font(BubbleType.micro)
                        .foregroundStyle(.tertiary)
                }
            }
        } trailing: {
            if likedAlbumsStore.isFollowed(album) {
                Image(systemName: "heart.fill")
                    .foregroundStyle(settings.accent)
            }
        }
    }

    private func searchPlaylistRow(_ playlist: Playlist) -> some View {
        AppGroupedRow(minHeight: 64) {
            HStack(spacing: BubbleSpacing.m) {
                PlaylistArtworkView(
                    playlist: playlist,
                    size: 56,
                    showsSource: false
                )
                VStack(alignment: .leading, spacing: BubbleSpacing.xs) {
                    Text(playlist.title)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(L10n.trackCount(playlist.count))
                        .font(BubbleType.metadata)
                        .foregroundStyle(.secondary)
                    Text(L10n.format("from_0", playlist.source.title))
                        .font(BubbleType.micro)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        } trailing: {
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
    }

    private func scheduleSearch() {
        guard sessionStore.accessToken != nil else { return }
        switch scope {
        case .tracks: model.schedule(operation: search)
        case .artists: model.scheduleArtists(operation: searchArtists)
        case .albums: model.scheduleAlbums(operation: searchAlbums)
        case .playlists: model.schedulePlaylists(operation: searchPlaylists)
        }
    }

    private func submitSearch() {
        guard sessionStore.accessToken != nil else { return }
        switch scope {
        case .tracks: model.submit(operation: search)
        case .artists: model.submitArtists(operation: searchArtists)
        case .albums: model.submitAlbums(operation: searchAlbums)
        case .playlists: model.submitPlaylists(operation: searchPlaylists)
        }
    }

    private func retrySelectedScope() {
        guard sessionStore.accessToken != nil else { return }
        if model.presentation(for: scope).retryLoadsNextPage {
            loadMoreInSelectedScope()
        } else {
            switch scope {
            case .tracks: model.submit(operation: search)
            case .artists: model.submitArtists(operation: searchArtists)
            case .albums: model.submitAlbums(operation: searchAlbums)
            case .playlists: model.submitPlaylists(operation: searchPlaylists)
            }
        }
    }

    private func loadMoreInSelectedScope() {
        switch scope {
        case .tracks: loadMore()
        case .artists: loadMoreArtists()
        case .albums: loadMoreAlbums()
        case .playlists: loadMorePlaylists()
        }
    }

    private func loadSelectedScopeIfNeeded() {
        guard sessionStore.accessToken != nil,
              model.normalizedQuery.count >= SearchViewModel.minimumQueryLength else { return }
        switch scope {
        case .tracks where model.needsTrackSearch: model.submit(operation: search)
        case .artists where model.needsArtistSearch: model.submitArtists(operation: searchArtists)
        case .albums where model.needsAlbumSearch: model.submitAlbums(operation: searchAlbums)
        case .playlists where model.needsPlaylistSearch: model.submitPlaylists(operation: searchPlaylists)
        default: break
        }
    }

    private func search(
        query: String,
        offset: Int,
        count: Int
    ) async throws -> MusicPage<Track> {
        try await environment.withAuthorizedToken { token in
            try await environment.musicService.search(
                query: query,
                accessToken: token,
                offset: offset,
                count: count
            )
        }
    }

    private func searchArtists(
        query: String,
        offset: Int,
        count: Int
    ) async throws -> [VKArtist] {
        try await environment.withAuthorizedToken { token in
            try await environment.musicService.searchArtists(
                query: query,
                accessToken: token,
                offset: offset,
                count: count
            )
        }
    }

    private func searchAlbums(
        query: String,
        offset: Int,
        count: Int
    ) async throws -> MusicPage<Album> {
        try await environment.withAuthorizedToken { token in
            try await environment.musicService.searchAlbums(
                query: query,
                accessToken: token,
                offset: offset,
                count: count
            )
        }
    }

    private func searchPlaylists(
        query: String,
        offset: Int,
        count: Int
    ) async throws -> MusicPage<Playlist> {
        // Folded once here; matching itself runs in the Rust native core (core.rs).
        let needle = FoldedSearchQuery(query)
        // The library is filtered client-side, so a page without a match
        // says nothing about the next one: keep looking (a few pages) before
        // telling someone with more than 100 playlists there is no match.
        var filtered: [Playlist] = []
        var nextOffset: Int? = offset
        var pagesRead = 0
        while filtered.isEmpty, let current = nextOffset, pagesRead < 5 {
            let page = try await environment.withAuthorizedToken { token in
                try await environment.musicService.playlists(
                    accessToken: token,
                    offset: current,
                    count: count
                )
            }
            filtered = page.items.filter { playlist in
                needle.matches(playlist.title)
                    || (playlist.description.map(needle.matches) ?? false)
            }
            nextOffset = page.nextOffset.flatMap { $0 > current ? $0 : nil }
            pagesRead += 1
        }
        return MusicPage(
            items: filtered,
            totalCount: filtered.count,
            nextOffset: nextOffset
        )
    }

    private func add(_ track: Track) {
        guard sessionStore.accessToken != nil,
              pendingLibraryTrackIDs.insert(track.id).inserted else {
            return
        }
        Task {
            defer { pendingLibraryTrackIDs.remove(track.id) }
            if let added = await model.add(
                track,
                operation: { item in
                    try await environment.withAuthorizedToken { token in
                        try await environment.musicService.addToLibrary(
                            item,
                            accessToken: token
                        )
                    }
                }
            ) {
                libraryStore.markAdded(source: track, stored: added)
            }
        }
    }

    private func loadMore() {
        guard sessionStore.accessToken != nil else { return }
        Task {
            await model.loadMore(operation: search)
        }
    }

    private func loadMoreArtists() {
        guard sessionStore.accessToken != nil else { return }
        Task {
            await model.loadMoreArtists(operation: searchArtists)
        }
    }

    private func loadMoreAlbums() {
        guard sessionStore.accessToken != nil else { return }
        Task {
            await model.loadMoreAlbums(operation: searchAlbums)
        }
    }

    private func loadMorePlaylists() {
        guard sessionStore.accessToken != nil else { return }
        Task {
            await model.loadMorePlaylists(operation: searchPlaylists)
        }
    }

    private func toggleAlbum(_ album: Album) {
        guard pendingAlbumIDs.insert(album.compositeID).inserted else {
            return
        }
        let desired = !likedAlbumsStore.isFollowed(album)
        Task {
            defer { pendingAlbumIDs.remove(album.compositeID) }
            do {
                try await environment.withAuthorizedToken { token in
                    try await environment.musicService.toggleAlbumFollow(
                        album,
                        follow: desired,
                        accessToken: token
                    )
                }
                if desired {
                    likedAlbumsStore.markFollowed(album)
                } else {
                    likedAlbumsStore.markUnfollowed(album)
                }
                NotificationCenter.default.post(
                    name: .likedAlbumsDidChange,
                    object: nil
                )
            } catch {
                model.actionErrorMessage = error.localizedDescription
            }
        }
    }
}

/// Binds system search chrome for the regular Search tab on iOS 26.0+ when
/// the system tab bar is in use. Classic / legacy dock keeps the inline field.
private struct SystemSearchTabModifier: ViewModifier {
    @Binding var query: String
    @Binding var isPresented: Bool
    let onSubmit: () -> Void
    var isEnabled: Bool = true

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *), isEnabled {
            content
                .searchable(
                    text: $query,
                    isPresented: $isPresented,
                    placement: .automatic,
                    prompt: Text(
                        L10n.text(
                            "track_artist_album_or_playlist"
                        )
                    )
                )
                .onSubmit(of: .search, onSubmit)
        } else {
            content
        }
    }
}

private extension Playlist {
    var searchIdentity: String {
        "\(ownerID)_\(id)"
    }
}

private struct SearchStatusView: View {
    let title: String
    let systemImage: String
    let description: String
    var descriptionIsLocalizedKey = true
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil

    var body: some View {
        AppStatusPanel(
            title: title,
            systemImage: systemImage,
            description: description,
            descriptionIsLocalizedKey: descriptionIsLocalizedKey,
            actionTitle: actionTitle,
            action: action
        )
    }
}
