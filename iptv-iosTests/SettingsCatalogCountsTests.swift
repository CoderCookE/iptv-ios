// SettingsCatalogCountsTests.swift
//
// Tests for the Settings catalog counts (see
// SettingsCatalogCounts.swift) and the stored projection
// they read (FilmProjection.sourceSlugs). The Dec 8
// Settings trace showed body getters decoding every film's
// sourcesJSON over a whole-catalog @Query — these tests pin
// the replacement's semantics against the old getter's:
// per-source counts with a merged film counted once per
// source, the decades rule, and the pass running off the
// main thread from a @MainActor caller.

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

struct SettingsCatalogCountsTests {

    private func makeContainer() throws -> ModelContainer {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        return try ModelContainer(for: VodFilm.self, configurations: config)
    }

    private func film(key: String, year: Int = 0, slugs: [String]) -> VodFilm {
        VodFilm(
            key: key, title: key, year: year, fileURL: "https://x/\(key).mp4",
            sources: slugs.map {
                VodFilmSource(url: "https://x/\(key)-\($0).mp4", format: "mp4", playlistSlug: $0)
            })
    }

    @Test func sourceSlugsProjectionIsPaddedDedupedAndSorted() {
        let padded = FilmProjection.sourceSlugs(sources: [
            VodFilmSource(url: "https://x/a.mp4", format: "mp4", playlistSlug: "zeta"),
            VodFilmSource(url: "https://x/b.mp4", format: "mp4", playlistSlug: "alpha"),
            VodFilmSource(url: "https://x/c.mp4", format: "mp4", playlistSlug: "zeta"),
            VodFilmSource(url: "https://x/d.mp4", format: "mp4", playlistSlug: ""),
        ])
        #expect(padded == ";alpha;zeta;")
        #expect(CatalogProjection.keys(in: padded) == ["alpha", "zeta"])
        #expect(FilmProjection.sourceSlugs(sources: []) == "")
    }

    @Test @MainActor func countsMatchTheOldGettersSemantics() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        // A film merged from two sources counts for each;
        // two films on one source count twice; a slugless
        // film counts nowhere.
        context.insert(film(key: "merged", year: 1994, slugs: ["alpha", "zeta"]))
        context.insert(film(key: "second", year: 1991, slugs: ["alpha"]))
        context.insert(film(key: "third", year: 1999, slugs: ["alpha"]))
        context.insert(film(key: "fourth", year: 1995, slugs: ["alpha"]))
        context.insert(film(key: "slugless", year: 2001, slugs: []))
        try context.save()

        let counts = await SettingsCatalogCountsStore(container: container).load()
        #expect(counts.titleCounts["alpha"] == 4)
        #expect(counts.titleCounts["zeta"] == 1)
        #expect(counts.titleCounts[""] == nil)
        // 1990s has 4 titles (rail threshold met); the 2000s
        // has 1 (no rail).
        #expect(counts.decadesPresent == ["1990s"])
        #expect(counts.ranOnMainThread == false)
    }

    @Test func decadesRuleNeedsFourTitlesAndSortsNewestFirst() {
        let labels = SettingsCatalogCounts.decadesPresent(yearCounts: [
            1980: 4, 1990: 3, 2000: 12, 1970: 4,
        ])
        #expect(labels == ["2000s", "1980s", "1970s"])
    }
}
