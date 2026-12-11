// EnrichmentService.swift (v2)
//
// Genre / provider enrichment — Milestone 9 of the
// rebuild (docs/REBUILD.md B.7 / B.3): v1's
// TmdbEnrichment passes, rebuilt as the actor the
// B.3 inventory names (EnrichmentService.run, actor +
// single-flight, EnrichmentProbeTests).
//
// What v1 did from inside OnDemandView, this does
// from the store side:
//
//   - The pass reads the catalog as LIGHT VALUES in
//     pages (key / title / year / kind / genreKeys) —
//     no view, no @Model object crosses out.
//   - Genres come cache-first: ONE batched cache pass
//     (TmdbServiceV2.cachedGenres) over every
//     genre-less film, then network details fetches
//     for the unclaimed remainder, capped at 30 per
//     run (v1's genreFetchCap), throttled and deduped
//     by the TMDB network actor.
//   - Applying genres WRITES FilmV2.genreKeys in this
//     actor's own context, unioned with what is
//     stored — the write-side counterpart of ingest's
//     never-clobber rule (M2): a TMDB genre set joins
//     the stored set, it never replaces it.
//   - Provider priming records each seen provider's
//     category on WatchProviderPrefV2 (what Settings
//     groups by): cache-only priming for the whole
//     catalog first, then network watch-providers
//     calls capped at 30 per run (v1's providerPrimeCap).
//   - Attempts are claimed by FILM KEY inside the
//     service and survive across runs of the same
//     instance: a film checked once is not re-checked
//     because a later run rebuilt the input list
//     (v1's EnrichmentAttempts rule).
//
// Sequencing (B.3.5): the post-entry sequence runs
// dedupe first and awaits it; this service's run is
// the enrichment step, and the TMDB cache-only warm
// (TmdbWarmV2) runs after it. The single-flight here
// means a second caller — On Demand's held-rows
// enrichment at a rebuild boundary — joins the
// in-flight run instead of starting a parallel
// store-writing pass (B.3.4).

import Foundation
import SwiftData

/// What one enrichment run did, as values.
struct EnrichmentOutcomeV2: Equatable, Sendable {
    /// Films in the catalog when the pass scanned.
    var filmsScanned: Int = 0
    /// Genre-less films the pass considered.
    var genrelessFilms: Int = 0
    /// Films whose genres came from the TMDB cache.
    var cacheGenreHits: Int = 0
    /// Network details fetches attempted (≤ cap).
    var genreFetches: Int = 0
    /// Films whose stored genreKeys actually changed.
    var genresApplied: Int = 0
    /// Films whose provider categories were primed
    /// from a cached providers response.
    var providersPrimedFromCache: Int = 0
    /// Network watch-providers calls made (≤ cap).
    var providerFetches: Int = 0
    /// Executor probe (B.3.2).
    var ranOnMainThread: Bool = false
}

/// The cache-only TMDB warm step (B.3.5's third
/// step): everything it returns comes from
/// TmdbCacheEntryV2 rows already on disk — trending
/// and the mode's curated lists read cache-only,
/// cached genres applied to the warmed film slice,
/// provider categories primed from cached responses.
/// No network, no stale fallback: a miss is an empty
/// result, and the tab's normal post-entry paths
/// fetch as before. (v1's TmdbWarmResult, rebuilt:
/// v1 warmed inside the preload; B.3.5 puts the warm
/// AFTER entry, as the post-entry sequence's last
/// step, cache-only by the same construction.)
struct TmdbWarmResultV2: Equatable, Sendable {
    var trending: [TmdbTitleV2] = []
    var curated: [String: [TmdbTitleV2]] = [:]
    /// Genres applied to the warmed films, keyed by
    /// film key — the caller (On Demand) merges these
    /// into its held rows at the boundary.
    var genresByFilmKey: [String: [String]] = [:]
    var providersPrimed: Int = 0
    var ranOnMainThread: Bool = false
}

actor EnrichmentService {
    /// Per-run cap for network genre fetches (v1's
    /// genreFetchCap, unchanged).
    nonisolated static let genreFetchCap = 30
    /// Per-run cap for network provider primings
    /// (v1's providerPrimeCap, unchanged).
    nonisolated static let providerPrimeCap = 30
    /// Light rows per scan page.
    private static var pageSize: Int {
        #if os(tvOS)
        10_000
        #else
        50_000
        #endif
    }

    private let container: ModelContainer
    let tmdb: TmdbServiceV2
    let probe = ExecutorProbe()

    private var inFlight: (task: Task<EnrichmentOutcomeV2, Never>, token: UUID)?

    // Attempts, claimed by film key (see the header).
    private var cacheChecked: Set<String> = []
    private var genreFetched: Set<String> = []
    private var providerPrimed: Set<String> = []

    init(container: ModelContainer, tmdb: TmdbServiceV2? = nil) {
        self.container = container
        self.tmdb = tmdb ?? TmdbServiceV2(container: container)
    }

    /// Run the pass, or join the run already in
    /// flight: the joiner awaits the owner's outcome
    /// instead of starting a parallel pass (B.3.4).
    func run() async -> EnrichmentOutcomeV2 {
        if let inFlight {
            return await inFlight.task.value
        }
        let token = UUID()
        let task = Task<EnrichmentOutcomeV2, Never> { [weak self] in
            guard let self else { return EnrichmentOutcomeV2() }
            let outcome = await self.perform()
            await self.clearInFlight(token: token)
            return outcome
        }
        inFlight = (task: task, token: token)
        return await task.value
    }

    private func clearInFlight(token: UUID) {
        if inFlight?.token == token {
            inFlight = nil
        }
    }

    /// One pass. Store reads/writes happen on this
    /// actor's context; TMDB work hops to the TMDB
    /// service actor. Nothing here touches a view.
    private func perform() async -> EnrichmentOutcomeV2 {
        probe.record()
        var outcome = EnrichmentOutcomeV2(
            ranOnMainThread: probe.lastRunOnMainThread ?? true)
        guard await tmdb.hasKey else { return outcome }
        // One bulk job at a time (BulkWorkGateV2): this
        // scan holds whole-catalog arrays, so it never
        // overlaps dedupe or series grouping.
        guard !BulkWorkPauseV2.isPaused else { return outcome }
        guard !BulkJobHoldV2.isHeld(BulkJobV2.enrichment),
              !BulkMemoryGuardV2.defers(BulkJobV2.enrichment)
        else { return outcome }
        guard await BulkWorkGateV2.shared.acquire("enrichment") else {
            return outcome
        }
        defer { BulkWorkGateV2.shared.release("enrichment") }
        let fingerprintAtStart = BulkJobBookkeepingV2.fingerprint(
            container: container, includeTmdbCache: true)
        guard BulkJobBookkeepingV2.shouldRun(
            job: "enrichment", fingerprint: fingerprintAtStart)
        else { return outcome }
        LaunchMarkerV2.noteBulkStarted(job: BulkJobV2.enrichment)
        defer { LaunchMarkerV2.noteBulkFinished(job: BulkJobV2.enrichment) }

        // Light scan of the whole catalog, a fresh
        // context per page: one context registered all
        // 1.17M films for the pass's whole life (Dec 10,
        // 2026 launch audit; dedupe had the same shape).
        var films: [TmdbFilmInputV2] = []
        var genreless: [TmdbFilmInputV2] = []
        var offset = 0
        while true {
            if Task.isCancelled { return outcome }
            let pageStarted = Date()
            // No sort: sorted offset pages re-sort the
            // whole catalog per page (Dec 10 trace law).
            var descriptor = FetchDescriptor<FilmV2>()
            descriptor.propertiesToFetch = [\.key, \.title, \.year, \.kind, \.genreKeys]
            descriptor.fetchLimit = Self.pageSize
            descriptor.fetchOffset = offset
            let page: [(input: TmdbFilmInputV2, hasGenres: Bool)] =
                autoreleasepool {
                    probe.record()
                    let pageContext = ModelContext(container)
                    return ((try? pageContext.fetch(descriptor)) ?? []).map { film in
                        (input: TmdbFilmInputV2(
                            key: film.key, title: film.title,
                            year: film.year, kind: film.kind),
                         hasGenres: !IngestProjection.keys(in: film.genreKeys).isEmpty)
                    }
                }
            if page.isEmpty { break }
            for row in page {
                films.append(row.input)
                if !row.hasGenres { genreless.append(row.input) }
            }
            offset += page.count
            if page.count < Self.pageSize { break }
            try? await Task.sleep(for: .seconds(
                BulkJobBookkeepingV2.restSeconds(
                    afterWorkSeconds: Date().timeIntervalSince(pageStarted))))
        }
        outcome.filmsScanned = films.count
        outcome.genrelessFilms = genreless.count

        // Genres, cache half: claim the unclaimed
        // genre-less films and read the cache in ONE
        // batched pass.
        let cacheClaims = genreless.filter { !cacheChecked.contains($0.key) }
        cacheChecked.formUnion(cacheClaims.map(\.key))
        var genresByKey: [String: [String]] = [:]
        if !cacheClaims.isEmpty {
            let cached = await tmdb.cachedGenres(for: cacheClaims)
            for (key, genres) in cached where !genres.isEmpty {
                genresByKey[key] = genres
            }
            outcome.cacheGenreHits = genresByKey.count
        }

        // Genres, network half: details for the
        // still-genre-less remainder, capped, claimed
        // by film so a later run never refetches a
        // film this one already tried.
        let uncached = genreless.filter { genresByKey[$0.key] == nil }
        let fetchClaims = Array(
            uncached.filter { !genreFetched.contains($0.key) }
                .prefix(Self.genreFetchCap))
        genreFetched.formUnion(fetchClaims.map(\.key))
        for film in fetchClaims {
            if Task.isCancelled { break }
            outcome.genreFetches += 1
            if let details = await tmdb.details(
                title: film.title, year: film.year, mediaKind: film.mediaKind) {
                let genres = FilmGenresV2.canonicalNames(details.genresList)
                if !genres.isEmpty {
                    genresByKey[film.key] = genres
                }
            }
            await Task.yield()
        }

        // Apply: union into the stored genreKeys, one
        // context, one save — never a clobber.
        if !genresByKey.isEmpty {
            outcome.genresApplied = applyGenres(
                genresByKey, in: ModelContext(container))
        }

        // Provider priming: cache-only for the whole
        // catalog, then network calls for the
        // unprimed remainder, capped.
        if !films.isEmpty {
            outcome.providersPrimedFromCache =
                await tmdb.primeProviderCategoriesFromCache(films: films)
            let primeClaims = Array(
                films.filter { !providerPrimed.contains($0.key) }
                    .prefix(Self.providerPrimeCap))
            providerPrimed.formUnion(primeClaims.map(\.key))
            for film in primeClaims {
                if Task.isCancelled { break }
                outcome.providerFetches += 1
                _ = await tmdb.watchProviders(
                    title: film.title, year: film.year, mediaKind: film.mediaKind)
                await Task.yield()
            }
        }
        BulkJobBookkeepingV2.noteCompleted(
            job: "enrichment",
            fingerprint: BulkJobBookkeepingV2.fingerprint(
                container: container, includeTmdbCache: true))
        return outcome
    }

    /// Union `genresByKey` into the stored films'
    /// genreKeys. Returns how many rows changed.
    private func applyGenres(
        _ genresByKey: [String: [String]], in context: ModelContext
    ) -> Int {
        var changed = 0
        let wanted = Set(genresByKey.keys)
        var descriptor = FetchDescriptor<FilmV2>()
        descriptor.predicate = #Predicate { wanted.contains($0.key) }
        let rows = (try? context.fetch(descriptor)) ?? []
        for film in rows {
            guard let newGenres = genresByKey[film.key] else { continue }
            let union = FilmGenresV2.canonical.filter {
                IngestProjection.keys(in: film.genreKeys).contains($0) || newGenres.contains($0)
            }
            let padded = IngestProjection.paddedKeys(union)
            if padded != film.genreKeys {
                film.genreKeys = padded
                changed += 1
            }
        }
        if changed > 0 { try? context.save() }
        return changed
    }

    // MARK: - The warm step (cache-only)

    /// The post-entry sequence's third step, and On
    /// Demand's boundary refresh of TMDB rail data:
    /// cache-only reads for one mode, over the films
    /// the caller holds. Runs on this actor; every
    /// value it returns was already on disk.
    func warm(mode: String, films: [TmdbFilmInputV2]) async -> TmdbWarmResultV2 {
        probe.record()
        var result = TmdbWarmResultV2(
            ranOnMainThread: probe.lastRunOnMainThread ?? true)
        result.trending = await tmdb.cachedTrending(mode: mode)
        for list in TmdbCuratedListV2.forMode(mode) {
            let titles = await tmdb.cachedCuratedList(list)
            if !titles.isEmpty {
                result.curated[list.rawValue] = titles
            }
        }
        if !films.isEmpty {
            result.genresByFilmKey = await tmdb.cachedGenres(for: films)
            result.providersPrimed =
                await tmdb.primeProviderCategoriesFromCache(films: films)
        }
        return result
    }

    /// Enrich genres for a HELD row set (On Demand's
    /// boundary pass, v1's held-rows enrichment): the
    /// same cache-then-network shape as the store
    /// pass, but it RETURNS the genres instead of
    /// writing them — the view merges them into its
    /// held rows and refreezes its rails, and the
    /// store write happens too (the catalog rows are
    /// the durable copy; the next catalog rebuild
    /// reads them back). Claims are shared with the
    /// store pass: a film claimed here is not
    /// re-claimed there.
    func enrichGenres(for films: [TmdbFilmInputV2]) async -> [String: [String]] {
        probe.record()
        guard await tmdb.hasKey else { return [:] }
        let genreless = films
        let cacheClaims = genreless.filter { !cacheChecked.contains($0.key) }
        cacheChecked.formUnion(cacheClaims.map(\.key))
        var out: [String: [String]] = [:]
        if !cacheClaims.isEmpty {
            let cached = await tmdb.cachedGenres(for: cacheClaims)
            for (key, genres) in cached where !genres.isEmpty {
                out[key] = genres
            }
        }
        let uncached = genreless.filter { out[$0.key] == nil }
        let fetchClaims = Array(
            uncached.filter { !genreFetched.contains($0.key) }
                .prefix(Self.genreFetchCap))
        genreFetched.formUnion(fetchClaims.map(\.key))
        for film in fetchClaims {
            if Task.isCancelled { break }
            if let details = await tmdb.details(
                title: film.title, year: film.year, mediaKind: film.mediaKind) {
                let genres = FilmGenresV2.canonicalNames(details.genresList)
                if !genres.isEmpty {
                    out[film.key] = genres
                }
            }
            await Task.yield()
        }
        if !out.isEmpty {
            let context = ModelContext(container)
            _ = applyGenres(out, in: context)
        }
        return out
    }
}
