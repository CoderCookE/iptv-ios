// TmdbServiceV2Tests.swift
//
// Milestone 9 of the rebuild (docs/REBUILD.md B.7):
// the v2 TMDB service's cache policy, exercised
// through the injected fetch seam — no network, no
// Keychain. What is pinned:
//
//   - Namespaced keys: the same bare title key holds
//     a metadata row AND a providers row at once
//     (L4 — v1's kind-less unique key collided).
//   - Cache-first: a fresh row answers with zero
//     fetcher calls.
//   - TTLs: an expired trending row (24h TTL) is
//     refetched; an expired row plus a failing
//     network returns the STALE row, not nothing.
//   - The free rule: a provider carried as
//     flatrate/rent/buy is never also listed Free/Ads.
//   - Provider toggles filter entries on read, and a
//     provider change invalidates only provider rows.
//   - No key means no fetches and empty results.
//   - Media-kind stamping: TV endpoints that omit
//     media_type still come back TV, fresh, cached,
//     and cache-only; a valid media_type is kept.

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

@Suite(.serialized)
struct TmdbServiceV2Tests {

    /// Counts fetcher calls and answers from a script.
    private final class FetchScript: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var requests: [TmdbFetchRequestV2] = []
        var handler: (TmdbFetchRequestV2) throws -> Data

        init(handler: @escaping (TmdbFetchRequestV2) throws -> Data) {
            self.handler = handler
        }

        func fetch(_ request: TmdbFetchRequestV2) async throws -> Data {
            lock.lock()
            requests.append(request)
            lock.unlock()
            return try handler(request)
        }
    }

    private func makeService(
        container: ModelContainer,
        script: FetchScript,
        key: String? = "test-key"
    ) -> TmdbServiceV2 {
        TmdbServiceV2(
            container: container,
            fetcher: { request in try await script.fetch(request) },
            keyProvider: { key })
    }

    private func trendingJSON(_ titles: [String]) -> Data {
        let results = titles.enumerated().map { index, title in
            "{\"id\":\(index + 1),\"title\":\"\(title)\",\"release_date\":\"2020-01-01\",\"vote_average\":7.5}"
        }.joined(separator: ",")
        return Data("{\"results\":[\(results)]}".utf8)
    }

    private func seedTrending(
        _ context: ModelContext, titles: [String], fetchedAt: Date
    ) throws {
        let response = try JSONDecoder().decode(
            TmdbSearchResponseV2.self, from: trendingJSON(titles))
        let data = try JSONEncoder().encode(response)
        context.insert(TmdbCacheEntryV2(
            kind: "trending", key: "trending|movie",
            json: String(data: data, encoding: .utf8) ?? "",
            fetchedAt: fetchedAt))
        try context.save()
    }

    @Test func namespacedKeysHoldTwoKindsForOneTitleKey() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let script = FetchScript { _ in throw TmdbErrorV2.requestFailed("offline") }
        let service = makeService(container: container, script: script)
        let store = await service.store

        let details = TmdbDetailsV2(id: 7, title: "Dune")
        await store.write(key: "title|dune|2021", kind: "metadata", value: details)
        let providers = TmdbWatchProvidersResponseV2(id: 7, results: [:])
        await store.write(key: "title|dune|2021", kind: "providers", value: providers)

        let readDetails: TmdbDetailsV2? = await store.read(
            key: "title|dune|2021", kind: "metadata", ttlDays: 30)
        #expect(readDetails?.id == 7)
        let readProviders: TmdbWatchProvidersResponseV2? = await store.read(
            key: "title|dune|2021", kind: "providers", ttlDays: 7)
        #expect(readProviders?.id == 7)
        let stats = await store.stats()
        #expect(stats.count == 2)
    }

    @Test func freshCacheAnswersWithoutFetching() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        try seedTrending(context, titles: ["Cached Film"], fetchedAt: Date())
        let script = FetchScript { _ in throw TmdbErrorV2.requestFailed("must not be called") }
        let service = makeService(container: container, script: script)

        let titles = await service.trending(mode: "movies")
        #expect(titles.map(\.displayTitle) == ["Cached Film"])
        #expect(script.requests.isEmpty)
    }

    @Test func expiredTrendingRefetchesAndRecaches() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        try seedTrending(
            context, titles: ["Old Film"],
            fetchedAt: Date().addingTimeInterval(-2 * 86_400))
        let script = FetchScript { _ in self.trendingJSON(["Fresh Film"]) }
        let service = makeService(container: container, script: script)

        let titles = await service.trending(mode: "movies")
        #expect(titles.map(\.displayTitle) == ["Fresh Film"])
        #expect(script.requests.count == 1)
        // The recache means a second read fetches nothing.
        let again = await service.trending(mode: "movies")
        #expect(again.map(\.displayTitle) == ["Fresh Film"])
        #expect(script.requests.count == 1)
    }

    @Test func expiredRowPlusNetworkFailureReturnsStale() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        try seedTrending(
            context, titles: ["Stale Film"],
            fetchedAt: Date().addingTimeInterval(-2 * 86_400))
        let script = FetchScript { _ in throw TmdbErrorV2.rateLimited }
        let service = makeService(container: container, script: script)

        let titles = await service.trending(mode: "movies")
        #expect(titles.map(\.displayTitle) == ["Stale Film"])
        #expect(script.requests.count == 1)
    }

    @Test func noKeyMeansNoFetchAndEmptyResults() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let script = FetchScript { _ in throw TmdbErrorV2.noAPIKey }
        let service = makeService(container: container, script: script, key: nil)

        let titles = await service.trending(mode: "movies")
        #expect(titles.isEmpty)
        let details = await service.details(title: "Dune", year: 2021, mediaKind: "movie")
        #expect(details == nil)
        #expect(script.requests.isEmpty)
    }

    @Test func freeRuleExcludesPaidCarriersFromFreeAndAds() {
        let paid = TmdbProviderV2(
            providerId: 8, providerName: "Disney Plus", logoPath: nil, displayPriority: 1)
        let freeOnly = TmdbProviderV2(
            providerId: 73, providerName: "Tubi TV", logoPath: nil, displayPriority: 2)
        let region = TmdbRegionProvidersV2(
            link: nil, flatrate: [paid], rent: nil, buy: nil,
            free: [paid, freeOnly], ads: [paid])
        let response = TmdbWatchProvidersResponseV2(id: 1, results: ["US": region])

        let sightings = TmdbServiceV2.providerSightings(from: response)
        let categories = Dictionary(
            grouping: sightings, by: { $0.provider.providerId })
            .mapValues { $0.map(\.category) }
        // Disney+ is carried as Subscription only —
        // never Free or Ads.
        #expect(categories[8] == ["Subscription"])
        #expect(categories[73] == ["Free"])
    }

    @Test func providerToggleFiltersEntriesAndInvalidationIsScoped() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let netflix = TmdbProviderV2(
            providerId: 8, providerName: "Netflix", logoPath: nil, displayPriority: 1)
        let region = TmdbRegionProvidersV2(
            link: nil, flatrate: [netflix], rent: nil, buy: nil, free: nil, ads: nil)
        let response = TmdbWatchProvidersResponseV2(id: 5, results: ["US": region])
        let providersData = try JSONEncoder().encode(response)
        let script = FetchScript { request in
            if request.path.hasPrefix("/search/") {
                return Data("{\"results\":[{\"id\":5,\"title\":\"Some Film\",\"release_date\":\"2020-01-01\"}]}".utf8)
            }
            if request.path.contains("/watch/providers") {
                return providersData
            }
            throw TmdbErrorV2.notFound
        }
        let service = makeService(container: container, script: script)

        let entries = await service.watchProviders(
            title: "Some Film", year: 2020, mediaKind: "movie")
        #expect(entries.map(\.provider.providerName) == ["Netflix"])
        #expect(entries.first?.category == "Subscription")

        // Turn Netflix off: the cached response is
        // re-filtered on read, so it disappears without
        // any new fetch.
        let store = await service.store
        await store.setProviderEnabled(providerId: 8, name: "Netflix", isEnabled: false)
        let fetchCountBefore = script.requests.count
        let filtered = await service.watchProviders(
            title: "Some Film", year: 2020, mediaKind: "movie")
        #expect(filtered.isEmpty)
        #expect(script.requests.count == fetchCountBefore)

        // A provider change clears ONLY provider rows:
        // seed a metadata row and confirm it survives.
        let details = TmdbDetailsV2(id: 5, title: "Some Film")
        await store.write(key: "title|some film|2020", kind: "metadata", value: details)
        let cleared = await service.invalidateForProviderChange()
        #expect(cleared == 1)
        let surviving: TmdbDetailsV2? = await store.read(
            key: "title|some film|2020", kind: "metadata", ttlDays: 30)
        #expect(surviving?.id == 5)
    }

    @Test func titleCleaningAndCacheKeyMatchV1() {
        #expect(TmdbServiceV2.cleanTitle("Dune (2021) director Denis Villeneuve") == "Dune")
        #expect(TmdbServiceV2.cleanTitle("\"Alien\" [Director's Cut]") == "Alien")
        // The closing quote was hidden behind whatever
        // suffix followed it, every suffix spelling; and
        // suffixes stack. (Dec 11, 2026: the one-pass
        // cleaner left `Alien"` here - real bug, first
        // suite run.)
        #expect(TmdbServiceV2.cleanTitle("'Alien' (1979)") == "Alien")
        #expect(TmdbServiceV2.cleanTitle("\"Alien\" 1080p") == "Alien")
        #expect(TmdbServiceV2.cleanTitle("\u{201C}Alien\u{201D} [Director's Cut]") == "Alien")
        #expect(TmdbServiceV2.cleanTitle("Alien [Director's Cut] 1080p") == "Alien")
        #expect(TmdbServiceV2.cleanTitle("Alien 1080p [Director's Cut]") == "Alien")
        // Interior apostrophes are the title's own.
        #expect(TmdbServiceV2.cleanTitle("Ocean's Eleven (2001)") == "Ocean's Eleven")
        #expect(TmdbServiceV2.cleanTitle("\"Ocean's Eleven\" [HD]") == "Ocean's Eleven")
        #expect(TmdbServiceV2.cacheKey(title: "Dune", year: 2021) == "title|dune|2021")
        #expect(TmdbServiceV2.cacheKey(title: "\"Alien\" [Director's Cut]", year: 1979)
            == "title|alien|1979")
    }

    @Test func bestMatchPrefersExactTitleAndYear() {
        let results = [
            TmdbTitleV2(id: 1, title: "Dune Part Two", releaseDate: "2024-03-01"),
            TmdbTitleV2(id: 2, title: "Dune", releaseDate: "1984-12-14"),
            TmdbTitleV2(id: 3, title: "Dune", releaseDate: "2021-10-22"),
        ]
        let best = TmdbServiceV2.bestMatch(in: results, title: "Dune", year: 2021)
        #expect(best?.id == 3)
    }

    @Test func genreListFetchesOnceThenServesCache() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let script = FetchScript { _ in
            Data("{\"genres\":[{\"id\":28,\"name\":\"Action\"},{\"id\":18,\"name\":\"Drama\"}]}".utf8)
        }
        let service = makeService(container: container, script: script)

        let names = await service.genreNames(forIds: [18, 28, 999], mediaKind: "movie")
        #expect(names.sorted() == ["Action", "Drama"])
        #expect(script.requests.map(\.path) == ["/genre/movie/list"])

        // The second read is the cache's — no new fetch,
        // and an empty id set never reaches the list.
        let again = await service.genreNames(forIds: [28], mediaKind: "movie")
        #expect(again == ["Action"])
        let none = await service.genreNames(forIds: [], mediaKind: "movie")
        #expect(none.isEmpty)
        #expect(script.requests.count == 1)
    }

    @Test func cachedRatingsReadsOnlyCachedDetails() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let script = FetchScript { _ in throw TmdbErrorV2.requestFailed("must not fetch") }
        let service = makeService(container: container, script: script)
        let store = await service.store

        let rated = TmdbDetailsV2(id: 1, title: "Rated Film", voteAverage: 8.4)
        await store.write(
            key: TmdbServiceV2.cacheKey(title: "Rated Film", year: 2020),
            kind: "metadata", value: rated)
        let unrated = TmdbDetailsV2(id: 2, title: "Unrated Film")
        await store.write(
            key: TmdbServiceV2.cacheKey(title: "Unrated Film", year: 2020),
            kind: "metadata", value: unrated)

        let films = [
            TmdbFilmInputV2(key: "film|rated", title: "Rated Film", year: 2020, kind: "movies"),
            TmdbFilmInputV2(key: "film|unrated", title: "Unrated Film", year: 2020, kind: "movies"),
            TmdbFilmInputV2(key: "film|absent", title: "Absent Film", year: 2020, kind: "movies"),
        ]
        let ratings = await service.cachedRatings(for: films)
        #expect(ratings == ["film|rated": 8.4])
        #expect(script.requests.isEmpty)
    }
    @Test func resolvedMediaKindAndStampingRules() {
        // Direct fixtures: unstamped is a movie (the
        // rails tests' rule), an explicit media_type wins.
        #expect(TmdbTitleV2(id: 1, title: "Dune").resolvedMediaKind == "movie")
        #expect(TmdbTitleV2(id: 2, mediaType: "tv", name: "Show").resolvedMediaKind == "tv")
        // Stamping fills a missing or unusable media_type
        // and never overwrites a valid one.
        let stamped = TmdbTitleV2(id: 3, name: "Show").stampingMediaKindIfMissing("tv")
        #expect(stamped.mediaType == "tv")
        let invalid = TmdbTitleV2(id: 4, mediaType: "person").stampingMediaKindIfMissing("tv")
        #expect(invalid.mediaType == "tv")
        let explicit = TmdbTitleV2(id: 5, mediaType: "movie").stampingMediaKindIfMissing("tv")
        #expect(explicit.mediaType == "movie")
    }

    @Test func tvEndpointsStampMissingMediaType() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let script = FetchScript { request in
            switch request.path {
            case "/tv/popular":
                // The curated TV shape: no media_type on
                // the first result, one already tagged.
                return Data("{\"results\":[{\"id\":11,\"name\":\"Popular Show\",\"first_air_date\":\"2022-01-01\"},{\"id\":12,\"media_type\":\"tv\",\"name\":\"Tagged Show\",\"first_air_date\":\"2023-01-01\"}]}".utf8)
            case "/trending/tv/week":
                return Data("{\"results\":[{\"id\":13,\"name\":\"Trending Show\",\"first_air_date\":\"2024-01-01\"}]}".utf8)
            case "/movie/popular":
                return Data("{\"results\":[{\"id\":14,\"title\":\"Popular Film\",\"release_date\":\"2024-01-01\"}]}".utf8)
            default:
                throw TmdbErrorV2.notFound
            }
        }
        let service = makeService(container: container, script: script)

        let curated = await service.curatedList(.popularTV)
        #expect(curated.map(\.resolvedMediaKind) == ["tv", "tv"])
        #expect(curated.map(\.mediaType) == ["tv", "tv"])
        // The stamp is cached with the response: the
        // second read fetches nothing and stays TV.
        let again = await service.curatedList(.popularTV)
        #expect(again.map(\.resolvedMediaKind) == ["tv", "tv"])
        #expect(script.requests.count == 1)

        let trending = await service.trending(mode: "tv")
        #expect(trending.map(\.resolvedMediaKind) == ["tv"])
        let movies = await service.curatedList(.popularMovie)
        #expect(movies.map(\.resolvedMediaKind) == ["movie"])
    }

    @Test func unstampedCachedRowIsStampedOnRead() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let script = FetchScript { _ in throw TmdbErrorV2.requestFailed("must not fetch") }
        let service = makeService(container: container, script: script)
        let store = await service.store

        // A row cached before stamping existed.
        await store.write(
            key: "curated|popular-tv", kind: "curated",
            value: TmdbSearchResponseV2(results: [
                TmdbTitleV2(id: 21, name: "Legacy Show", firstAirDate: "2021-01-01")
            ]))
        let titles = await service.curatedList(.popularTV)
        #expect(titles.map(\.resolvedMediaKind) == ["tv"])
        let cacheOnly = await service.cachedCuratedList(.popularTV)
        #expect(cacheOnly.map(\.resolvedMediaKind) == ["tv"])
        #expect(script.requests.isEmpty)
    }

    @Test func tvRecommendationsStampMissingMediaType() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let script = FetchScript { request in
            if request.path.hasPrefix("/search/") {
                return Data("{\"results\":[{\"id\":5,\"name\":\"Some Show\",\"first_air_date\":\"2022-01-01\"}]}".utf8)
            }
            if request.path == "/tv/5/recommendations" {
                return Data("{\"results\":[{\"id\":6,\"name\":\"Related Show\",\"first_air_date\":\"2023-01-01\"}]}".utf8)
            }
            throw TmdbErrorV2.notFound
        }
        let service = makeService(container: container, script: script)

        let titles = await service.recommendations(
            title: "Some Show", year: 2022, mediaKind: "tv")
        #expect(titles.map(\.displayTitle) == ["Related Show"])
        #expect(titles.map(\.resolvedMediaKind) == ["tv"])
    }

    /// The Dec 10, 2026 red build: `titleDetails`
    /// returned an UNLABELLED tuple while
    /// TmdbTitleSheetV2 read `.details` / `.providers`.
    /// This test reads the labels exactly as the sheet
    /// does, so dropping them again is a test-target
    /// compile error, not a surprise in the app build —
    /// and it pins the behaviour behind them: cached
    /// details answer with the providers fetch failing
    /// to an empty list, and no key means both empty
    /// with zero fetches.
    @Test func titleDetailsReturnsLabelledDetailsAndProviders() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let script = FetchScript { _ in throw TmdbErrorV2.requestFailed("offline") }
        let service = makeService(container: container, script: script)
        let store = await service.store
        await store.write(
            key: "tmdb|7|movie|details", kind: "metadata",
            value: TmdbDetailsV2(id: 7, title: "Dune"))

        let result = await service.titleDetails(id: 7, mediaKind: "movie")
        #expect(result.details?.id == 7)
        #expect(result.providers.isEmpty)

        let keyless = makeService(container: container, script: script, key: nil)
        let empty = await keyless.titleDetails(id: 7, mediaKind: "movie")
        #expect(empty.details == nil)
        #expect(empty.providers.isEmpty)
    }

    /// The Dec 10, 2026 red builds, second pair: the
    /// featured hero read `title.backdropURL`, which no
    /// model built (both carried `backdrop_path`), and
    /// the suggestions warm built a `Set<[Int]>` because
    /// `flatMap(\.genreIds)` over an OPTIONAL list is a
    /// compactMap, not a flatten. Pinned here: backdrop
    /// mirrors poster (w1280 hero-wide, "" when missing
    /// or empty, on titles AND details), and the genre
    /// set is flat with genre-less titles contributing
    /// nothing.
    @Test func backdropURLAndFlatGenreIds() {
        let title = TmdbTitleV2(
            id: 1, title: "Dune",
            posterPath: "/p.jpg", backdropPath: "/b.jpg",
            genreIds: [878, 12])
        #expect(title.posterURL == "https://image.tmdb.org/t/p/w500/p.jpg")
        #expect(title.backdropURL == "https://image.tmdb.org/t/p/w1280/b.jpg")
        #expect(TmdbTitleV2(id: 2).backdropURL == "")
        #expect(TmdbTitleV2(id: 3, backdropPath: "").backdropURL == "")
        #expect(TmdbDetailsV2(id: 1, backdropPath: "/b.jpg").backdropURL
            == "https://image.tmdb.org/t/p/w1280/b.jpg")
        #expect(TmdbDetailsV2(id: 2).backdropURL == "")

        let ids = TmdbTitleV2.genreIds(in: [
            title,
            TmdbTitleV2(id: 2, genreIds: [12, 28]),
            TmdbTitleV2(id: 3),                 // TMDB omitted genre_ids
            TmdbTitleV2(id: 4, genreIds: []),
        ])
        #expect(ids == [878, 12, 28])
        #expect(TmdbTitleV2.genreIds(in: []).isEmpty)
    }
}
