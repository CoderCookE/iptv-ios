// FilmCatalogStoreTests.swift
//
// Tests for the background film catalog store
// (FilmCatalogStore in FilmCatalog.swift), which took over
// On Demand's filtered paging from the @MainActor
// FilmCatalog.fetchFilteredPage after the Dec 8 Instruments
// capture showed the scan still hanging the main thread —
// the title sort has no index, so each offset page re-sorts
// the whole store through a SQLite sorter B-tree, and the
// filter pass walked faulted @Model rows, all on Thread 1.
//
// The suite is @MainActor, like the view that used to run
// the scan — so the executor assertions below are the ones
// that would have caught the hang: the store's slices must
// report they ran OFF the main thread even when requested
// FROM it, and the results must match the old scan exactly.

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

@Suite(.serialized)
@MainActor
struct FilmCatalogStoreTests {

    // MARK: - Fixtures (mirroring FilmLoadFilterTests)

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

    // MARK: - Executor

    /// THE test for the Dec 8 trace: requested from the main
    /// actor (this suite), the scan must still run off the
    /// main thread — the probe is recorded inside the actor's
    /// own method, so a regression to a plain class called
    /// synchronously from the view (a context is not a
    /// thread) fails here even though the results would look
    /// identical.
    @Test func scanRunsOffTheMainThread() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        try seedStore(context)

        let values = await FilmCatalogStores.store(for: container)
            .filteredPage(filter: defaultFilter, offset: 0)
        #expect(values.ranOnMainThread == false)
        #expect(!values.keys.isEmpty)
    }

    // MARK: - Parity with the main-context scan

    @Test func storeSliceMatchesMainContextScan() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        try seedStore(context)

        let main = FilmCatalog.fetchFilteredPage(filter: defaultFilter, offset: 0, in: context)
        let values = await FilmCatalogStores.store(for: container)
            .filteredPage(filter: defaultFilter, offset: 0)
        #expect(values.keys == main.films.map(\.key))
        #expect(values.toggleHiddenCount == main.toggleHiddenCount)
        #expect(values.nextOffset == main.nextOffset)
        #expect(values.isExhausted == main.isExhausted)
    }

    @Test func storeCountsToggleHiddenLikeTheMainScan() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        try seedStore(context)

        var localOnly = defaultFilter
        localOnly.localOnly = true
        let values = await FilmCatalogStores.store(for: container)
            .filteredPage(filter: localOnly, offset: 0)
        #expect(values.keys == ["a", "z"])
        #expect(values.toggleHiddenCount == 2)
    }

    /// Paging through the store with a small limit yields the
    /// passing set exactly once, in title order, and the last
    /// slice reports exhaustion — the contract the tab's load
    /// loop and the preload adoption rely on.
    @Test func storePagingIsCompleteAndNonOverlapping() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        try seedStore(context)

        let store = FilmCatalogStores.store(for: container)
        var keys: [String] = []
        var offset = 0
        while true {
            let values = await store.filteredPage(filter: defaultFilter, offset: offset, limit: 2)
            #expect(values.ranOnMainThread == false)
            keys.append(contentsOf: values.keys)
            offset = values.nextOffset
            if values.isExhausted { break }
        }
        #expect(keys == ["a", "e", "eta", "z"])
    }

    // MARK: - Materialisation

    /// fetchByKeys returns the films in the KEYS' order (the
    /// store's title order), not the store's fetch order, and
    /// skips keys with no row.
    @Test func fetchByKeysPreservesKeyOrder() throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        try seedStore(context)

        let films = FilmCatalog.fetchByKeys(["eta", "missing", "a", "z"], in: context)
        #expect(films.map(\.key) == ["eta", "a", "z"])
        #expect(FilmCatalog.fetchByKeys([], in: context).isEmpty)
    }
}
