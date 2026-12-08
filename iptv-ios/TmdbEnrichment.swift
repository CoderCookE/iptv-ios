// TmdbEnrichment.swift
//
// Genre / provider enrichment as bounded, background passes
// over VALUE snapshots — the second half of the TMDB
// loading-spike fix (see TmdbCacheStore.swift for the first).
//
// The old enrichment lived inside OnDemandView and ran on
// the main actor against the main context: the cache-hit
// half looped over EVERY visible genre-less film calling a
// per-film cache read (one main-context fetch + a full
// details decode each, no yields, re-run wholesale on every
// pass — even for films already checked and found uncached),
// and the network half's provider priming did two more
// main-context fetches per provider per film.
//
// Now:
//  - The view snapshots the films it wants enriched as plain
//    values (FilmEnrichmentInput) on the main actor, claims
//    them through EnrichmentAttempts, and these passes do
//    the rest against TmdbService — whose cache and network
//    both run off the main context (TmdbCacheStore /
//    TmdbNetwork). The passes touch no model objects; the
//    view applies the returned genres in ONE batched step
//    (one save, one derived rebuild), not per film.
//  - Attempts are keyed by FILM, never by catalog pass:
//    EnrichmentAttempts lives in the view's state across
//    catalog reloads, so a reload under a new filter
//    signature re-claims nothing — a film checked once is
//    not re-checked because the catalog re-paged.
//  - Passes are bounded (the ≤30 network caps stay) and
//    yield between films, and the automatic post-entry pass
//    is gated by EnrichmentGate: it runs at most once per
//    catalog signature + count, only after the tab's first
//    build has landed — never during first build, and passes
//    cannot chain back-to-back into a continuous walk.
//    Explicit triggers (pull-to-refresh, the Load buttons)
//    call the same passes directly.

import Foundation
import SwiftData

/// A film to enrich, as plain values — the snapshot the view
/// hands the passes so no main-context model is touched off
/// the main actor.
struct FilmEnrichmentInput: Equatable {
    var key: String
    var title: String
    var year: Int
    var mediaKind: String
}

/// Which films enrichment has already tried, by film key.
/// One instance lives across catalog reloads (it is keyed by
/// film, not by pass), so a signature-change reload does not
/// restart enrichment from zero.
struct EnrichmentAttempts {
    /// Films whose TMDB cache entry has been checked for
    /// genres (hit or miss — a miss is not re-checked).
    private(set) var cacheChecked: Set<String> = []
    /// Films a details fetch has been attempted for.
    private(set) var genreFetched: Set<String> = []
    /// Films a watch-providers priming has been attempted for.
    private(set) var providerPrimed: Set<String> = []

    /// Claim the cache check for these inputs: returns the
    /// ones not claimed before, and claims them. A second
    /// call with the same films — e.g. after a catalog reload
    /// rebuilt the input list — returns none of them again.
    mutating func claimCacheChecks(_ inputs: [FilmEnrichmentInput]) -> [FilmEnrichmentInput] {
        claim(inputs, into: &cacheChecked)
    }

    /// Claim up to `limit` genre fetches (the per-pass cap).
    mutating func claimGenreFetches(_ inputs: [FilmEnrichmentInput], limit: Int) -> [FilmEnrichmentInput] {
        claim(inputs, into: &genreFetched, limit: limit)
    }

    /// Claim up to `limit` provider primings (the per-pass cap).
    mutating func claimProviderPrimes(_ inputs: [FilmEnrichmentInput], limit: Int) -> [FilmEnrichmentInput] {
        claim(inputs, into: &providerPrimed, limit: limit)
    }

    private func claim(
        _ inputs: [FilmEnrichmentInput],
        into set: inout Set<String>,
        limit: Int = .max
    ) -> [FilmEnrichmentInput] {
        var out: [FilmEnrichmentInput] = []
        for input in inputs {
            guard out.count < limit else { break }
            guard !set.contains(input.key) else { continue }
            set.insert(input.key)
            out.append(input)
        }
        return out
    }
}

/// When the AUTOMATIC enrichment pass may run. Explicit
/// triggers bypass this; the automatic pass exists so genres
/// and provider categories fill in after entry without a
/// pull-to-refresh — deferred until the tab is interactive,
/// and once per catalog state, so it cannot chain.
enum EnrichmentGate {
    /// The identity of a catalog state for auto-pass
    /// purposes: the load filter's signature plus how many
    /// films it produced. A Settings change or a refresh that
    /// changes the visible set moves the key; a plain tab
    /// switch back does not.
    static func autoPassKey(signature: String, filmCount: Int) -> String {
        "\(signature)#\(filmCount)"
    }

    /// The auto pass runs only after the first build has
    /// landed, and only when this catalog state has not had
    /// its pass yet.
    static func shouldRunAutoPass(firstBuildDone: Bool, key: String, lastRunKey: String?) -> Bool {
        firstBuildDone && key != lastRunKey
    }
}

/// The passes themselves. Each returns plain values; the
/// caller applies them in one batch.
enum TmdbEnrichment {
    /// Per-pass cap for network genre fetches (unchanged
    /// from the old in-view pass).
    static let genreFetchCap = 30
    /// Per-pass cap for provider primings (unchanged).
    static let providerPrimeCap = 30

    /// The cache-hit half: genres for the claimed films from
    /// the TMDB cache, in ONE store pass (see
    /// TmdbService.cachedGenresBatch). Returns genres keyed
    /// by FILM KEY, ready for one batched apply. No network.
    static func cachedGenresPass(
        films: [FilmEnrichmentInput],
        container: ModelContainer
    ) async -> [String: [String]] {
        guard !films.isEmpty else { return [:] }
        let batch = await TmdbService.cachedGenresBatch(
            films: films.map { (title: $0.title, year: $0.year) },
            container: container)
        var out: [String: [String]] = [:]
        for film in films {
            let cacheKey = TmdbService.cacheKey(title: film.title, year: film.year)
            if let genres = batch[cacheKey] {
                out[film.key] = genres
            }
        }
        return out
    }

    /// The network half: details for the claimed films
    /// (already capped by the claim), genres keyed by film
    /// key. Yields between films so the pass never becomes a
    /// continuous main-thread walk — the fetches themselves
    /// run through TmdbService's throttled, deduped network
    /// actor and its background cache.
    static func fetchGenresPass(
        films: [FilmEnrichmentInput],
        container: ModelContainer
    ) async -> [String: [String]] {
        var out: [String: [String]] = [:]
        for film in films {
            if Task.isCancelled { break }
            if let details = await TmdbService.details(
                title: film.title, year: film.year,
                mediaKind: film.mediaKind, container: container) {
                let genres = VodFilmGenres.canonicalNames((details.genres ?? []).map(\.name))
                if !genres.isEmpty {
                    out[film.key] = genres
                }
            }
            await Task.yield()
        }
        return out
    }

    /// Provider priming: watch providers for the claimed
    /// films, fetched only for the side effect — TmdbService
    /// records each provider's category, which is what
    /// Settings groups by. Returns how many films were
    /// primed. Yields between films, like the genre pass.
    static func primeProvidersPass(
        films: [FilmEnrichmentInput],
        container: ModelContainer
    ) async -> Int {
        var primed = 0
        for film in films {
            if Task.isCancelled { break }
            _ = await TmdbService.watchProviders(
                title: film.title, year: film.year,
                mediaKind: film.mediaKind, container: container)
            primed += 1
            await Task.yield()
        }
        return primed
    }
}
