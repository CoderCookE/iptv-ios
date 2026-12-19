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

    private let container: ModelContainer
    /// The completion fingerprint's home, injected for
    /// the reason DedupeService's is: a fingerprint
    /// describes one store, so a test's in-memory store
    /// brings its own defaults instead of being stamped
    /// done by another store with the same counts.
    private let defaults: UserDefaults
    let tmdb: TmdbServiceV2
    let probe = ExecutorProbe()

    private var inFlight: (task: Task<EnrichmentOutcomeV2, Never>, token: UUID)?

    // Attempts, claimed by film key (see the header).
    private var cacheChecked: Set<String> = []
    private var genreFetched: Set<String> = []
    private var providerPrimed: Set<String> = []

    init(
        container: ModelContainer, tmdb: TmdbServiceV2? = nil,
        defaults: UserDefaults = .standard
    ) {
        self.container = container
        self.tmdb = tmdb ?? TmdbServiceV2(container: container)
        self.defaults = defaults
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
        // scan walks the whole catalog, so it never
        // overlaps dedupe or series grouping.
        guard !BulkWorkPauseV2.isPaused else { return outcome }
        guard !BulkJobHoldV2.isHeld(BulkJobV2.enrichment, defaults: defaults),
              !BulkMemoryGuardV2.defers(BulkJobV2.enrichment)
        else { return outcome }
        guard await BulkWorkGateV2.shared.acquire("enrichment") else {
            return outcome
        }
        defer { BulkWorkGateV2.shared.release("enrichment") }
        let fingerprintAtStart = BulkJobBookkeepingV2.fingerprint(
            container: container, includeTmdbCache: true)
        guard BulkJobBookkeepingV2.shouldRun(
            job: "enrichment", fingerprint: fingerprintAtStart,
            defaults: defaults)
        else { return outcome }
        LaunchMarkerV2.noteBulkStarted(
            job: BulkJobV2.enrichment, defaults: defaults)
        defer {
            LaunchMarkerV2.noteBulkFinished(
                job: BulkJobV2.enrichment, defaults: defaults)
        }

        // A page at a time, whole (Dec 10, 2026, deferred
        // #1, now a blocker: the TV crashed a minute after
        // Resume). What this replaces held the catalog
        // twice - every film, every genre-less film - plus
        // a lifetime claim set of every genre-less key,
        // before doing any work: on 1.17M rows that is the
        // pass's whole memory story. Nothing here needs
        // the catalog together: genres are per film,
        // provider priming is per film, and the two network
        // halves were always capped at 30 a run. So each
        // light page is finished and dropped - cache genres
        // read and applied, providers primed from cache -
        // and the only things that cross pages are counts
        // and two claim lists bounded by those caps, filled
        // in scan order exactly as the whole-array pass
        // filled them. The store pass no longer adds to the
        // lifetime cache claim set either: the completion
        // fingerprint is what stops an unchanged catalog
        // being walked again, and a set of a million keys
        // to remember that was the bug wearing a rule's
        // clothes. (The held-rows pass keeps its claims;
        // its input is what a screen holds.)
        //
        // Paging honesty: unsorted offset pages, as
        // before, because a sort re-orders a million rows
        // per page (the Dec 10 trace law) and this pass
        // mutates only genreKeys, never row identity or
        // count - its own writes cannot shift its offsets.
        // A load landing mid-pass can, exactly as it could
        // before; the load moves the fingerprint, so the
        // next pass covers whatever shifted. Per-film work
        // is idempotent, so a row seen twice costs a cache
        // read, never a wrong genre.
        let pageSize = BulkMemoryGuardV2.scanPageSize()
        // Kids-session priority (KidsLoadPriorityV2, Dec
        // 13, 2026): the network halves below are capped
        // at 30 a run, claimed in scan order - in a kids
        // session that could spend the whole cap on
        // titles the kid cannot see. The restriction is
        // read ONCE, from the active profile's row - the
        // same KidsRestrictionV2 value the catalog
        // filters enforce with - and admitted titles
        // claim first. A standard session never enters
        // the admitted lists: its claims stay pure scan
        // order, exactly as before. The lists are bounded
        // by the caps, never by the catalog.
        let kidsRestriction: KidsRestrictionV2 = {
            let context = ModelContext(container)
            let profiles = (try? context.fetch(
                FetchDescriptor<ViewingProfileV2>())) ?? []
            return KidsRestrictionV2.active(profiles: profiles)
        }()
        var genreFetchClaims: [TmdbFilmInputV2] = []
        var providerClaims: [TmdbFilmInputV2] = []
        var admittedGenreClaims: [TmdbFilmInputV2] = []
        var admittedProviderClaims: [TmdbFilmInputV2] = []
        var offset = 0
        while true {
            if Task.isCancelled { return outcome }
            if BulkWorkPauseV2.isPaused { return outcome }
            let pageStarted = Date()
            var descriptor = FetchDescriptor<FilmV2>()
            descriptor.propertiesToFetch = [
                \.key, \.title, \.year, \.kind, \.genreKeys,
                \.showKey, \.usCertification]
            descriptor.fetchLimit = pageSize
            descriptor.fetchOffset = offset
            let page: [(input: TmdbFilmInputV2, hasGenres: Bool,
                        showKey: String, certification: String)] =
                autoreleasepool {
                    probe.record()
                    let pageContext = ModelContext(container)
                    return ((try? pageContext.fetch(descriptor)) ?? []).map { film in
                        (input: TmdbFilmInputV2(
                            key: film.key, title: film.title,
                            year: film.year, kind: film.kind),
                         hasGenres: !IngestProjection.keys(in: film.genreKeys).isEmpty,
                         showKey: film.showKey,
                         certification: film.usCertification)
                    }
                }
            if page.isEmpty { break }
            outcome.filmsScanned += page.count
            let films = page.map(\.input)
            let genreless = page.filter { !$0.hasGenres }.map(\.input)
            outcome.genrelessFilms += genreless.count

            // Genres, cache half, this page only.
            let cacheClaims = genreless.filter { !cacheChecked.contains($0.key) }
            var genresByKey: [String: [String]] = [:]
            if !cacheClaims.isEmpty {
                let cached = await tmdb.cachedGenres(for: cacheClaims)
                for (key, genres) in cached where !genres.isEmpty {
                    genresByKey[key] = genres
                }
                outcome.cacheGenreHits += genresByKey.count
            }
            if !genresByKey.isEmpty {
                outcome.genresApplied += applyGenres(
                    genresByKey, in: ModelContext(container))
            }
            // The network half's claims, first come in scan
            // order, capped - the whole-array rule, kept.
            // In a kids session the fence-admitted subset
            // claims first (KidsLoadPriorityV2): page rows
            // carry their show key and certification stamp,
            // so the admission test is the catalog filters'
            // own allowsFilm, not a second rule.
            func admitted(_ entry: (input: TmdbFilmInputV2, hasGenres: Bool,
                                    showKey: String, certification: String)) -> Bool {
                kidsRestriction.isKids && kidsRestriction.allowsFilm(
                    entry.input.key, showKey: entry.showKey,
                    kind: entry.input.kind, certification: entry.certification)
            }
            for entry in page
            where !entry.hasGenres
                && genresByKey[entry.input.key] == nil
                && !genreFetched.contains(entry.input.key) {
                if admitted(entry) {
                    if admittedGenreClaims.count < Self.genreFetchCap {
                        admittedGenreClaims.append(entry.input)
                    }
                } else if genreFetchClaims.count < Self.genreFetchCap {
                    genreFetchClaims.append(entry.input)
                }
            }
            // Provider priming, cache half, this page only.
            outcome.providersPrimedFromCache +=
                await tmdb.primeProviderCategoriesFromCache(films: films)
            for entry in page
            where !providerPrimed.contains(entry.input.key) {
                if admitted(entry) {
                    if admittedProviderClaims.count < Self.providerPrimeCap {
                        admittedProviderClaims.append(entry.input)
                    }
                } else if providerClaims.count < Self.providerPrimeCap {
                    providerClaims.append(entry.input)
                }
            }

            offset += page.count
            if page.count < pageSize { break }
            try? await Task.sleep(for: .seconds(
                BulkJobBookkeepingV2.restSeconds(
                    afterWorkSeconds: Date().timeIntervalSince(pageStarted))))
        }

        // Kids session: admitted claims lead, the rest
        // follow in scan order, the cap unchanged. A
        // standard session's admitted lists are empty, so
        // its claims stay pure scan order.
        let admittedGenreKeys = Set(admittedGenreClaims.map(\.key))
        genreFetchClaims = KidsLoadPriorityV2.prioritized(
            admittedGenreClaims + genreFetchClaims,
            cap: Self.genreFetchCap,
            admitted: { admittedGenreKeys.contains($0.key) })
        let admittedProviderKeys = Set(admittedProviderClaims.map(\.key))
        providerClaims = KidsLoadPriorityV2.prioritized(
            admittedProviderClaims + providerClaims,
            cap: Self.providerPrimeCap,
            admitted: { admittedProviderKeys.contains($0.key) })

        // Genres, network half: at most the cap, claimed
        // by film so a later run never refetches a film
        // this one already tried.
        genreFetched.formUnion(genreFetchClaims.map(\.key))
        var fetchedGenres: [String: [String]] = [:]
        for film in genreFetchClaims {
            if Task.isCancelled { break }
            outcome.genreFetches += 1
            if let details = await tmdb.details(
                title: film.title, year: film.year, mediaKind: film.mediaKind) {
                let genres = FilmGenresV2.canonicalNames(details.genresList)
                if !genres.isEmpty {
                    fetchedGenres[film.key] = genres
                }
            }
            await Task.yield()
        }
        if !fetchedGenres.isEmpty {
            outcome.genresApplied += applyGenres(
                fetchedGenres, in: ModelContext(container))
        }

        // Provider priming, network half, capped the same.
        providerPrimed.formUnion(providerClaims.map(\.key))
        for film in providerClaims {
            if Task.isCancelled { break }
            outcome.providerFetches += 1
            _ = await tmdb.watchProviders(
                title: film.title, year: film.year, mediaKind: film.mediaKind)
            await Task.yield()
        }
        // Stamp what the pass MET, not what it left
        // behind - the opposite of dedupe, deliberately
        // (Dec 11, 2026, first CI run). The network
        // halves are capped at 30 a run, so a pass that
        // fetched anything has by construction not
        // finished the catalog: films past the cap are
        // still genre-less, and the responses just cached
        // are new input the cache halves have not applied
        // everywhere. Stamping the post-run fingerprint
        // (as this did) declared that state done, and the
        // next launch skipped enrichment until a load
        // happened to move a count - the cap stopped
        // metering across runs and became a lifetime cap
        // per catalog state. The start fingerprint keeps
        // both rules: a run whose fetches grew the TMDB
        // cache leaves a different fingerprint than it
        // stamped, so the next run reaches the genre-less
        // films past the cap; a run that found nothing new (every
        // claim a miss, or a TTL rewrite of a row already
        // counted) leaves the fingerprint it stamped, and
        // an unchanged catalog is not walked again. Cache
        // rows are only ever added for titles not already
        // cached, so the continuing runs are bounded by
        // the catalog, never a loop.
        BulkJobBookkeepingV2.noteCompleted(
            job: "enrichment", fingerprint: fingerprintAtStart,
            defaults: defaults)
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
