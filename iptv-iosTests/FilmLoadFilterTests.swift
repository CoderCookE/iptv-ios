// FilmLoadFilterTests.swift
//
// Tests for applying the Settings filters DURING On Demand's
// catalog load (see FilmLoadFilter / FilmCatalog's
// fetchFilteredPage, and FilmPreloadBuilder in
// AppPreload.swift):
//
//  - A restrictive filter returns only matching films from
//    the paging scan, and counts the toggle-hidden ones it
//    passed over (the count the catalog's "hidden by
//    filters" note is built from).
//  - Filtered paging is complete and non-overlapping across
//    slices: continuing from a slice's nextOffset yields the
//    rest of the matching set exactly once — the contract
//    the preload adoption relies on (the tab resumes the
//    scan where the warmed slice stopped).
//  - The signature is stable for the same Settings state and
//    moves when any input changes — a toggle flip is what
//    makes the loaded catalog stale and triggers its reload.
//  - The preload builder produces the same filter (and
//    signature) as the tab builds from the same state, and
//    the preload's warmed slice is exactly the first slice
//    of the tab's own filtered load.
//
// The derived rails are built from the held catalog, so a
// film the load filtered out can never reach a rail — the
// rails-derive-from-the-filtered-set property is pinned here
// at the level the rails read: the held set itself.

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

@MainActor
struct FilmLoadFilterTests {

    // MARK: - Fixtures

    private func makeContainer() throws -> ModelContainer {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        return try ModelContainer(
            for: VodFilm.self, UserPlaylist.self, OnDemandSource.self, ViewingProfile.self,
            configurations: config)
    }

    private func film(_ key: String, title: String, group: String = "Movies",
                      slug: String, format: String) -> VodFilm {
        let url = "https://files.example/\(key).\(format)"
        return VodFilm(
            key: key, title: title, group: group, fileURL: url, format: format,
            sources: [VodFilmSource(url: url, format: format, playlistSlug: slug)])
    }

    /// The fixture store, in title order:
    ///   Alpha Film   — v1 mp4, Movies: passes the default filter.
    ///   Beta Show    — v1 mp4, TV group: mode-excluded in Movies.
    ///   Delta Film   — "off" playlist mp4: source-excluded.
    ///   Epsilon Film — v1 webm-only: passes default; toggle-hidden
    ///                  under Hide WEBM-only.
    ///   Eta Film     — v1 mkv: passes default, and passes
    ///                  Local only too (MKV plays in the VLC
    ///                  player — see PlaybackRouting).
    ///   Gamma Film   — v1 mp4, Adult group: excluded while
    ///                  Adult is hidden.
    ///   Zeta Film    — slug-less mp4: stays visible (no source
    ///                  to check it against).
    private func seedStore(_ context: ModelContext) throws {
        context.insert(film("a", title: "Alpha Film", slug: "v1", format: "mp4"))
        context.insert(film("b", title: "Beta Show", group: "TV Shows", slug: "v1", format: "mp4"))
        context.insert(film("d", title: "Delta Film", slug: "off", format: "mp4"))
        context.insert(film("e", title: "Epsilon Film", slug: "v1", format: "webm"))
        context.insert(film("eta", title: "Eta Film", slug: "v1", format: "mkv"))
        context.insert(film("g", title: "Gamma Film", group: "Adult", slug: "v1", format: "mp4"))
        context.insert(VodFilm(
            key: "z", title: "Zeta Film", fileURL: "https://files.example/z.mp4", format: "mp4",
            sources: [VodFilmSource(url: "https://files.example/z.mp4", format: "mp4", playlistSlug: "")]))
        try context.save()
    }

    private var defaultFilter: FilmLoadFilter {
        FilmLoadFilter(sourceIds: ["v1"], mode: "movies", localOnly: false,
                       hideWebmOnly: false, hideUnplayable: true, adultVisible: false)
    }

    // MARK: - Filtered paging

    @Test func restrictiveFilterReturnsOnlyMatchingFilms() throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        try seedStore(context)

        let slice = FilmCatalog.fetchFilteredPage(filter: defaultFilter, offset: 0, in: context)
        #expect(slice.isExhausted)
        #expect(slice.films.map(\.key) == ["a", "e", "eta", "z"])
        #expect(slice.toggleHiddenCount == 0)
    }

    @Test func modeFilterSelectsTvTitles() throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        try seedStore(context)

        var tv = defaultFilter
        tv.mode = "tv"
        let slice = FilmCatalog.fetchFilteredPage(filter: tv, offset: 0, in: context)
        #expect(slice.films.map(\.key) == ["b"])
    }

    @Test func playbackTogglesHideAndCountAtLoad() throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        try seedStore(context)

        var noWebm = defaultFilter
        noWebm.hideWebmOnly = true
        var slice = FilmCatalog.fetchFilteredPage(filter: noWebm, offset: 0, in: context)
        #expect(slice.films.map(\.key) == ["a", "eta", "z"])
        #expect(slice.toggleHiddenCount == 1)

        var localOnly = defaultFilter
        localOnly.localOnly = true
        slice = FilmCatalog.fetchFilteredPage(filter: localOnly, offset: 0, in: context)
        // mkv and webm are not NATIVELY playable, but both
        // play in the app through the VLC player, so Local
        // only — which filters on "playable in the app" —
        // hides neither of them now.
        #expect(slice.films.map(\.key) == ["a", "e", "eta", "z"])
        #expect(slice.toggleHiddenCount == 0)
    }

    @Test func adultTitlesLoadWhenAdultIsVisible() throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        try seedStore(context)

        var adult = defaultFilter
        adult.adultVisible = true
        let slice = FilmCatalog.fetchFilteredPage(filter: adult, offset: 0, in: context)
        #expect(slice.films.map(\.key) == ["a", "e", "eta", "g", "z"])
    }

    @Test func filteredPagingIsCompleteAndNonOverlapping() throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        try seedStore(context)

        // Small raw pages and a small slice limit, so the scan
        // crosses several raw pages and several slices.
        var collected: [String] = []
        var offset = 0
        while true {
            let slice = FilmCatalog.fetchFilteredPage(
                filter: defaultFilter, offset: offset, limit: 2, scanPageSize: 3, in: context)
            collected.append(contentsOf: slice.films.map(\.key))
            offset = slice.nextOffset
            if slice.isExhausted { break }
        }
        #expect(collected == ["a", "e", "eta", "z"])
        #expect(Set(collected).count == collected.count)
    }

    // MARK: - Signature

    @Test func signatureIsStableAndMovesWithEveryInput() {
        let base = defaultFilter
        #expect(base.signature == defaultFilter.signature)

        var bySources = base; bySources.sourceIds = ["v2"]
        #expect(bySources.signature != base.signature)
        var byMode = base; byMode.mode = "tv"
        #expect(byMode.signature != base.signature)
        var byLocal = base; byLocal.localOnly = true
        #expect(byLocal.signature != base.signature)
        var byWebm = base; byWebm.hideWebmOnly = true
        #expect(byWebm.signature != base.signature)
        var byUnplayable = base; byUnplayable.hideUnplayable = false
        #expect(byUnplayable.signature != base.signature)
        var byAdult = base; byAdult.adultVisible = true
        #expect(byAdult.signature != base.signature)
    }

    // MARK: - Preload builder equivalence

    @Test func preloadBuilderMatchesTheTabsFilterForTheSameState() throws {
        let suiteName = "FilmLoadFilterTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let container = try makeContainer()
        let context = ModelContext(container)
        context.insert(UserPlaylist(slug: "v1", name: "VOD", url: "https://x/v1.m3u", kind: .vod))
        context.insert(UserPlaylist(slug: "off1", name: "Off", url: "https://x/off.m3u", kind: .vod, isEnabled: false))
        context.insert(UserPlaylist(slug: "live1", name: "Live", url: "https://x/l.m3u", kind: .live))
        try context.save()
        ProfileStore.ensureDefaultProfile(context: context)

        defaults.set("tv", forKey: AppSettingsKey.moviesOrTV)
        defaults.set(true, forKey: AppSettingsKey.localOnly)

        let built = FilmPreloadBuilder.loadFilter(context: context, defaults: defaults)
        // The tab builds its filter from the same state: the
        // enabled VOD playlist only (the switched-off and the
        // live playlists are not On Demand sources), TV mode,
        // Local only on, the other toggles at their defaults.
        let tabs = FilmLoadFilter(sourceIds: ["v1"], mode: "tv", localOnly: true,
                                  hideWebmOnly: false, hideUnplayable: true, adultVisible: false)
        #expect(built == tabs)
        #expect(built.signature == tabs.signature)
    }

    // MARK: - Preload warming == tab load

    @Test func preloadSliceIsTheFirstSliceOfTheTabLoad() throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        try seedStore(context)

        // What the preload warms (its live film read)…
        let warmed = PreloadWork.live.filmPage(defaultFilter, context)
        // …is exactly the first slice of the tab's own filtered
        // load, and the tab's continuation from the warmed
        // slice's offset yields the rest with no overlap.
        let first = FilmCatalog.fetchFilteredPage(filter: defaultFilter, offset: 0, in: context)
        #expect(warmed.films.map(\.key) == first.films.map(\.key))
        #expect(warmed.toggleHiddenCount == first.toggleHiddenCount)
        #expect(warmed.nextOffset == first.nextOffset)
        #expect(warmed.isComplete == first.isExhausted)
    }
}
