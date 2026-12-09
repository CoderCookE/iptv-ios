// SettingsCatalogCounts.swift
//
// The numbers Settings shows about the film catalog — titles
// per On Demand source, and which decades have enough titles
// for a rail — computed OFF the view, in one background pass.
//
// Why this file exists (Dec 8 trace, 35s, Settings open):
// SettingsView held `@Query private var films: [VodFilm]`
// over the WHOLE catalog and computed per-source counts in a
// body getter that JSON-decoded every film's `sources` —
// 29.8s of main-thread hangs in two body passes
// (SettingsView.body → unloadedEnabledSources →
// vodTitleCounts → VodFilm.sources → VodFilmSource.init
// (from:)). Same disease class as the FilmDetailView
// related-films freeze and the Guide scan: whole-catalog
// work on a view path.
//
// The pass here reads ONLY stored projection fields
// (VodFilm.sourceSlugs — the padded slug string the
// projection maintains at write time — and year), pages over
// them on the store's own background context, and returns
// plain values. The view caches the result in @State and
// refreshes it at load boundaries; body never touches a film.

import Foundation
import SwiftData

/// Plain-value result of one counts pass.
struct SettingsCatalogCounts: Equatable {
    /// Titles stored per source: key is a playlist slug or
    /// an Archive / API source id. A film merged from several
    /// sources counts once for EACH of them (the rule the
    /// Settings rows have always shown).
    var titleCounts: [String: Int] = [:]
    /// "1990s"-style labels, newest first — see
    /// `decadesPresent(yearCounts:)`.
    var decadesPresent: [String] = []
    /// Whether the pass that produced these values ran on
    /// the main thread. It must not; the tests pin this from
    /// a @MainActor caller, like the other stores' probes.
    var ranOnMainThread = false

    /// The decades rule, pure (the On Demand rail threshold):
    /// a decade with at least 4 stored titles, newest first.
    /// `yearCounts` is keyed by decade start year (1990 for
    /// the 1990s).
    static func decadesPresent(yearCounts: [Int: Int]) -> [String] {
        yearCounts.keys.sorted(by: >)
            .filter { yearCounts[$0, default: 0] >= 4 }
            .map { "\($0)s" }
    }
}

/// Computes SettingsCatalogCounts on its own background
/// ModelContext. An actor, so the pass is off the main
/// thread by construction, whatever the caller.
actor SettingsCatalogCountsStore {
    private let container: ModelContainer

    init(container: ModelContainer) {
        self.container = container
    }

    func load() -> SettingsCatalogCounts {
        let onMain = Thread.isMainThread
        let context = ModelContext(container)
        var titleCounts: [String: Int] = [:]
        var decadeCounts: [Int: Int] = [:]
        let pageSize = 5_000
        var offset = 0
        while !Task.isCancelled {
            var descriptor = FetchDescriptor<VodFilm>()
            descriptor.propertiesToFetch = [\.sourceSlugs, \.year]
            descriptor.fetchLimit = pageSize
            descriptor.fetchOffset = offset
            guard let rows = try? context.fetch(descriptor), !rows.isEmpty else { break }
            for row in rows {
                for slug in CatalogProjection.keys(in: row.sourceSlugs) {
                    titleCounts[slug, default: 0] += 1
                }
                if row.year > 0 {
                    decadeCounts[(row.year / 10) * 10, default: 0] += 1
                }
            }
            if rows.count < pageSize { break }
            offset += pageSize
        }
        return SettingsCatalogCounts(
            titleCounts: titleCounts,
            decadesPresent: SettingsCatalogCounts.decadesPresent(yearCounts: decadeCounts),
            ranOnMainThread: onMain)
    }
}
