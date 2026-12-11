// EnrichmentServiceTests.swift
//
// Milestone 9 of the rebuild (docs/REBUILD.md B.7 /
// B.3.5): the v2 enrichment pass — v1's TmdbEnrichment
// behaviour rebuilt over the v2 store, exercised
// through TmdbServiceV2's injected fetch seam (no
// network, no Keychain). What is pinned:
//
//   - Genres come cache-first: ONE batched cache pass
//     over the genre-less films, then network details
//     for the unclaimed remainder — and applying them
//     UNIONS into the stored genreKeys, never a
//     clobber.
//   - The network half is capped at 30 per run (v1's
//     genreFetchCap) and claims are by film key across
//     runs of one service instance: a film tried once
//     is not retried because a later run rebuilt the
//     input list.
//   - Provider priming records provider categories
//     (cache first, then capped network calls) on the
//     prefs Settings groups by.
//   - enrichGenres(for:) — the held-rows pass —
//     returns the genres AND writes them through to
//     the store, sharing its claims with the store
//     pass.
//   - warm(mode:films:) is cache-only: it answers from
//     rows already on disk and never fetches.
//   - No TMDB key: the run is a no-op.

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

@Suite(.serialized)
struct EnrichmentServiceTests {

    /// Counts fetcher calls and answers from a script
    /// (the TmdbServiceV2Tests seam, duplicated — the
    /// suites stay independent).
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

        func count(path: String) -> Int {
            lock.lock()
            defer { lock.unlock() }
            return requests.filter { $0.path == path }.count
        }
    }

    private func makeTmdb(
        container: ModelContainer,
        script: FetchScript,
        key: String? = "test-key"
    ) -> TmdbServiceV2 {
        TmdbServiceV2(
            container: container,
            fetcher: { request in try await script.fetch(request) },
            keyProvider: { key })
    }


    /// This store's own bookkeeping: the completion
    /// fingerprint describes one store, and the standard
    /// defaults would let another test's same-sized
    /// catalog stamp this one done (Dec 11, 2026, first
    /// CI run).
    private func freshDefaults() -> UserDefaults {
        let name = "catalog.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    private func makeService(
        _ container: ModelContainer, _ tmdb: TmdbServiceV2
    ) -> EnrichmentService {
        EnrichmentService(
            container: container, tmdb: tmdb, defaults: freshDefaults())
    }

    private func seedFilm(
        _ context: ModelContext,
        key: String, title: String, year: Int,
        kind: String = "movies", genreKeys: String = ""
    ) {
        context.insert(FilmV2(
            key: key, title: title, year: year, kind: kind,
            genreKeys: genreKeys, nameSearch: title.lowercased()))
    }

    private func storedGenreKeys(
        _ container: ModelContainer, key: String
    ) throws -> String {
        let wanted = key
        let context = ModelContext(container)
        let film = try context.fetch(FetchDescriptor<FilmV2>(
            predicate: #Predicate { $0.key == wanted })).first
        return film?.genreKeys ?? "<missing>"
    }

    private func detailsJSON(id: Int, genres: [String]) -> Data {
        let genreObjects = genres.enumerated().map { index, name in
            "{\"id\":\(100 + index),\"name\":\"\(name)\"}"
        }.joined(separator: ",")
        return Data(
            "{\"id\":\(id),\"genres\":[\(genreObjects)]}".utf8)
    }

    // MARK: - Cache first, network for the rest, unioned

    @Test func runAppliesCacheGenresThenNetworkGenres() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        seedFilm(context, key: "vod|cached film|2001",
                 title: "Cached Film", year: 2001)
        seedFilm(context, key: "vod|network film|2020",
                 title: "Network Film", year: 2020)
        seedFilm(context, key: "vod|quiet film|2019",
                 title: "Quiet Film", year: 2019,
                 genreKeys: IngestProjection.paddedKeys(["Comedy"]))
        try context.save()

        let netflixJSON = Data(
            "{\"id\":11,\"results\":{\"US\":{\"flatrate\":[{\"provider_id\":8,\"provider_name\":\"Netflix\",\"display_priority\":1}]}}}".utf8)
        let script = FetchScript { request in
            if request.path == "/search/movie",
               request.query["query"] == "Network Film" {
                return Data(
                    "{\"results\":[{\"id\":11,\"title\":\"Network Film\",\"release_date\":\"2020-05-01\"}]}".utf8)
            }
            if request.path == "/movie/11" {
                return self.detailsJSON(id: 11, genres: ["Action", "Drama"])
            }
            if request.path == "/movie/11/watch/providers" {
                return netflixJSON
            }
            if request.path.hasPrefix("/search/") {
                return Data("{\"results\":[]}".utf8)
            }
            throw TmdbErrorV2.notFound
        }
        let tmdb = makeTmdb(container: container, script: script)
        // The cache half's row for Cached Film.
        await tmdb.store.write(
            key: TmdbServiceV2.cacheKey(title: "Cached Film", year: 2001),
            kind: "metadata",
            value: TmdbDetailsV2(
                id: 21, title: "Cached Film",
                genres: [TmdbGenreV2(id: 18, name: "Drama")]))

        let service = makeService(container, tmdb)
        let outcome = await service.run()

        #expect(outcome.filmsScanned == 3)
        #expect(outcome.genrelessFilms == 2)
        #expect(outcome.cacheGenreHits == 1)
        #expect(outcome.genreFetches == 1)
        #expect(outcome.genresApplied == 2)
        #expect(outcome.providersPrimedFromCache == 0)
        #expect(outcome.providerFetches == 3)
        let cachedKeys = try storedGenreKeys(
            container, key: "vod|cached film|2001")
        #expect(cachedKeys == ";Drama;")
        let networkKeys = try storedGenreKeys(
            container, key: "vod|network film|2020")
        #expect(networkKeys == ";Action;Drama;")
        // The film that already had genres is untouched.
        let quietKeys = try storedGenreKeys(
            container, key: "vod|quiet film|2019")
        #expect(quietKeys == ";Comedy;")
        // Priming recorded Netflix's category for
        // Settings to group by.
        let prefs = await tmdb.store.providerPrefs()
        #expect(prefs[8]?.lastSeenCategory == "Subscription")

        // A second run of the same instance claims
        // nothing again: no genre work remains, and
        // every film's provider priming was claimed by
        // the first run. (Network Film's providers
        // response is now cached, so the cache half of
        // priming reports it.)
        let second = await service.run()
        #expect(second.genrelessFilms == 0)
        #expect(second.cacheGenreHits == 0)
        #expect(second.genreFetches == 0)
        #expect(second.genresApplied == 0)
        #expect(second.providerFetches == 0)
        #expect(second.providersPrimedFromCache == 1)
    }

    // MARK: - The per-run cap meters across runs

    @Test func genreFetchCapMetersAcrossRuns() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        for index in 0..<35 {
            let padded = index < 10 ? "0\(index)" : "\(index)"
            seedFilm(context, key: "vod|cap film \(padded)|2000",
                     title: "Cap Film \(padded)", year: 2000)
        }
        try context.save()

        let script = FetchScript { request in
            if request.path.hasPrefix("/search/") {
                let query = request.query["query"] ?? ""
                let year = request.query["year"] ?? "2000"
                return Data(
                    "{\"results\":[{\"id\":100,\"title\":\"\(query)\",\"release_date\":\"\(year)-01-01\"}]}".utf8)
            }
            if request.path == "/movie/100" {
                return self.detailsJSON(id: 100, genres: ["Drama"])
            }
            if request.path.contains("/watch/providers") {
                return Data("{\"id\":100,\"results\":{}}".utf8)
            }
            throw TmdbErrorV2.notFound
        }
        let tmdb = makeTmdb(container: container, script: script)
        let service = makeService(container, tmdb)

        let first = await service.run()
        #expect(first.genrelessFilms == 35)
        #expect(first.genreFetches == EnrichmentService.genreFetchCap)
        #expect(first.genresApplied == EnrichmentService.genreFetchCap)

        // The second run continues where the first
        // stopped instead of re-claiming the same 30.
        let second = await service.run()
        #expect(second.genreFetches == 5)
        #expect(second.genresApplied == 5)

        let check = ModelContext(container)
        let all = try check.fetch(FetchDescriptor<FilmV2>())
        let enriched = all.filter {
            !IngestProjection.keys(in: $0.genreKeys).isEmpty
        }
        #expect(enriched.count == 35)
    }

    // MARK: - No key, no work

    @Test func noKeyRunIsANoOp() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        seedFilm(context, key: "vod|cached film|2001",
                 title: "Cached Film", year: 2001)
        try context.save()
        let script = FetchScript { _ in throw TmdbErrorV2.noAPIKey }
        let tmdb = makeTmdb(container: container, script: script, key: nil)
        let service = makeService(container, tmdb)

        let outcome = await service.run()
        #expect(outcome.filmsScanned == 0)
        #expect(outcome.genreFetches == 0)
        #expect(outcome.providerFetches == 0)
        #expect(script.requests.isEmpty)
        let keys = try storedGenreKeys(container, key: "vod|cached film|2001")
        #expect(keys == "")
    }

    // MARK: - Held rows: returned AND written, unioned

    @Test func enrichGenresUnionsIntoTheStore() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        seedFilm(context, key: "vod|held film|2015",
                 title: "Held Film", year: 2015,
                 genreKeys: IngestProjection.paddedKeys(["Comedy"]))
        try context.save()
        let script = FetchScript { _ in throw TmdbErrorV2.requestFailed("offline") }
        let tmdb = makeTmdb(container: container, script: script)
        await tmdb.store.write(
            key: TmdbServiceV2.cacheKey(title: "Held Film", year: 2015),
            kind: "metadata",
            value: TmdbDetailsV2(
                id: 31, title: "Held Film",
                genres: [TmdbGenreV2(id: 18, name: "Drama")]))
        let service = makeService(container, tmdb)

        let input = TmdbFilmInputV2(
            key: "vod|held film|2015", title: "Held Film",
            year: 2015, kind: "movies")
        let out = await service.enrichGenres(for: [input])
        #expect(out == ["vod|held film|2015": ["Drama"]])
        // The store write UNIONED with the stored
        // Comedy instead of replacing it.
        let stored = try storedGenreKeys(container, key: "vod|held film|2015")
        #expect(stored == ";Comedy;Drama;")
        #expect(script.requests.isEmpty)
    }

    // MARK: - Claims are shared between the two passes

    @Test func claimsAreSharedBetweenHeldRowsAndStorePass() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        seedFilm(context, key: "vod|shared film|2018",
                 title: "Shared Film", year: 2018)
        try context.save()
        let script = FetchScript { request in
            if request.path == "/search/movie",
               request.query["query"] == "Shared Film" {
                return Data(
                    "{\"results\":[{\"id\":55,\"title\":\"Shared Film\",\"release_date\":\"2018-03-01\"}]}".utf8)
            }
            if request.path == "/movie/55" {
                // A match with NO genres: the fetch is
                // spent, nothing is applied.
                return self.detailsJSON(id: 55, genres: [])
            }
            if request.path.contains("/watch/providers") {
                return Data("{\"id\":55,\"results\":{}}".utf8)
            }
            if request.path.hasPrefix("/search/") {
                return Data("{\"results\":[]}".utf8)
            }
            throw TmdbErrorV2.notFound
        }
        let tmdb = makeTmdb(container: container, script: script)
        let service = makeService(container, tmdb)

        let input = TmdbFilmInputV2(
            key: "vod|shared film|2018", title: "Shared Film",
            year: 2018, kind: "movies")
        let out = await service.enrichGenres(for: [input])
        #expect(out.isEmpty)
        #expect(script.count(path: "/movie/55") == 1)

        // The store pass sees the same film still
        // genre-less — but the held-rows pass already
        // claimed both its cache check and its genre
        // fetch, so the details endpoint is NOT hit
        // again.
        let outcome = await service.run()
        #expect(outcome.genrelessFilms == 1)
        #expect(outcome.genreFetches == 0)
        #expect(script.count(path: "/movie/55") == 1)
    }

    // MARK: - The warm step never leaves the cache

    @Test func warmIsCacheOnly() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        seedFilm(context, key: "vod|cached film|2001",
                 title: "Cached Film", year: 2001)
        try context.save()
        let script = FetchScript { _ in throw TmdbErrorV2.requestFailed("must not be called") }
        let tmdb = makeTmdb(container: container, script: script)
        await tmdb.store.write(
            key: "trending|movie", kind: "trending",
            value: TmdbSearchResponseV2(results: [
                TmdbTitleV2(id: 7, title: "Trending One"),
            ]))
        await tmdb.store.write(
            key: TmdbServiceV2.cacheKey(title: "Cached Film", year: 2001),
            kind: "metadata",
            value: TmdbDetailsV2(
                id: 21, title: "Cached Film",
                genres: [TmdbGenreV2(id: 18, name: "Drama")]))
        let netflix = TmdbProviderV2(
            providerId: 8, providerName: "Netflix",
            logoPath: nil, displayPriority: 1)
        await tmdb.store.write(
            key: TmdbServiceV2.cacheKey(title: "Cached Film", year: 2001),
            kind: "providers",
            value: TmdbWatchProvidersResponseV2(
                id: 21, results: ["US": TmdbRegionProvidersV2(
                    link: nil, flatrate: [netflix], rent: nil,
                    buy: nil, free: nil, ads: nil)]))
        let service = makeService(container, tmdb)

        let input = TmdbFilmInputV2(
            key: "vod|cached film|2001", title: "Cached Film",
            year: 2001, kind: "movies")
        let warm = await service.warm(mode: "movies", films: [input])
        #expect(warm.trending.map(\.displayTitle) == ["Trending One"])
        #expect(warm.genresByFilmKey == ["vod|cached film|2001": ["Drama"]])
        #expect(warm.providersPrimed == 1)
        #expect(script.requests.isEmpty)
    }
}
