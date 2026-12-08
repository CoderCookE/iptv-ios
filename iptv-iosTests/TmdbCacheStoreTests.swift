#if os(iOS)
import Testing
import Foundation
import SwiftData
@testable import iptv_ios

/// The TMDB cache-store regression suite for the "TMDB data
/// isn't loading / caching isn't working" failure.
///
/// The bug: TmdbCacheEntry.key is @Attribute(.unique) across
/// ALL kinds, and TmdbService keys three kinds by the same
/// title key (details / watch providers / recommendations
/// for one title+year). Stored unscoped, the second kind's
/// write inserted a duplicate-unique-key row, its save failed
/// silently, and the phantom insert wedged every later save
/// in the store's context — so nothing persisted: rails re-
/// fetched (or came back empty) on every launch and no cache
/// row ever stuck. The store now scopes the STORED key by
/// kind; callers' keys are unchanged.
///
/// Persistence is asserted the way a relaunch experiences it:
/// a SECOND TmdbCacheStore on the same container (its own
/// context) sees only rows that were actually saved.
struct TmdbCacheStoreTests {

    private func makeContainer() throws -> ModelContainer {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        return try ModelContainer(
            for: TmdbCacheEntry.self, WatchProviderPref.self,
            configurations: config)
    }

    private var titleKey: String {
        TmdbService.cacheKey(title: "Collision Course", year: 2001)
    }

    @Test func threeKindsUnderOneTitleKeyAllPersist() async throws {
        let container = try makeContainer()
        let writer = TmdbCacheStore(container: container)
        // Exactly what one film-detail open + one For you seed
        // pass writes: metadata, providers and recommendations
        // for the same title, under the same caller key.
        await writer.write(
            key: titleKey, kind: "metadata",
            value: TmdbDetails(id: 11, title: "Collision Course"))
        await writer.write(
            key: titleKey, kind: "providers",
            value: TmdbWatchProvidersResponse(id: 11, results: [:]))
        await writer.write(
            key: titleKey, kind: "recommendations",
            value: TmdbSearchResponse(results: [TmdbTitle(id: 12, title: "Sequel")]))
        // A fresh store (a relaunch) must read all three back.
        let reader = TmdbCacheStore(container: container)
        let details: TmdbDetails? = await reader.read(
            key: titleKey, kind: "metadata", ttlDays: TmdbService.metadataTTL)
        let providers: TmdbWatchProvidersResponse? = await reader.read(
            key: titleKey, kind: "providers", ttlDays: TmdbService.providersTTL)
        let recs: TmdbSearchResponse? = await reader.read(
            key: titleKey, kind: "recommendations", ttlDays: TmdbService.recommendationsTTL)
        #expect(details?.id == 11)
        #expect(providers?.id == 11)
        #expect(recs?.results.map(\.id) == [12])
    }

    @Test func trendingPersistsEvenAfterTitleKeyWrites() async throws {
        // The wedged-context half of the bug: once a colliding
        // write had failed, even unrelated saves (trending,
        // under its own unique key) stopped persisting.
        let container = try makeContainer()
        let writer = TmdbCacheStore(container: container)
        await writer.write(
            key: titleKey, kind: "metadata",
            value: TmdbDetails(id: 11, title: "Collision Course"))
        await writer.write(
            key: titleKey, kind: "providers",
            value: TmdbWatchProvidersResponse(id: 11, results: [:]))
        await writer.write(
            key: "trending|movie", kind: "trending",
            value: TmdbSearchResponse(results: [TmdbTitle(id: 7, title: "Trending One")]))
        let reader = TmdbCacheStore(container: container)
        let trending: TmdbSearchResponse? = await reader.read(
            key: "trending|movie", kind: "trending", ttlDays: TmdbService.trendingTTL)
        #expect(trending?.results.map(\.id) == [7])
    }

    @Test func batchReadsAreKeyedByTheCallersKeys() async throws {
        // The enrichment / warm-up batch reads take and return
        // the callers' unscoped keys; the kind scoping is a
        // storage detail they must not leak.
        let container = try makeContainer()
        let store = TmdbCacheStore(container: container)
        await store.write(
            key: titleKey, kind: "metadata",
            value: TmdbDetails(id: 11, title: "Collision Course",
                               genres: [TmdbGenre(id: 18, name: "Drama")]))
        await store.write(
            key: titleKey, kind: "providers",
            value: TmdbWatchProvidersResponse(id: 11, results: [:]))
        let details = await store.cachedDetails(forKeys: [titleKey], ttlDays: TmdbService.metadataTTL)
        #expect(details[titleKey]?.id == 11)
        let providers = await store.cachedProviderResponses(forKeys: [titleKey], ttlDays: TmdbService.providersTTL)
        #expect(providers[titleKey]?.id == 11)
    }

    @Test func clearingOneKindLeavesTheOthersUnderTheSameKey() async throws {
        let container = try makeContainer()
        let store = TmdbCacheStore(container: container)
        await store.write(
            key: titleKey, kind: "metadata",
            value: TmdbDetails(id: 11, title: "Collision Course"))
        await store.write(
            key: titleKey, kind: "providers",
            value: TmdbWatchProvidersResponse(id: 11, results: [:]))
        let cleared = await store.clear(kinds: ["providers"])
        #expect(cleared == 1)
        let providers: TmdbWatchProvidersResponse? = await store.read(
            key: titleKey, kind: "providers", ttlDays: TmdbService.providersTTL)
        let details: TmdbDetails? = await store.read(
            key: titleKey, kind: "metadata", ttlDays: TmdbService.metadataTTL)
        #expect(providers == nil)
        #expect(details?.id == 11)
    }

    @Test func statsReportCountAndStamps() async throws {
        let container = try makeContainer()
        let store = TmdbCacheStore(container: container)
        var stats = await store.stats()
        #expect(stats.count == 0)
        #expect(stats.newest == nil)
        await store.write(
            key: titleKey, kind: "metadata",
            value: TmdbDetails(id: 11, title: "Collision Course"))
        await store.write(
            key: "trending|movie", kind: "trending",
            value: TmdbSearchResponse(results: []))
        stats = await store.stats()
        #expect(stats.count == 2)
        let newest = try #require(stats.newest)
        let oldest = try #require(stats.oldest)
        #expect(newest >= oldest)
    }

    @Test func warmReadMissIsEmptyAndHitServesTheCachedTitles() async throws {
        // The warm-take contract the rails rely on: a cache
        // miss reads as EMPTY (so loadTrending / loadCurated
        // fall through to the networked service path — an
        // empty warm is never "loaded, just empty"), and a
        // cache hit serves exactly what the networked path
        // stored, under the same key and kind.
        let container = try makeContainer()
        #expect(await TmdbService.cachedTrending(mediaKind: "movies", container: container).isEmpty)
        let store = TmdbCacheStores.store(for: container)
        await store.write(
            key: "trending|movie", kind: "trending",
            value: TmdbSearchResponse(results: [TmdbTitle(id: 7, title: "Trending One")]))
        let cached = await TmdbService.cachedTrending(mediaKind: "movies", container: container)
        #expect(cached.map(\.id) == [7])
        _ = await TmdbService.clearCache(kinds: ["trending"], container: container)
        #expect(await TmdbService.cachedTrending(mediaKind: "movies", container: container).isEmpty)
    }
}
#endif
