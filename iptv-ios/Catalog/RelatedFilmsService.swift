// RelatedFilmsService.swift
//
// "You might also like" for the film detail — Milestone 3
// of the rebuild (docs/REBUILD.md B.2 / B.3 / B.7): v1's
// RelatedFilmsStore, rebuilt as an actor over the v2
// store.
//
// What it replaces is the Dec 8 trace's single biggest
// main-thread cost (A.3.1): FilmDetailView held the whole
// ~30k-film library as live @Model objects and re-filtered
// it inside body evaluation — decoding each film's sources
// JSON and string-matching its kind per film, per pass.
// The fix then, and the design now: ONE paged pass over
// light values on a background actor, computed once per
// presented film, returned as plain values for the view to
// cache in @State.
//
// What changes from v1, per Part B:
//   - Visibility is a QUERY over records: each page's film
//     keys drive one indexed FilmSourceV2 fetch, and a
//     candidate is visible when one of its sources belongs
//     to an enabled source — with v1's slugless rule kept
//     verbatim (a slugless source has no source to check
//     against, so it stays visible; v1's
//     hasSourceFromAnySlug). No JSON decode, no substring
//     test.
//   - Kind is the candidate's STORED kind, read off the
//     light row — v1 computed mediaKind per candidate in
//     the pass; v2 stamped it at ingest (B.8.11).
//   - The RULE is v1's, verbatim (below).

import Foundation
import SwiftData

/// One library film as the related-films rule sees it — a
/// plain value, no model object (v1's RelatedFilmValue,
/// field for field).
struct RelatedFilmRowV2: Equatable, Sendable {
    var key: String
    var title: String
    var year: Int
    var group: String
    var posterURL: String
    var showKey: String = ""
}

/// The presented film, as the rule's target (v1's
/// RelatedTargetValue).
struct RelatedTargetV2: Equatable, Sendable {
    var key: String
    var kind: String
    var group: String
    var year: Int
    var showKey: String = ""
}

/// The pure rule, exactly the one FilmDetailView used to
/// run inside body and v1's store ran after it: a candidate
/// is related when it is not the film itself, is the same
/// kind (movies / TV), and either shares the film's group
/// or sits within a decade of its year (both years known).
/// Visibility (a source from a switched-on playlist) is the
/// service's job, below — it needs the candidate's sources,
/// which the rule's inputs deliberately do not carry.
enum RelatedFilmsV2 {

    static func isRelated(
        _ candidate: RelatedFilmRowV2, kind: String, to target: RelatedTargetV2
    ) -> Bool {
        guard candidate.key != target.key, kind == target.kind else { return false }
        // A show is not related to itself.
        if !target.showKey.isEmpty, candidate.showKey == target.showKey { return false }
        if candidate.group == target.group { return true }
        if target.year > 0, candidate.year > 0,
           abs(candidate.year - target.year) <= 10 { return true }
        return false
    }

    /// The detail's related order: TMDB's recommendations
    /// first, in TMDB's own order, then the library rule's
    /// films that were not already named. The two halves
    /// arrive in different shapes on purpose — the service
    /// takes the TMDB keys as a Set (membership during its
    /// pass) and returns matches by key, while the CALLER
    /// holds the recommendation order — so the merge needs
    /// both, and it lives here as a pure rule rather than
    /// in a view body. A TMDB key the service did not match
    /// (not visible, or gone) drops out; no key appears
    /// twice. (Dec 10, 2026: the view passed its ordered
    /// [String] where the service takes Set<String> — a red
    /// build — and then rendered only the rule's half, so
    /// the recommendations it had just resolved never
    /// showed. Set at the boundary, order kept for here.)
    static func mergedKeys(
        tmdbOrder: [String],
        matchesByKey: [String: RelatedFilmRowV2],
        related: [RelatedFilmRowV2]
    ) -> [String] {
        var seen: Set<String> = []
        var keys: [String] = []
        for key in tmdbOrder where matchesByKey[key] != nil && !seen.contains(key) {
            seen.insert(key)
            keys.append(key)
        }
        for film in related where !seen.contains(film.key) {
            seen.insert(film.key)
            keys.append(film.key)
        }
        return keys
    }
}

/// What one computation returns: the related films (rule
/// order = store order — key order, as v1's pass produced),
/// the library films matching the requested TMDB keys (for
/// the "already in your library" merge), and the executor
/// probe.
struct RelatedFilmsResultV2: Equatable, Sendable {
    var related: [RelatedFilmRowV2] = []
    var matchesByKey: [String: RelatedFilmRowV2] = [:]
    var ranOnMainThread: Bool = false
}

/// The related-films service. An actor (B.3.1): the pass
/// runs on the actor's executor, over a context created
/// from the container inside the call, and returns values.
actor RelatedFilmsService {

    private let container: ModelContainer
    let probe = ExecutorProbe()

    /// Light rows per page of the pass (v1's page size;
    /// the shape v1's FilmCatalogStore used for its own).
    private static let pageSize = 5000

    init(container: ModelContainer) {
        self.container = container
    }

    /// The stored fields the pass reads off one film, as a
    /// value — kind rides along because the rule needs it,
    /// and it is a stored scalar now, not a computation.
    private struct LightFilm {
        var key: String
        var title: String
        var year: Int
        var group: String
        var posterURL: String
        var kind: String
        var showKey: String
        var usCertification: String

        init(_ film: FilmV2) {
            key = film.key
            title = film.title
            year = film.year
            group = film.group
            posterURL = film.posterURL
            kind = film.kind
            showKey = film.showKey
            usCertification = film.usCertification
        }

        var row: RelatedFilmRowV2 {
            RelatedFilmRowV2(
                key: key, title: title, year: year,
                group: group, posterURL: posterURL, showKey: showKey)
        }
    }

    /// One pass over the catalog's light rows, in key
    /// order: visibility from the page's source records,
    /// the rule applied per visible candidate, TMDB matches
    /// collected for visible films whether or not they are
    /// also "related" (v1's merge semantics). A cancelled
    /// pass returns what it had gathered; the caller checks
    /// Task.isCancelled and discards a superseded result.
    func related(
        target: RelatedTargetV2,
        enabledSourceIds: Set<String>,
        tmdbKeys: Set<String>
    ) async -> RelatedFilmsResultV2 {
        probe.record()
        var result = RelatedFilmsResultV2(
            ranOnMainThread: probe.lastRunOnMainThread ?? true)
        let context = ModelContext(container)
        var offset = 0
        while true {
            if Task.isCancelled { return result }
            // Grouped: cards only, so related walks shows
            // and movies instead of every episode, and a
            // show appears once.
            var descriptor = SeriesGroupingStateV2.isReady()
                ? FetchDescriptor<FilmV2>(
                    predicate: #Predicate { $0.isCatalogCard == true },
                    sortBy: [SortDescriptor(\.key)])
                : FetchDescriptor<FilmV2>(
                    sortBy: [SortDescriptor(\.key)])
            descriptor.propertiesToFetch = [
                \.key, \.title, \.year, \.group, \.posterURL, \.kind, \.showKey, \.usCertification,
            ]
            descriptor.fetchLimit = Self.pageSize
            descriptor.fetchOffset = offset
            let page: [LightFilm] = autoreleasepool {
                probe.record()
                return ((try? context.fetch(descriptor)) ?? []).map(LightFilm.init)
            }
            if page.isEmpty { break }
            let visible = visibleFilmKeys(
                forPageKeys: page.map(\.key), enabled: enabledSourceIds,
                in: context)
            // Kids approved-only holds here too (it did
            // not before grouping touched this pass).
            let restriction = KidsRestrictionV2.current()
            for film in page where visible.contains(film.key)
                && restriction.allowsFilm(film.key, showKey: film.showKey, kind: film.kind, certification: film.usCertification)
                && !(restriction.isKids && AdultCategoryV2.isAdult(film.group)) {
                let value = film.row
                if tmdbKeys.contains(film.key) {
                    result.matchesByKey[film.key] = value
                }
                if RelatedFilmsV2.isRelated(value, kind: film.kind, to: target) {
                    result.related.append(value)
                }
            }
            offset += page.count
            if page.count < Self.pageSize { break }
            await Task.yield()
        }
        return result
    }

    /// The subset of `pageKeys` with a source from an
    /// enabled source: ONE indexed fetch over FilmSourceV2
    /// for the page's keys, membership decided in plain
    /// Swift — including the slugless rule (see the file
    /// header).
    private func visibleFilmKeys(
        forPageKeys pageKeys: [String], enabled: Set<String>,
        in context: ModelContext
    ) -> Set<String> {
        guard !pageKeys.isEmpty else { return [] }
        var visible: Set<String> = []
        var index = 0
        while index < pageKeys.count {
            let chunk = Set(pageKeys[index..<min(index + FilmCatalogConstants.keyChunkSize, pageKeys.count)])
            var descriptor = FetchDescriptor<FilmSourceV2>(
                predicate: #Predicate { chunk.contains($0.filmKey) })
            descriptor.propertiesToFetch = [\.filmKey, \.sourceSlug]
            let rows = (try? context.fetch(descriptor)) ?? []
            for row in rows
            where enabled.contains(row.sourceSlug) || row.sourceSlug.isEmpty {
                visible.insert(row.filmKey)
            }
            index += chunk.count
        }
        return visible
    }
}

// MARK: - You may also like (Dec 11, 2026)
//
// Eric, 07:23 EST: "We also lost the 'you may also like
// section on the card'". He was right twice over. The
// TMDB sheet - the card every TMDB rail opened on the
// phone - never had the section at all. The library
// detail had it renamed "Related", last on the screen,
// and loaded last of all: ten catalog searches to
// resolve TMDB's picks, then RelatedFilmsService's walk
// over EVERY card row in the store with an unbounded
// result (same group or within a decade matches most of
// a panel). At a million rows that is a section that
// arrives minutes after anyone stopped looking, if the
// sheet is still open - lost in every way that matters.
//
// This is the replacement both details use: TMDB's
// recommendations (the service's own cache: 7 days,
// stale fallback, throttled and deduped there), capped,
// then ONE indexed library lookup for the whole set
// (FilmCatalogService.libraryRows - exact title /
// show title, the rails' own read), matched by the one
// match rule. No catalog walk, no per-title search.
// Kids sees only picks that are in the library AND
// approved (the filter carries the restriction, and
// not-in-library cards are dropped for kids outright);
// adult follows the profile's setting, where the old
// path hard-coded adultVisible: true.

nonisolated struct YouMayAlsoLikeItemV2: Equatable, Sendable, Identifiable {
    var title: TmdbTitleV2
    /// The visible library row, when there is one.
    var libraryFilm: FilmRow?
    var id: String { "\(title.resolvedMediaKind)|\(title.id)" }
}

nonisolated enum YouMayAlsoLikeV2 {
    nonisolated static let limit = 18

    /// Pure half: TMDB order kept, the title itself and
    /// its own show dropped, no library row twice, kids
    /// in-library only.
    static func items(
        recommendations: [TmdbTitleV2], libraryRows: [FilmRow],
        excludingKey: String, excludingShowKey: String,
        isKids: Bool
    ) -> [YouMayAlsoLikeItemV2] {
        var out: [YouMayAlsoLikeItemV2] = []
        var seenFilms: Set<String> = []
        for title in recommendations {
            if out.count >= limit { break }
            guard !title.displayTitle.isEmpty else { continue }
            let film = TmdbLibraryMatchV2.match(for: title, among: libraryRows)
            if let film {
                if film.key == excludingKey { continue }
                if !excludingShowKey.isEmpty,
                   film.showKey == excludingShowKey { continue }
                if !seenFilms.insert(film.key).inserted { continue }
            } else if isKids {
                continue
            }
            out.append(YouMayAlsoLikeItemV2(title: title, libraryFilm: film))
        }
        return out
    }

    /// The whole read, shared by phone and TV so the two
    /// details cannot drift: cached recommendations,
    /// one indexed lookup, the pure rule above. Runs
    /// behind the local detail - callers load play,
    /// sources and episodes first and never block them
    /// on this.
    static func load(
        tmdb: TmdbServiceV2, catalog: FilmCatalogService,
        title: String, year: Int, kind: String,
        enabledSourceIds: Set<String>,
        hiddenCategories: [String: Set<String>] = [:],
        excludingKey: String = "", excludingShowKey: String = ""
    ) async -> [YouMayAlsoLikeItemV2] {
        let mediaKind = kind == "tv" ? "tv" : "movie"
        let recommendations = await tmdb.recommendations(
            title: title, year: year, mediaKind: mediaKind)
        guard !recommendations.isEmpty, !Task.isCancelled else { return [] }
        let restriction = KidsRestrictionV2.current()
        var filter = FilmLoadFilterV2(
            sourceIds: enabledSourceIds, mode: kind,
            localOnly: false, hideWebmOnly: false,
            hideUnplayable: false,
            adultVisible: !restriction.isKids
                && UserDefaults.standard.bool(
                    forKey: AppSettingsKey.adultVisible),
            hiddenCategories: hiddenCategories)
        filter.kidsRestriction = restriction
        let titles = recommendations.prefix(limit * 2).flatMap { title in
            [title.displayTitle, title.displayTitle.lowercased(),
             TmdbServiceV2.cleanTitle(title.displayTitle),
             TmdbServiceV2.cleanTitle(title.displayTitle).lowercased()]
        }
        let rows = await catalog.libraryRows(titled: titles, filter: filter)
        guard !Task.isCancelled else { return [] }
        return items(
            recommendations: Array(recommendations.prefix(limit * 2)),
            libraryRows: rows.rows,
            excludingKey: excludingKey,
            excludingShowKey: excludingShowKey,
            isKids: restriction.isKids)
    }
}
