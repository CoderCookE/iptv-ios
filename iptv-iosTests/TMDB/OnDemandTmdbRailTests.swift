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

/// Hide titles with no playable source on the TMDB rails
/// (Dec 10, 2026), and the decoration-tolerant matching
/// it depends on. Titles invented.
@Suite(.serialized)
struct TmdbRailVisibilityTests {
    private let titles = [
        TmdbTitleV2(id: 1, title: "Owned One", releaseDate: "2024-01-01"),
        TmdbTitleV2(id: 2, title: "Not Owned", releaseDate: "2024-01-01"),
        TmdbTitleV2(id: 3, title: "Owned Two", releaseDate: "2024-01-01"),
    ]
    private func matched(_ title: TmdbTitleV2) -> Bool { title.id != 2 }

    @Test func onShowsOnlyPlayableMatchesAndCountsTheRest() {
        let v = TmdbRailVisibilityV2.decide(
            titles: titles, hideUnplayable: true, matchesLoaded: true,
            isPlayableMatch: matched)
        #expect(v.shown.map(\.id) == [1, 3])
        #expect(v.hiddenCount == 1)
        #expect(v.note == "2 of 3 in your library · 1 hidden")
    }

    @Test func offShowsEverythingWithTheCount() {
        let v = TmdbRailVisibilityV2.decide(
            titles: titles, hideUnplayable: false, matchesLoaded: true,
            isPlayableMatch: matched)
        #expect(v.shown.count == 3)
        #expect(v.hiddenCount == 0)
        #expect(v.note == "2 of 3 in your library")
    }

    @Test func emptiedRailSaysSo() {
        let v = TmdbRailVisibilityV2.decide(
            titles: titles, hideUnplayable: true, matchesLoaded: true,
            isPlayableMatch: { _ in false })
        #expect(v.shown.isEmpty)
        #expect(v.note?.contains("None of these 3") == true)
    }

    @Test func checkingIsNotNone() {
        let on = TmdbRailVisibilityV2.decide(
            titles: titles, hideUnplayable: true, matchesLoaded: false,
            isPlayableMatch: matched)
        #expect(on.shown.isEmpty)
        #expect(on.note == "Checking your library…")
        // Off never waits on matches to render.
        let off = TmdbRailVisibilityV2.decide(
            titles: titles, hideUnplayable: false, matchesLoaded: false,
            isPlayableMatch: matched)
        #expect(off.shown.count == 3)
    }

    @Test func featuredObeysTheSetting() {
        let reordered = [titles[1], titles[0], titles[2]]
        #expect(TmdbRailVisibilityV2.featured(
            trending: reordered, hideUnplayable: true, matchesLoaded: true,
            isPlayableMatch: matched)?.id == 1)
        #expect(TmdbRailVisibilityV2.featured(
            trending: reordered, hideUnplayable: false, matchesLoaded: true,
            isPlayableMatch: matched)?.id == 2)
        #expect(TmdbRailVisibilityV2.featured(
            trending: reordered, hideUnplayable: true, matchesLoaded: true,
            isPlayableMatch: { _ in false }) == nil)
    }

    @Test func decorationVariantsMatchButRealWordsSurvive() {
        #expect(TmdbLibraryMatchV2.normalized("EN - Dune: Part Two 4K")
            == TmdbLibraryMatchV2.normalized("Dune: Part Two"))
        #expect(TmdbLibraryMatchV2.normalized("US | Amélie [HD]")
            == TmdbLibraryMatchV2.normalized("Amelie"))
        // A bare first word is a title, not a tag.
        #expect(TmdbLibraryMatchV2.normalized("Us") == "us")
        #expect(TmdbLibraryMatchV2.normalized("It Follows") == "it follows")
        // Different titles stay different.
        #expect(TmdbLibraryMatchV2.normalized("Dune")
            != TmdbLibraryMatchV2.normalized("Dune Part Two"))
    }

    @Test func filterSignatureCarriesTheToggle() {
        var filter = FilmLoadFilterV2(
            sourceIds: ["a"], mode: "movies", localOnly: false,
            hideWebmOnly: false, hideUnplayable: true, adultVisible: false)
        let on = filter.signature
        filter.hideUnplayable = false
        #expect(filter.signature != on)
    }
}

/// Profile kinds (Dec 10, 2026): kids enforcement is one
/// rule every filter shares, and an added settings field
/// can never reset an older profile.
@Suite(.serialized)
struct ProfileKindTests {
    @Test func kidsNeverSeesAdult() {
        #expect(!ProfileKindV2.effectiveAdultVisible(setting: true, kindRaw: "kids"))
        #expect(!ProfileKindV2.effectiveAdultVisible(setting: false, kindRaw: "kids"))
        #expect(ProfileKindV2.effectiveAdultVisible(setting: true, kindRaw: "standard"))
        // An unknown kind from a future build is standard,
        // not a crash and not silently kids.
        #expect(ProfileKindV2.effectiveAdultVisible(setting: true, kindRaw: "future"))
    }

    @Test func olderProfileJSONKeepsItsSettings() throws {
        // A profile written before kindRaw and
        // hiddenCategories existed: its toggles survive,
        // the new fields default.
        let json = #"{"adultVisible":true,"hideUnplayable":false,"moviesOrTV":"tv"}"#
        let settings = try JSONDecoder().decode(
            ProfileSettings.self, from: Data(json.utf8))
        #expect(settings.adultVisible)
        #expect(!settings.hideUnplayable)
        #expect(settings.moviesOrTV == "tv")
        #expect(settings.kind == .standard)
        #expect(settings.hiddenCategories.isEmpty)
    }

    @Test func kidsKindRoundTripsAndForcesAdultOff() throws {
        var settings = ProfileSettings()
        settings.kind = .kids
        settings.adultVisible = true
        let data = try JSONEncoder().encode(settings)
        let back = try JSONDecoder().decode(ProfileSettings.self, from: data)
        #expect(back.kind == .kids)
        #expect(!ProfileKindV2.effectiveAdultVisible(
            setting: back.adultVisible, kindRaw: back.kindRaw))
    }
}

/// Approved-only kids enforcement (Dec 10, 2026): the
/// restriction the catalog filters capture, and the PIN
/// hash. No real PIN anywhere - the fixture digits are
/// invented and only ever hashed.
@Suite(.serialized)
struct KidsRestrictionTests {
    @Test func kidsSeesApprovedOnlyAndEmptyIsSafe() {
        let kids = KidsRestrictionV2(
            isKids: true, approvedFilmKeys: ["a"], approvedChannelKeys: ["c"])
        #expect(kids.allowsFilm("a"))
        #expect(!kids.allowsFilm("b"))
        #expect(kids.allowsChannel("c"))
        #expect(!kids.allowsChannel("d"))
        let empty = KidsRestrictionV2(isKids: true)
        #expect(!empty.allowsFilm("a"))
        #expect(!empty.allowsChannel("c"))
        #expect(KidsRestrictionV2().allowsFilm("anything"))
    }

    @Test func restrictionEntersFilterSignature() {
        var filter = FilmLoadFilterV2(
            sourceIds: ["s"], mode: "movies", localOnly: false,
            hideWebmOnly: false, hideUnplayable: true, adultVisible: false)
        filter.kidsRestriction = KidsRestrictionV2()
        let standard = filter.signature
        filter.kidsRestriction = KidsRestrictionV2(
            isKids: true, approvedFilmKeys: ["a"])
        #expect(filter.signature != standard)
        var guide = GuideFilterV2(slugs: ["s"])
        guide.kidsRestriction = KidsRestrictionV2(isKids: true)
        let key = GuideScanCacheKeyV2(
            filter: guide, refreshEpoch: 0, refreshCompleted: -1)
        guide.kidsRestriction = KidsRestrictionV2()
        #expect(key != GuideScanCacheKeyV2(
            filter: guide, refreshEpoch: 0, refreshCompleted: -1))
    }

    @Test func approvalsRoundTripInSettingsJSON() throws {
        var settings = ProfileSettings()
        settings.kind = .kids
        settings.approvedFilmKeys = ["f1", "f2"]
        settings.approvedChannelKeys = ["c1"]
        let back = try JSONDecoder().decode(
            ProfileSettings.self,
            from: JSONEncoder().encode(settings))
        #expect(back.approvedFilmKeys == ["f1", "f2"])
        #expect(back.approvedChannelKeys == ["c1"])
    }

    @Test func pinHashIsSaltedAndShapeChecked() {
        #expect(ParentPinV2.isValidShape("1234"))
        #expect(!ParentPinV2.isValidShape("123"))
        #expect(!ParentPinV2.isValidShape("12a4"))
        #expect(ParentPinV2.hash(pin: "1234", salt: "one")
            != ParentPinV2.hash(pin: "1234", salt: "two"))
        #expect(ParentPinV2.hash(pin: "1234", salt: "one")
            == ParentPinV2.hash(pin: "1234", salt: "one"))
    }
}
