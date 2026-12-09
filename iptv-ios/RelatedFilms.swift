// RelatedFilms.swift
//
// "You might also like" for the film detail — computed ONCE
// per presented film, off the main thread, over light
// values.
//
// What it replaces (Eric's Time Profiler export, Dec 8,
// af001587 build): FilmDetailView.body was the main
// thread's single biggest cost — 7,396ms inclusive in a 38s
// run — via relatedItems → relatedLibraryFilms →
// visibleLibraryFilms → the @Query libraryFilms. The detail
// held EVERY stored film as a live @Model on the main
// context (some 30,000 objects under observation), and
// every body evaluation re-filtered all of them: decoding
// each film's sources JSON just to test its slugs, and
// calling the string-matching mediaKind getter per film.
// The leaf profile was retain/release + Observation churn —
// thousands of @Model accesses per render pass.
//
// Now: the detail asks this store (a background actor, the
// established pattern) for two things, computed in one
// paged pass over light projections and returned as plain
// values — the related films under the SAME rule as
// before, and the library matches for a set of TMDB
// recommendation keys. The view caches the result in
// @State, keyed by the film + recommendations +
// enabled-source set, and body only renders the cache.
// The @Query over the whole library is gone from the
// detail entirely.

import Foundation
import SwiftData

#if os(iOS)

/// One library film as the related-films rule sees it — a
/// plain value, no model object.
struct RelatedFilmValue: Equatable, Sendable {
    var key: String
    var title: String
    var year: Int
    var group: String
    var posterURL: String
}

/// The presented film, as the rule's target.
struct RelatedTargetValue: Equatable, Sendable {
    var key: String
    var kind: String
    var group: String
    var year: Int
}

/// The pure rule, exactly the one FilmDetailView used to
/// run inside body: a candidate is related when it is not
/// the film itself, is the same kind (movies / TV), and
/// either shares the film's group or sits within a decade
/// of its year (both years known). Visibility (a source
/// from a switched-on playlist) is the store's job, below —
/// it needs the candidate's sources, which the rule's
/// inputs deliberately do not carry.
enum RelatedFilms {

    static func isRelated(_ candidate: RelatedFilmValue, kind: String, to target: RelatedTargetValue) -> Bool {
        guard candidate.key != target.key, kind == target.kind else { return false }
        if candidate.group == target.group { return true }
        if target.year > 0, candidate.year > 0, abs(candidate.year - target.year) <= 10 { return true }
        return false
    }
}

/// What one computation returns: the related films (rule
/// order = store order, as the old @Query filter produced),
/// the library films matching the requested TMDB keys (for
/// the "already in your library" merge), and the executor
/// probe.
struct RelatedFilmsResult {
    var related: [RelatedFilmValue] = []
    var matchesByKey: [String: RelatedFilmValue] = [:]
    var ranOnMainThread = false
}

actor RelatedFilmsStore {

    private let modelContext: ModelContext
    private static let pageSize = 5000

    init(container: ModelContainer) {
        modelContext = ModelContext(container)
    }

    /// One pass over the catalog's light projections:
    /// visibility from the stored sources string (the same
    /// hasSourceFromAnySlug check the catalog uses — no
    /// JSON decode), kind computed once per candidate here
    /// on the background context (the mediaKind getter's
    /// string matching runs once per detail presentation,
    /// not once per film per body evaluation on main).
    func compute(
        target: RelatedTargetValue,
        enabledSourceIds: Set<String>,
        tmdbKeys: Set<String>
    ) async -> RelatedFilmsResult {
        var result = RelatedFilmsResult(ranOnMainThread: Thread.isMainThread)
        var offset = 0
        while true {
            if Task.isCancelled { return result }
            var descriptor = FetchDescriptor<VodFilm>(
                sortBy: [SortDescriptor(\.key)])
            descriptor.propertiesToFetch = [\.key, \.title, \.year, \.group, \.posterURL, \.sourcesJSON, \.fileURL]
            descriptor.fetchLimit = Self.pageSize
            descriptor.fetchOffset = offset
            let rows = (try? modelContext.fetch(descriptor)) ?? []
            if rows.isEmpty { break }
            for row in rows {
                guard row.hasSourceFromAnySlug(enabledSourceIds) else { continue }
                let value = RelatedFilmValue(
                    key: row.key, title: row.title, year: row.year,
                    group: row.group, posterURL: row.posterURL)
                if tmdbKeys.contains(row.key) {
                    result.matchesByKey[row.key] = value
                }
                if RelatedFilms.isRelated(value, kind: row.mediaKind, to: target) {
                    result.related.append(value)
                }
            }
            offset += rows.count
            if rows.count < Self.pageSize { break }
        }
        return result
    }
}

/// One RelatedFilmsStore per container (the established
/// registry pattern).
enum RelatedFilmsStores {

    private static let lock = NSLock()
    private static var stores: [ObjectIdentifier: RelatedFilmsStore] = [:]

    static func store(for container: ModelContainer) -> RelatedFilmsStore {
        lock.lock()
        defer { lock.unlock() }
        let id = ObjectIdentifier(container)
        if let existing = stores[id] { return existing }
        let created = RelatedFilmsStore(container: container)
        stores[id] = created
        return created
    }
}

#endif // os(iOS)
