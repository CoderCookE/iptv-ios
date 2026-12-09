#if os(iOS)
import Testing
import Foundation
import SwiftData
@testable import iptv_ios

/// The projection-backfill freeze suite (Eric's Dec 8
/// Instruments capture: 14.65 s of main thread in the film
/// catalog fetch stack, spent in sqlite inserts / index
/// maintenance — the old @MainActor backfill running on the
/// view's main context in the catalog's task chain, assigning
/// every projection field on every stale row).
///
/// Pinned here: the fetch paths perform ZERO writes; the
/// backfill runs on its own background context; it is a true
/// diff (unchanged catalog = no touches, no saves); saves are
/// batched (one per batch, ≪ rows).
@Suite(.serialized)
struct ProjectionBackfillTests {

    private func makeContainer() throws -> ModelContainer {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        return try ModelContainer(
            for: GuideChannel.self, VodFilm.self, UserPlaylist.self,
                 ViewingProfile.self, Favorite.self,
                 TmdbCacheEntry.self, WatchProviderPref.self,
            configurations: config)
    }

    /// A film stored the pre-projection way: inserted with a
    /// correct init projection, then nameSearch reset to the
    /// legacy default — exactly the stale shape the backfill
    /// exists for.
    private func insertStaleFilm(_ context: ModelContext, key: String, title: String) {
        let film = VodFilm(key: key, title: title, fileURL: "https://x/\(key).mp4", format: "mp4")
        context.insert(film)
        film.nameSearch = ""
    }

    // MARK: - The fetch path never writes

    // FilmCatalog.fetchFilteredPage is @MainActor (it is
    // the view's own fetch path), so this test runs on the
    // main actor — the same isolation as the sibling
    // suites that call it (FilmLoadFilterTests and
    // FilmCatalogStoreTests are @MainActor suites).
    @MainActor
    @Test func filmFetchPathPerformsNoWrites() throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        insertStaleFilm(context, key: "f1", title: "Stale One")
        insertStaleFilm(context, key: "f2", title: "Stale Two")
        try context.save()
        #expect(context.hasChanges == false)
        let filter = FilmLoadFilter(
            sourceIds: [], mode: "movies", localOnly: false,
            hideWebmOnly: false, hideUnplayable: false, adultVisible: true)
        _ = FilmCatalog.fetchFilteredPage(filter: filter, offset: 0, in: context)
        // The page-in wrote nothing: the context is untouched
        // and the stale rows are exactly as stale as before —
        // backfilling them is the background store's job, not
        // the fetch path's.
        #expect(context.hasChanges == false)
        let films = try context.fetch(FetchDescriptor<VodFilm>())
        #expect(films.allSatisfy { $0.nameSearch == "" })
    }

    @Test func guideScanPerformsNoWrites() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let channel = GuideChannel(key: "p1|c1", name: "Channel One", streamURL: "https://x/1.m3u8")
        channel.playlistSlug = "p1"
        context.insert(channel)
        try context.save()
        _ = await GuideCatalog.scan(GuideFilter(slugs: ["p1"]), in: container)
        let fresh = ModelContext(container)
        let stored = try fresh.fetch(FetchDescriptor<GuideChannel>())
        #expect(stored.first?.nameSearch == "")
    }

    // MARK: - Background context + diff behaviour

    @Test func backfillRunsOnItsOwnContextAndFillsProjections() async throws {
        let container = try makeContainer()
        let caller = ModelContext(container)
        insertStaleFilm(caller, key: "f1", title: "Stale One")
        try caller.save()
        let store = ProjectionBackfillStores.store(for: container)
        // The store's context is not any caller's context.
        #expect(await store.contextIdentity() != ObjectIdentifier(caller))
        let outcome = await store.backfillFilms()
        #expect(outcome.touchedRows == 1)
        // The caller's context was never written to…
        #expect(caller.hasChanges == false)
        // …and a fresh context sees the filled projection,
        // proving the store's own context did and saved it.
        let fresh = ModelContext(container)
        let films = try fresh.fetch(FetchDescriptor<VodFilm>())
        #expect(films.first?.nameSearch == "stale one")
        #expect(films.first?.isPlayableStored == true)
    }

    @Test func unchangedCatalogIsANoOp() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        // Inserted the modern way: the init already computed
        // the projection, so nothing is stale.
        context.insert(VodFilm(key: "f1", title: "Current One", fileURL: "https://x/1.mp4", format: "mp4"))
        try context.save()
        let store = ProjectionBackfillStores.store(for: container)
        let outcome = await store.backfillFilms()
        #expect(outcome.touchedRows == 0)
        #expect(outcome.saves == 0)
    }

    @Test func backfillConvergesAndOnlyTheDriftedRowIsRewritten() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        insertStaleFilm(context, key: "f1", title: "Alpha")
        insertStaleFilm(context, key: "f2", title: "Beta")
        insertStaleFilm(context, key: "f3", title: "Gamma")
        try context.save()
        let store = ProjectionBackfillStores.store(for: container)
        let first = await store.backfillFilms()
        #expect(first.touchedRows == 3)
        #expect(first.saves == 1)
        // Converged: a second run is a no-op check.
        let second = await store.backfillFilms()
        #expect(second.touchedRows == 0)
        #expect(second.saves == 0)
        // Drift ONE row the way a pre-projection write would:
        // new genres stored without the projection following,
        // nameSearch back at the legacy default.
        let films = try context.fetch(FetchDescriptor<VodFilm>(
            predicate: #Predicate { $0.key == "f2" }))
        let beta = try #require(films.first)
        beta.genresJSON = VodFilmGenres.encode(["Comedy"])
        beta.nameSearch = ""
        try context.save()
        let third = await store.backfillFilms()
        #expect(third.touchedRows == 1)
        #expect(third.saves == 1)
        let fresh = ModelContext(container)
        let stored = try fresh.fetch(FetchDescriptor<VodFilm>(
            predicate: #Predicate { $0.key == "f2" }))
        #expect(stored.first?.genreKeys == ";Comedy;")
        #expect(stored.first?.nameSearch == "beta")
    }

    @Test func savesAreBatchedNotPerRow() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        for index in 0..<12 {
            insertStaleFilm(context, key: "f\(index)", title: "Film \(index)")
        }
        try context.save()
        let store = ProjectionBackfillStores.store(for: container)
        let outcome = await store.backfillFilms(batchSize: 5)
        #expect(outcome.touchedRows == 12)
        #expect(outcome.batches == 3)
        #expect(outcome.saves == 3)
    }

    @Test func channelBackfillDiffsAndConverges() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        // Channels are stale by construction (the init leaves
        // the projection at its defaults).
        let one = GuideChannel(key: "p1|c1", name: "Channel One", streamURL: "https://x/1.m3u8")
        one.playlistSlug = "p1"
        one.categoriesJoined = "News;Sports"
        context.insert(one)
        let two = GuideChannel(key: "p1|c2", name: "Channel Two", streamURL: "")
        two.playlistSlug = "p1"
        context.insert(two)
        try context.save()
        let store = ProjectionBackfillStores.store(for: container)
        let first = await store.backfillChannels()
        #expect(first.touchedRows == 2)
        let fresh = ModelContext(container)
        let stored = try fresh.fetch(FetchDescriptor<GuideChannel>(
            sortBy: [SortDescriptor(\.key)]))
        #expect(stored.first?.nameSearch == "channel one")
        #expect(stored.first?.categoryKeys == ";News;Sports;")
        #expect(stored.first?.isPlayable == true)
        #expect(stored.last?.isPlayable == false)
        let second = await store.backfillChannels()
        #expect(second.touchedRows == 0)
        #expect(second.saves == 0)
    }
}
#endif
