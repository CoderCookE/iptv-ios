// OnDemandTmdbRailTests.swift
//
// Milestone 9 (M9d) of the rebuild (docs/REBUILD.md
// B.7): the TMDB rail derivations over held values —
//
//   - For you scores library films by genre overlap
//     with what's trending (the warm's resolved genres
//     first, the row's stored genres as the fallback),
//     best first, and is empty without trending
//     genres;
//   - Highest rated ranks by cached rating only —
//     unrated films never appear;
//   - the TMDB ↔ library match is cleaned-title +
//     year (either side unknown is lenient) + kind.

import Foundation
import Testing
@testable import iptv_ios

@Suite(.serialized)
struct OnDemandTmdbRailTests {

    private func film(
        key: String, title: String, year: Int = 2020,
        kind: String = "movies", genres: String = ""
    ) -> FilmRow {
        FilmRow(FilmV2(
            key: key, title: title, year: year, group: "", durationSec: 0,
            posterURL: "", kind: kind, genreKeys: genres,
            nameSearch: title.lowercased(),
            isPlayable: true, isWebmOnly: false, primaryURL: "",
            primaryFormat: "", fetchedAt: Date(timeIntervalSince1970: 0)))
    }

    @Test func suggestionsScoreByTrendingGenreOverlap() {
        let rows = [
            film(key: "a", title: "Alpha", genres: ";Action;"),
            film(key: "b", title: "Beta", genres: ";Action;Drama;"),
            film(key: "c", title: "Gamma", genres: ";Comedy;"),
            film(key: "d", title: "Delta"),
        ]
        // Delta has no stored genres; the warm resolved
        // Drama for it — the warm's word wins.
        let scored = OnDemandRailBuilderV2.suggestions(
            rows: rows,
            genresByFilmKey: ["d": ["Drama"]],
            trendingGenreNames: ["Action", "Drama"])
        #expect(scored.map(\.key) == ["b", "a", "d"])

        // No trending genres: no rail, whatever the
        // library holds.
        let none = OnDemandRailBuilderV2.suggestions(
            rows: rows, genresByFilmKey: [:], trendingGenreNames: [])
        #expect(none.isEmpty)
    }

    @Test func highestRatedRanksCachedRatingsOnly() {
        let rows = [
            film(key: "a", title: "Alpha"),
            film(key: "b", title: "Beta"),
            film(key: "c", title: "Gamma"),
            film(key: "d", title: "Delta"),
        ]
        let rated = OnDemandRailBuilderV2.highestRated(
            rows: rows, ratings: ["b": 7.1, "a": 9.0, "c": 0.0])
        // Gamma's 0.0 is "no vote", Delta has no entry:
        // neither appears.
        #expect(rated.map(\.key) == ["a", "b"])
    }

    @Test func libraryMatchCleansTitlesAndChecksKindAndYear() {
        let rows = [
            film(key: "a", title: "Dune (2021)", year: 2021),
            film(key: "b", title: "Dune", year: 1984),
            film(key: "c", title: "Some Show", year: 0, kind: "tv"),
        ]
        let dune = TmdbTitleV2(id: 1, title: "Dune", releaseDate: "2021-10-22")
        // The stored title's year suffix cleans away;
        // the 1984 row's year rules it out.
        #expect(TmdbLibraryMatchV2.match(for: dune, among: rows)?.key == "a")

        // A TV title never matches a movie row, and a
        // year-0 library row is lenient.
        let show = TmdbTitleV2(id: 2, mediaType: "tv", name: "Some Show", firstAirDate: "2022-01-01")
        #expect(TmdbLibraryMatchV2.match(for: show, among: rows)?.key == "c")
        let wrongKind = TmdbTitleV2(id: 3, title: "Some Show", releaseDate: "2022-01-01")
        #expect(TmdbLibraryMatchV2.match(for: wrongKind, among: rows) == nil)

        let absent = TmdbTitleV2(id: 4, title: "Not Here", releaseDate: "2020-01-01")
        #expect(TmdbLibraryMatchV2.match(for: absent, among: rows) == nil)
    }

    @Test func libraryIndexMatchesTheSameRule() {
        let rows = [
            film(key: "a", title: "Dune (2021)", year: 2021),
            film(key: "b", title: "Dune", year: 1984),
            film(key: "c", title: "Some Show", year: 0, kind: "tv"),
        ]
        let index = TmdbLibraryMatchV2.index(rows: rows)
        let dune = TmdbTitleV2(id: 1, title: "Dune", releaseDate: "2021-10-22")
        #expect(TmdbLibraryMatchV2.match(for: dune, in: index)?.key == "a")
        let show = TmdbTitleV2(id: 2, mediaType: "tv", name: "Some Show", firstAirDate: "2022-01-01")
        #expect(TmdbLibraryMatchV2.match(for: show, in: index)?.key == "c")
        let absent = TmdbTitleV2(id: 4, title: "Not Here", releaseDate: "2020-01-01")
        #expect(TmdbLibraryMatchV2.match(for: absent, in: index) == nil)
    }
}
