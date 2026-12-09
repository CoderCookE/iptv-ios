// TmdbEnrichmentTests.swift
//
// Tests for the TMDB loading-spike fix (see
// TmdbCacheStore.swift / TmdbEnrichment.swift):
//
//  - The TMDB cache lives on a BACKGROUND ModelContext owned
//    by TmdbCacheStore — not the view's main context — and
//    the service's cache reads/writes round-trip through it.
//  - Cache-only reads (the preload warm-up's entry points)
//    return TTL-fresh rows and nothing else: no stale
//    fallback, and a miss is empty.
//  - The batch genre read covers many films in one pass and
//    returns them keyed for ONE batched apply.
//  - Enrichment attempts are keyed by film: a catalog reload
//    (a rebuilt input list with the same keys) re-claims
//    nothing, and the per-pass caps meter claims across
//    passes instead of resetting.
//  - The automatic pass gate: never before the first build,
//    once per catalog state, again when the state changes.
//  - Cache-only provider priming records provider
//    categories from cached responses, with no network.

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

@MainActor
struct TmdbEnrichmentTests {

    // MARK: - Fixtures

    private func makeContainer() throws -> ModelContainer {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        return try ModelContainer(
            for: TmdbCacheEntry.self, WatchProviderPref.self,
            configurations: config)
    }

    private func details(id: Int, title: String, genres: [String]) -> TmdbDetails {
        TmdbDetails(id: id, title: title, genres: genres.map { TmdbGenre(id: 0, name: $0) })
    }

    private func input(_ key: String) -> FilmEnrichmentInput {
        FilmEnrichmentInput(key: key, title: "Film \(key)", year: 2000, mediaKind: "movie")
    }

    // MARK: - The cache store is a background context

    @Test func cacheStoreUsesItsOwnBackgroundContext() async throws {
        let container = try makeContainer()
        let mainContext = ModelContext(container)
        let store = TmdbCacheStores.store(for: container)
        // The store's context is NOT the app's main context —
        // its fetches, decodes and saves never run there.
        #expect(await store.contextIdentity() != ObjectIdentifier(mainContext))
        // One store per container: the registry returns the
        // same instance, so all service calls share it.
        #expect(TmdbCacheStores.store(for: container) === store)
    }

    @Test func cacheStoreRoundTripsValues() async throws {
        let container = try makeContainer()
        let store = TmdbCacheStores.store(for: container)
        await store.write(key: "k1", kind: "metadata", value: details(id: 1, title: "One", genres: ["Drama"]))
        let read: TmdbDetails? = await store.read(key: "k1", kind: "metadata", ttlDays: TmdbService.metadataTTL)
        #expect(read?.title == "One")
        #expect(read?.genres?.map(\.name) == ["Drama"])
        // A miss is nil, not an error.
        let miss: TmdbDetails? = await store.read(key: "nope", kind: "metadata", ttlDays: TmdbService.metadataTTL)
        #expect(miss == nil)
    }

    // MARK: - Cache-only reads (preload entry points)

    @Test func cachedTrendingReadsFreshRowsOnly() async throws {
        let container = try makeContainer()
        let store = TmdbCacheStores.store(for: container)
        await store.write(
            key: "trending|movie", kind: "trending",
            value: TmdbSearchResponse(results: [TmdbTitle(id: 7, title: "Trending One")]))
        let titles = await TmdbService.cachedTrending(mediaKind: "movie", container: container)
        #expect(titles.map(\.id) == [7])
        // The other mode has no row: empty, and no network
        // was needed to learn that.
        #expect(await TmdbService.cachedTrending(mediaKind: "tv", container: container).isEmpty)
    }

    @Test func cachedTrendingIgnoresStaleRows() async throws {
        let container = try makeContainer()
        // Seed a STALE trending row directly (2 days old, TTL
        // is 1 day): the cache-only read must not return it —
        // the tab's normal path owns the stale fallback.
        let context = ModelContext(container)
        let json = String(data: try JSONEncoder().encode(
            TmdbSearchResponse(results: [TmdbTitle(id: 9, title: "Stale One")])), encoding: .utf8)!
        context.insert(TmdbCacheEntry(
            key: "trending|movie", kind: "trending", json: json,
            fetchedAt: Date().addingTimeInterval(-2 * 86_400)))
        try context.save()
        #expect(await TmdbService.cachedTrending(mediaKind: "movie", container: container).isEmpty)
        // …while the stale-fallback read the networked path
        // uses still sees it.
        let store = TmdbCacheStores.store(for: container)
        let stale: TmdbSearchResponse? = await store.readIgnoringTTL(key: "trending|movie", kind: "trending")
        #expect(stale?.results.map(\.id) == [9])
    }

    // MARK: - Batch genre reads and the enrichment passes

    @Test func cachedGenresBatchCoversManyFilmsInOnePass() async throws {
        let container = try makeContainer()
        let store = TmdbCacheStores.store(for: container)
        await store.write(
            key: TmdbService.cacheKey(title: "Alpha", year: 2001), kind: "metadata",
            value: details(id: 1, title: "Alpha", genres: ["Drama"]))
        await store.write(
            key: TmdbService.cacheKey(title: "Beta", year: 2002), kind: "metadata",
            value: details(id: 2, title: "Beta", genres: ["Comedy", "Drama"]))
        // Gamma has no cache row.
        let batch = await TmdbService.cachedGenresBatch(
            films: [(title: "Alpha", year: 2001), (title: "Beta", year: 2002), (title: "Gamma", year: 2003)],
            container: container)
        #expect(batch.count == 2)
        #expect(batch[TmdbService.cacheKey(title: "Alpha", year: 2001)] == ["Drama"])
        #expect(Set(batch[TmdbService.cacheKey(title: "Beta", year: 2002)] ?? []) == Set(["Comedy", "Drama"]))
    }

    @Test func cachedGenresPassReturnsOneBatchKeyedByFilm() async throws {
        let container = try makeContainer()
        let store = TmdbCacheStores.store(for: container)
        for (key, title) in [("a", "Alpha"), ("b", "Beta")] {
            await store.write(
                key: TmdbService.cacheKey(title: title, year: 2000), kind: "metadata",
                value: details(id: 1, title: title, genres: ["Drama"]))
        }
        let inputs = [
            FilmEnrichmentInput(key: "a", title: "Alpha", year: 2000, mediaKind: "movie"),
            FilmEnrichmentInput(key: "b", title: "Beta", year: 2000, mediaKind: "movie"),
            FilmEnrichmentInput(key: "c", title: "Gamma", year: 2000, mediaKind: "movie"),
        ]
        // ONE call returns every hit at once — the view
        // applies this dictionary in a single batched step
        // (one save, one derived rebuild), never per film.
        let result = await TmdbEnrichment.cachedGenresPass(films: inputs, container: container)
        #expect(result == ["a": ["Drama"], "b": ["Drama"]])
    }

    @Test func cacheOnlyPrimingRecordsProviderCategories() async throws {
        let container = try makeContainer()
        let store = TmdbCacheStores.store(for: container)
        let hoopla = TmdbProvider(providerId: 212, providerName: "Hoopla", logoPath: nil, displayPriority: 1)
        let response = TmdbWatchProvidersResponse(
            id: 1, results: ["US": TmdbRegionProviders(free: [hoopla])])
        await store.write(
            key: TmdbService.cacheKey(title: "Alpha", year: 2000),
            kind: "providers", value: response)
        let primed = await TmdbService.primeProviderCategoriesFromCache(
            films: [(title: "Alpha", year: 2000), (title: "Uncached", year: 2001)],
            container: container)
        #expect(primed == 1)
        // The sighting was recorded, batched, on the store:
        // Settings can now group Hoopla under Free.
        let prefs = await store.providerPrefs()
        #expect(prefs[212]?.lastSeenCategory == "Free")
        #expect(prefs[212]?.isEnabled == true)
    }

    // MARK: - Attempts are keyed by film, not by catalog pass

    @Test func claimsAreKeyedByFilmAcrossReloads() {
        var attempts = EnrichmentAttempts()
        let first = [input("a"), input("b"), input("c")]
        let firstClaim = attempts.claimCacheChecks(first)
        #expect(firstClaim.map(\.key) == ["a", "b", "c"])
        // A catalog reload rebuilds the input list — same
        // films, new array (and a new signature upstream).
        // Nothing is re-claimed: enrichment does not restart
        // from zero.
        let reloaded = [input("a"), input("b"), input("c"), input("d")]
        let reloadClaim = attempts.claimCacheChecks(reloaded)
        #expect(reloadClaim.map(\.key) == ["d"])
        let secondReloadClaim = attempts.claimCacheChecks(reloaded)
        #expect(secondReloadClaim.isEmpty)
    }

    @Test func claimCapsMeterAcrossPasses() {
        var attempts = EnrichmentAttempts()
        let inputs = (0..<45).map { input("f\($0)") }
        // Pass 1 claims up to the cap…
        let pass1 = attempts.claimGenreFetches(inputs, limit: TmdbEnrichment.genreFetchCap)
        #expect(pass1.count == 30)
        // …pass 2 continues where pass 1 stopped instead of
        // re-claiming the same 30.
        let pass2 = attempts.claimGenreFetches(inputs, limit: TmdbEnrichment.genreFetchCap)
        #expect(pass2.count == 15)
        #expect(Set(pass1.map(\.key)).isDisjoint(with: Set(pass2.map(\.key))))
        let pass3 = attempts.claimGenreFetches(inputs, limit: TmdbEnrichment.genreFetchCap)
        #expect(pass3.isEmpty)
        // Provider priming meters the same way, independently.
        let primed = attempts.claimProviderPrimes(inputs, limit: TmdbEnrichment.providerPrimeCap)
        #expect(primed.count == 30)
    }

    // MARK: - The automatic-pass gate

    @Test func autoPassWaitsForFirstBuildAndRunsOncePerCatalogState() {
        let keyA = EnrichmentGate.autoPassKey(signature: "sig-a", filmCount: 100)
        let keyB = EnrichmentGate.autoPassKey(signature: "sig-b", filmCount: 100)
        let keyA2 = EnrichmentGate.autoPassKey(signature: "sig-a", filmCount: 101)
        #expect(keyA != keyB)
        #expect(keyA != keyA2)
        // Never during first build.
        #expect(!EnrichmentGate.shouldRunAutoPass(firstBuildDone: false, key: keyA, lastRunKey: nil))
        // First run for a catalog state.
        #expect(EnrichmentGate.shouldRunAutoPass(firstBuildDone: true, key: keyA, lastRunKey: nil))
        // Not again for the same state (no chaining, no
        // re-run on a plain tab switch back).
        #expect(!EnrichmentGate.shouldRunAutoPass(firstBuildDone: true, key: keyA, lastRunKey: keyA))
        // A changed state (new signature, or a refresh that
        // changed the visible count) gets its own pass.
        #expect(EnrichmentGate.shouldRunAutoPass(firstBuildDone: true, key: keyB, lastRunKey: keyA))
        #expect(EnrichmentGate.shouldRunAutoPass(firstBuildDone: true, key: keyA2, lastRunKey: keyA))
    }
}
