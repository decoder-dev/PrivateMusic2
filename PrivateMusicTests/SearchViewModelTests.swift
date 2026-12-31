import XCTest
@testable import PrivateMusic

@MainActor
final class SearchViewModelTests: XCTestCase {
    func testVPNAdviceClearsOnRetryAndDoesNotReplaceAuthenticationErrors() async {
        let context = makeModel(debounce: .zero)
        defer { context.defaults.removePersistentDomain(forName: context.suite) }
        context.model.query = "music"
        context.model.submit { _, _, _ in throw APIError.timedOut }
        await waitUntil { context.model.errorMessage != nil }
        XCTAssertTrue(context.model.failureOffersVPNHelp)

        context.model.submit { _, _, _ in throw APIError.unauthorized }
        XCTAssertFalse(context.model.failureOffersVPNHelp)
        await waitUntil { context.model.errorMessage != nil }
        XCTAssertFalse(context.model.failureOffersVPNHelp)

        context.model.submit { _, _, _ in Self.page(items: [Self.track(id: 1)]) }
        await waitUntil { context.model.state == .results }
        XCTAssertFalse(context.model.failureOffersVPNHelp)
    }

    func testAlbumAndPlaylistFailuresKeepTheirOwnTroubleshootingState() async {
        let context = makeModel(debounce: .zero)
        defer { context.defaults.removePersistentDomain(forName: context.suite) }
        context.model.query = "music"
        context.model.submitAlbums { _, _, _ in throw URLError(.cannotConnectToHost) }
        await waitUntil { context.model.albumErrorMessage != nil }
        XCTAssertTrue(context.model.failureOffersVPNHelp)
        context.model.albumErrorMessage = nil

        context.model.submitPlaylists { _, _, _ in
            throw APIError.server(code: 15, message: "Unavailable")
        }
        await waitUntil { context.model.playlistErrorMessage != nil }
        XCTAssertFalse(context.model.failureOffersVPNHelp)
        context.model.submitPlaylists { _, _, _ in throw APIError.timedOut }
        await waitUntil { context.model.playlistErrorMessage != nil }
        XCTAssertTrue(context.model.failureOffersVPNHelp)
    }

    func testShortQueryStaysInHintStateWithoutCallingService() async {
        let context = makeModel()
        defer {
            context.defaults.removePersistentDomain(forName: context.suite)
        }
        var requestCount = 0
        context.model.query = "a"

        context.model.schedule { _, _, _ in
            requestCount += 1
            return Self.page(items: [])
        }
        try? await Task.sleep(for: .milliseconds(40))

        XCTAssertEqual(context.model.state, .needsMoreCharacters)
        XCTAssertEqual(requestCount, 0)
        XCTAssertNil(context.model.errorMessage)
    }

    func testClearingQueryCancelsHiddenCollectionsAndRejectsLateResponses() async {
        let context = makeModel(debounce: .zero)
        defer { context.defaults.removePersistentDomain(forName: context.suite) }
        var albumReply: CheckedContinuation<MusicPage<Album>, Never>?
        var playlistReply: CheckedContinuation<MusicPage<Playlist>, Never>?
        var albumsCancelled = false
        var playlistsCancelled = false
        var finished = 0
        context.model.query = "music"
        context.model.submitAlbums { _, _, _ in
            let page = await withCheckedContinuation { albumReply = $0 }
            albumsCancelled = Task.isCancelled
            finished += 1
            return page
        }
        context.model.submitPlaylists { _, _, _ in
            let page = await withCheckedContinuation { playlistReply = $0 }
            playlistsCancelled = Task.isCancelled
            finished += 1
            return page
        }
        await waitUntil { albumReply != nil && playlistReply != nil }
        XCTAssertNotNil(albumReply)
        XCTAssertNotNil(playlistReply)
        context.model.query = ""
        context.model.submit { _, _, _ in
            XCTFail("An empty query must not start a track request")
            return Self.page(items: [])
        }
        albumReply?.resume(returning: MusicPage(items: [Album(id: 1, ownerID: 10,
            title: "Old", count: 1)], totalCount: 1, nextOffset: nil))
        playlistReply?.resume(returning: Self.playlistPage(items: [Self.playlist(id: 1, title: "Old")]))
        await waitUntil { finished == 2 }
        for _ in 0..<10 { await Task.yield() }
        XCTAssertTrue(albumsCancelled)
        XCTAssertTrue(playlistsCancelled)
        XCTAssertTrue(context.model.albums.isEmpty)
        XCTAssertTrue(context.model.playlists.isEmpty)
        XCTAssertFalse(context.model.isLoadingAlbums)
        XCTAssertFalse(context.model.isLoadingPlaylists)
        XCTAssertNil(context.model.albumErrorMessage)
        XCTAssertNil(context.model.playlistErrorMessage)
        XCTAssertEqual(context.model.state, .idle)
    }

    func testNewQueryCancelsInFlightSearchAndKeepsLatestResults() async {
        let context = makeModel(debounce: .zero)
        defer {
            context.defaults.removePersistentDomain(forName: context.suite)
        }
        var requestedQueries: [String] = []
        let operation: SearchViewModel.SearchOperation = { query, _, _ in
            requestedQueries.append(query)
            if query == "first" {
                try await Task.sleep(for: .milliseconds(250))
                return Self.page(items: [Self.track(id: 1)])
            }
            return Self.page(items: [Self.track(id: 2)])
        }

        context.model.query = "first"
        context.model.submit(operation: operation)
        await waitUntil { requestedQueries.contains("first") }

        context.model.query = "second"
        context.model.submit(operation: operation)
        await waitUntil {
            context.model.tracks.first?.id == Self.track(id: 2).id
        }

        XCTAssertEqual(context.model.tracks.map(\.id), ["10_2"])
        XCTAssertEqual(context.model.state, .results)
        XCTAssertNil(context.model.errorMessage)
    }

    func testCancelledTransportDoesNotBecomeVisibleError() async {
        let context = makeModel(debounce: .zero)
        defer {
            context.defaults.removePersistentDomain(forName: context.suite)
        }
        context.model.query = "query"

        context.model.submit { _, _, _ in
            throw URLError(.cancelled)
        }
        await waitUntil { !context.model.isLoading }

        XCTAssertNil(context.model.errorMessage)
        XCTAssertNotEqual(
            context.model.state,
            .failure(URLError(.cancelled).localizedDescription)
        )
    }

    func testEmptyResponseProducesEmptyStateForCompletedQuery() async {
        let context = makeModel(debounce: .zero)
        defer {
            context.defaults.removePersistentDomain(forName: context.suite)
        }
        context.model.query = "missing"

        context.model.submit { _, _, _ in
            Self.page(items: [])
        }
        await waitUntil { !context.model.isLoading }

        XCTAssertEqual(context.model.state, .empty)
        XCTAssertTrue(context.model.tracks.isEmpty)
    }

    func testPlaylistResultsProduceResultsStateAndRecentQuery() async {
        let context = makeModel(debounce: .zero)
        defer {
            context.defaults.removePersistentDomain(forName: context.suite)
        }
        context.model.query = "road"

        context.model.submitPlaylists { query, _, _ in
            Self.playlistPage(items: [
                Self.playlist(id: 1, title: "Road Mix"),
                Self.playlist(id: 2, title: "Evening")
            ].filter {
                $0.title.localizedCaseInsensitiveContains(query)
            })
        }
        await waitUntil { !context.model.isLoadingPlaylists }

        XCTAssertEqual(context.model.playlists.map(\.title), ["Road Mix"])
        XCTAssertEqual(context.model.state, .results)
        XCTAssertEqual(context.model.recentQueries.first, "road")
    }

    func testChangingQueryResetsPaginationLoadingState() async {
        let context = makeModel(debounce: .seconds(1))
        defer {
            context.defaults.removePersistentDomain(forName: context.suite)
        }
        context.model.query = "initial"
        context.model.submit { _, _, _ in
            Self.page(
                items: [Self.track(id: 1)],
                nextOffset: 100
            )
        }
        await waitUntil { context.model.state == .results }

        let pagination = Task { @MainActor in
            await context.model.loadMore { _, _, _ in
                try await Task.sleep(for: .milliseconds(250))
                return Self.page(items: [Self.track(id: 2)])
            }
        }
        await waitUntil { context.model.isLoadingMore }

        context.model.query = "replacement"
        context.model.schedule { _, _, _ in
            Self.page(items: [])
        }

        XCTAssertFalse(context.model.isLoadingMore)
        pagination.cancel()
    }

    func testHistoryIsTrimmedDeduplicatedAndLimited() {
        let values = [
            " Song ",
            "song",
            "",
            "a",
            "Two",
            "Three",
            "Four",
            "Five",
            "Six",
            "Seven",
            "Eight",
            "Nine",
            "Ten",
            "Eleven"
        ]

        let normalized = SearchViewModel.normalizedHistory(values)

        XCTAssertEqual(normalized.first, "Song")
        XCTAssertEqual(normalized.count, 10)
        XCTAssertEqual(
            normalized.filter {
                $0.localizedCaseInsensitiveCompare("song") == .orderedSame
            }.count,
            1
        )
    }

    func testCategoryStatusDoesNotLeakAcrossHiddenSearches() async {
        let context = makeModel(debounce: .zero)
        defer { context.defaults.removePersistentDomain(forName: context.suite) }
        let model = context.model
        model.query = "music"
        model.submit { _, _, _ in throw APIError.timedOut }
        model.submitArtists { _, _, _ in [VKArtist(id: "artist-1", name: "Mock Artist")] }
        model.submitAlbums { _, _, _ in
            MusicPage(items: [Album(id: 1, ownerID: 10, title: "Test", count: 1)],
                      totalCount: 1, nextOffset: nil)
        }
        model.submitPlaylists { _, _, _ in Self.playlistPage(items: []) }
        await waitUntil {
            !model.isLoading && !model.isLoadingArtists && !model.isLoadingAlbums && !model.isLoadingPlaylists
        }

        guard case .failure = model.presentation(for: .tracks).state else {
            return XCTFail("Track failure should still be visible with an album result")
        }
        XCTAssertTrue(model.presentation(for: .tracks).offersVPNHelp)
        XCTAssertEqual(model.presentation(for: .artists).state, .results)
        XCTAssertNil(model.presentation(for: .artists).errorMessage)
        XCTAssertFalse(model.presentation(for: .artists).offersVPNHelp)
        XCTAssertEqual(model.presentation(for: .albums).state, .results)
        XCTAssertNil(model.presentation(for: .albums).errorMessage)
        XCTAssertFalse(model.presentation(for: .albums).offersVPNHelp)
        XCTAssertEqual(model.presentation(for: .playlists).state, .empty)

        model.query = "another"
        // This is the frame before SwiftUI schedules the new search.
        XCTAssertNotEqual(model.presentation(for: .albums).state, .results)
        XCTAssertNil(model.presentation(for: .tracks).errorMessage)
    }

    func testEmptyPlaylistPageCanContinueAndRetryTheSameCursor() async {
        let context = makeModel(debounce: .zero)
        defer { context.defaults.removePersistentDomain(forName: context.suite) }
        let model = context.model
        model.query = "test"
        model.submitPlaylists { _, _, _ in Self.playlistPage(items: [], nextOffset: 500) }
        await waitUntil { !model.isLoadingPlaylists }
        XCTAssertEqual(model.presentation(for: .playlists).state, .empty)
        XCTAssertTrue(model.presentation(for: .playlists).canLoadMore)

        await model.loadMorePlaylists { _, offset, _ in
            XCTAssertEqual(offset, 500)
            throw APIError.timedOut
        }
        let failure = model.presentation(for: .playlists)
        guard case .failure = failure.state else { return XCTFail("Page failure not shown") }
        XCTAssertTrue(failure.retryLoadsNextPage)
        XCTAssertTrue(failure.canLoadMore)
        XCTAssertTrue(failure.offersVPNHelp)

        await model.loadMorePlaylists { _, offset, _ in
            XCTAssertEqual(offset, 500)
            return Self.playlistPage(items: [Self.playlist(id: 12, title: "Mock")])
        }
        let success = model.presentation(for: .playlists)
        XCTAssertEqual(success.state, .results)
        XCTAssertNil(success.errorMessage)
        XCTAssertFalse(success.canLoadMore)
        XCTAssertFalse(success.retryLoadsNextPage)
    }

    func testCollectionLoadingStateIsScopedAndCancellationIsNotAnError() async {
        let context = makeModel(debounce: .zero)
        defer { context.defaults.removePersistentDomain(forName: context.suite) }
        let model = context.model
        model.query = "test"
        var pending: CheckedContinuation<MusicPage<Album>, Never>?
        model.submit { _, _, _ in Self.page(items: [Self.track(id: 1)]) }
        model.submitAlbums { _, _, _ in
            await withCheckedContinuation { pending = $0 }
        }
        await waitUntil { !model.isLoading && pending != nil }
        XCTAssertEqual(model.presentation(for: .tracks).state, .results)
        XCTAssertEqual(model.presentation(for: .albums).state, .loading)
        XCTAssertFalse(model.needsAlbumSearch, "Switching back must not restart an in-flight request")
        if let pending {
            pending.resume(returning: MusicPage(items: [], totalCount: 0, nextOffset: nil))
        } else {
            XCTFail("Album operation did not start")
        }
        await waitUntil { !model.isLoadingAlbums }
        XCTAssertEqual(model.presentation(for: .albums).state, .empty)

        model.submitPlaylists { _, _, _ in throw URLError(.cancelled) }
        await waitUntil { !model.isLoadingPlaylists }
        XCTAssertFalse(model.presentation(for: .playlists).isLoading)
        XCTAssertNil(model.presentation(for: .playlists).errorMessage)
    }

    func testAlbumOnlySearchRecordsSuccessfulQueryButNotEmptyResult() async {
        let context = makeModel(debounce: .zero)
        defer { context.defaults.removePersistentDomain(forName: context.suite) }
        let model = context.model
        model.query = "album only"
        model.submitAlbums { _, _, _ in
            MusicPage(items: [Album(id: 1, ownerID: 10, title: "Mock", count: 1)],
                      totalCount: 1, nextOffset: nil)
        }
        await waitUntil { !model.isLoadingAlbums }
        XCTAssertEqual(model.presentation(for: .albums).state, .results)
        XCTAssertEqual(model.presentation(for: .tracks).state, .idle)
        XCTAssertEqual(model.recentQueries.first, "album only")
        model.query = "not found"
        model.submitAlbums { _, _, _ in MusicPage(items: [], totalCount: 0, nextOffset: nil) }
        await waitUntil { !model.isLoadingAlbums }
        XCTAssertEqual(model.presentation(for: .albums).state, .empty)
        XCTAssertEqual(model.recentQueries, ["album only"])
        model.query = "next page"
        model.submitAlbums { _, _, _ in MusicPage(items: [], totalCount: 1, nextOffset: 50) }
        await waitUntil { !model.isLoadingAlbums }
        XCTAssertEqual(model.recentQueries, ["album only"])
        await model.loadMoreAlbums { _, offset, _ in
            XCTAssertEqual(offset, 50)
            return MusicPage(items: [Album(id: 2, ownerID: 10, title: "Mock", count: 1)],
                             totalCount: 1, nextOffset: nil)
        }
        XCTAssertEqual(model.recentQueries.first, "next page")
    }

    func testArtistSearchUsesServerIdentityNotTrackNames() async {
        let context = makeModel(debounce: .zero)
        defer { context.defaults.removePersistentDomain(forName: context.suite) }
        let model = context.model
        model.query = "  Example  "
        let first = VKArtist(id: "first", name: "Same Name")
        let second = VKArtist(id: "second", name: "Same Name")
        model.submit { _, _, _ in Self.page(items: [Self.track(id: 1)]) }
        await waitUntil { !model.isLoading }
        XCTAssertEqual(model.presentation(for: .artists).state, .idle)
        model.submitArtists { query, offset, count in
            XCTAssertEqual(query, "Example")
            XCTAssertEqual(offset, 0)
            XCTAssertEqual(count, SearchViewModel.artistPageSize)
            return [first, first, second, VKArtist(id: "", name: "Invalid")]
        }
        await waitUntil { !model.isLoadingArtists }
        XCTAssertEqual(model.artists, [first, second])
        XCTAssertEqual(model.presentation(for: .artists).state, .results)
        XCTAssertEqual(model.presentation(for: .tracks).state, .results)
        XCTAssertFalse(model.needsArtistSearch)
        // A short page does not prove exhaustion: the service returns no total.
        XCTAssertTrue(model.presentation(for: .artists).canLoadMore)
        await model.loadMoreArtists { _, offset, _ in
            XCTAssertEqual(offset, 4)
            return []
        }
        XCTAssertFalse(model.presentation(for: .artists).canLoadMore)
        XCTAssertEqual(model.recentQueries.first, "Example")
    }

    func testArtistPaginationDeduplicatesByIDAndRetriesSameCursor() async {
        let context = makeModel(debounce: .zero)
        defer { context.defaults.removePersistentDomain(forName: context.suite) }
        let model = context.model
        model.query = "artist"
        let pageSize = SearchViewModel.artistPageSize
        let firstPage = (0..<pageSize).map { VKArtist(id: "artist-\($0)", name: "Mock \($0)") }
        model.submitArtists { _, _, _ in firstPage }
        await waitUntil { !model.isLoadingArtists }
        XCTAssertTrue(model.presentation(for: .artists).canLoadMore)
        XCTAssertEqual(model.artists.count, pageSize)

        await model.loadMoreArtists { _, offset, _ in
            XCTAssertEqual(offset, pageSize)
            throw APIError.timedOut
        }
        let failed = model.presentation(for: .artists)
        XCTAssertEqual(failed.state, .results)
        XCTAssertNotNil(failed.errorMessage)
        XCTAssertTrue(failed.offersVPNHelp)
        XCTAssertTrue(failed.retryLoadsNextPage)
        XCTAssertTrue(failed.canLoadMore)

        let next = VKArtist(id: "another", name: "Mock 0")
        await model.loadMoreArtists { _, offset, _ in
            XCTAssertEqual(offset, pageSize)
            return Array(firstPage.dropLast()) + [next]
        }
        XCTAssertEqual(model.artists.count, pageSize + 1)
        XCTAssertEqual(model.artists.last, next)
        XCTAssertNil(model.presentation(for: .artists).errorMessage)
        XCTAssertFalse(model.presentation(for: .artists).offersVPNHelp)
        XCTAssertTrue(model.presentation(for: .artists).canLoadMore)

        await model.loadMoreArtists { _, offset, _ in
            XCTAssertEqual(offset, pageSize * 2)
            return firstPage
        }
        XCTAssertEqual(model.artists.count, pageSize + 1)
        XCTAssertFalse(model.presentation(for: .artists).canLoadMore, "Repeated full page must terminate pagination")
    }

    func testArtistDebounceAndChangedQueryCancelPendingResult() async {
        let context = makeModel(debounce: .seconds(60))
        defer { context.defaults.removePersistentDomain(forName: context.suite) }
        let model = context.model
        var debouncedCalled = false
        model.query = "initial"
        model.scheduleArtists { _, _, _ in
            debouncedCalled = true
            return []
        }
        model.query = "old"
        var reply: CheckedContinuation<[VKArtist], Never>?
        var wasCancelled = false
        model.submitArtists { _, _, _ in
            let result = await withCheckedContinuation { reply = $0 }
            wasCancelled = Task.isCancelled
            return result
        }
        await waitUntil { reply != nil }
        XCTAssertNotNil(reply)
        XCTAssertFalse(debouncedCalled)
        model.query = "new"
        model.submitArtists { _, _, _ in [VKArtist(id: "new", name: "New")] }
        reply?.resume(returning: [VKArtist(id: "old", name: "Old")])
        await waitUntil { wasCancelled && !model.isLoadingArtists }
        XCTAssertTrue(wasCancelled)
        XCTAssertEqual(model.artists.map(\.id), ["new"])
        XCTAssertNil(model.artistErrorMessage)
        model.query = ""
        XCTAssertEqual(model.presentation(for: .artists).state, .idle)
        XCTAssertTrue(model.artists.isEmpty)
    }

    func testArtistPaginationCancellationCannotAppendToANewQuery() async {
        let context = makeModel(debounce: .zero)
        defer { context.defaults.removePersistentDomain(forName: context.suite) }
        let model = context.model
        model.query = "initial"
        let firstPage = (0..<SearchViewModel.artistPageSize).map {
            VKArtist(id: "artist-\($0)", name: "Mock \($0)")
        }
        model.submitArtists { _, _, _ in firstPage }
        await waitUntil { !model.isLoadingArtists }
        var reply: CheckedContinuation<[VKArtist], Never>?
        var wasCancelled = false
        let pagination = Task { @MainActor in
            await model.loadMoreArtists { _, _, _ in
                let result = await withCheckedContinuation { reply = $0 }
                wasCancelled = Task.isCancelled
                return result
            }
        }
        await waitUntil { reply != nil }
        XCTAssertTrue(model.isLoadingMoreArtists)
        model.query = "replacement"
        XCTAssertFalse(model.isLoadingMoreArtists)
        model.submitArtists { _, _, _ in [VKArtist(id: "replacement", name: "Replacement")] }
        reply?.resume(returning: [VKArtist(id: "stale", name: "Stale")])
        await pagination.value
        await waitUntil { !model.isLoadingArtists }
        XCTAssertTrue(wasCancelled)
        XCTAssertEqual(model.artists.map(\.id), ["replacement"])
        XCTAssertNil(model.artistErrorMessage)
    }

    func testArtistFailureRetryDoesNotAffectOtherScopes() async {
        let context = makeModel(debounce: .zero)
        defer { context.defaults.removePersistentDomain(forName: context.suite) }
        let model = context.model
        model.query = "music"
        model.submit { _, _, _ in Self.page(items: [Self.track(id: 17)]) }
        model.submitArtists { _, _, _ in throw APIError.timedOut }
        await waitUntil { !model.isLoading && !model.isLoadingArtists }
        guard case .failure = model.presentation(for: .artists).state else {
            return XCTFail("Artists must expose their own request failure")
        }
        XCTAssertTrue(model.presentation(for: .artists).offersVPNHelp)
        XCTAssertFalse(model.presentation(for: .artists).retryLoadsNextPage)
        XCTAssertEqual(model.presentation(for: .tracks).state, .results)
        model.submitArtists { _, _, _ in throw URLError(.cancelled) }
        await waitUntil { !model.isLoadingArtists }
        XCTAssertNil(model.artistErrorMessage)
        XCTAssertFalse(model.presentation(for: .artists).offersVPNHelp)
        model.submitArtists { _, _, _ in [VKArtist(id: "one", name: "One")] }
        await waitUntil { !model.isLoadingArtists }
        XCTAssertEqual(model.presentation(for: .artists).state, .results)
        XCTAssertEqual(model.tracks.map(\.id), ["10_17"])
    }

    private func makeModel(
        debounce: Duration = .milliseconds(10)
    ) -> (
        model: SearchViewModel,
        defaults: UserDefaults,
        suite: String
    ) {
        let suite = "SearchViewModelTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        return (
            SearchViewModel(
                defaults: defaults,
                debounceDuration: debounce
            ),
            defaults,
            suite
        )
    }

    private func waitUntil(
        timeout: TimeInterval = 2,
        condition: @MainActor () -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            try? await Task.sleep(for: .milliseconds(15))
        }
    }

    private nonisolated static func page(
        items: [Track],
        nextOffset: Int? = nil
    ) -> MusicPage<Track> {
        MusicPage(
            items: items,
            totalCount: items.count,
            nextOffset: nextOffset
        )
    }

    private nonisolated static func playlistPage(
        items: [Playlist],
        nextOffset: Int? = nil
    ) -> MusicPage<Playlist> {
        MusicPage(
            items: items,
            totalCount: items.count,
            nextOffset: nextOffset
        )
    }

    private nonisolated static func track(id: Int) -> Track {
        Track(
            trackID: id,
            ownerID: 10,
            title: "Track \(id)",
            artist: "Artist",
            duration: 180,
            streamURL: nil,
            artworkURL: nil
        )
    }

    private nonisolated static func playlist(
        id: Int,
        title: String
    ) -> Playlist {
        Playlist(
            id: id,
            ownerID: 10,
            title: title,
            count: 12
        )
    }
}
