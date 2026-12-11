// ShowDetailTests.swift
//
// Dec 11, 2026 (Eric, phone): a TV card showed only the
// regular Play button, "you may also like" was gone, and
// the separate library card made no sense. The pure and
// service halves of the one-detail fix. Written, not
// run - no Xcode here.

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

@Suite(.serialized)
struct ShowDetailTests {

    @Test func detailGateDoesNotWaitForTheWholePass() {
        let defaults = UserDefaults(suiteName: "showDetailTests")!
        defaults.removePersistentDomain(forName: "showDetailTests")
        // Stamped row, pass not ready: detail still opens
        // as the show (browse is the one that waits).
        #expect(SeriesGroupingStateV2.opensAsShow(
            isEpisode: true, defaults: defaults))
        #expect(!SeriesGroupingStateV2.isReady(defaults: defaults))
        #expect(!SeriesGroupingStateV2.opensAsShow(
            isEpisode: false, defaults: defaults))
        // The off switch still wins.
        SeriesGroupingStateV2.setEnabled(false, defaults: defaults)
        #expect(!SeriesGroupingStateV2.opensAsShow(
            isEpisode: true, defaults: defaults))
        #expect(SeriesGroupingLogicV2.seasonLabel(0) == "Specials")
        #expect(SeriesGroupingLogicV2.seasonLabel(2) == "Season 2")
    }

    @Test func episodesRespectHiddenCategoriesAndCountUngrouped() async throws {
        UserDefaults.standard.removeObject(
            forKey: AppSettingsKey.activeProfileKind)
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        func add(_ key: String, _ title: String, group: String,
                 show: Bool, season: Int = 1, episode: Int = 1) {
            let film = FilmV2(
                key: key, title: title, year: 2020, group: group,
                kind: "tv", nameSearch: title.lowercased(),
                isPlayable: true, primaryURL: "https://x.test/a.mp4",
                primaryFormat: "mp4")
            if show {
                film.showKey = "show|great show|2020"
                film.showTitle = "Great Show"
                film.season = season
                film.episode = episode
            }
            context.insert(film)
            context.insert(FilmSourceV2(
                filmKey: key, url: "https://x.test/\(key).mp4",
                format: "mp4", sourceSlug: "panel", rank: 0,
                engineRaw: "avPlayer"))
        }
        add("a", "Great Show S00 E01", group: "Drama", show: true,
            season: 0, episode: 1)
        add("b", "Great Show S01 E01", group: "Drama", show: true)
        add("c", "Great Show S01 E02", group: "Hidden", show: true,
            season: 1, episode: 2)
        add("d", "Loose Special", group: "Drama", show: false)
        try context.save()
        let service = SeriesGroupingService(container: container)
        let all = await service.episodes(
            showKey: "show|great show|2020", enabledSourceIds: ["panel"])
        #expect(all.rows.map(\.key) == ["a", "b", "c"])
        #expect(!all.truncated)
        let filtered = await service.episodes(
            showKey: "show|great show|2020", enabledSourceIds: ["panel"],
            hiddenCategories: ["panel": ["Hidden"]])
        #expect(filtered.rows.map(\.key) == ["a", "b"])
        #expect(await service.ungroupedTVCount() == 1)
    }

    @Test func youMayAlsoLikeOrderKidsAndSelf() throws {
        func tmdb(_ id: Int, _ name: String) -> TmdbTitleV2 {
            var title = TmdbTitleV2(id: id)
            title.mediaType = "tv"
            title.name = name
            title.firstAirDate = "2020-01-01"
            return title
        }
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        let owned = FilmV2(
            key: "owned", title: "Other Show S01 E01", year: 2020,
            group: "Drama", kind: "tv",
            nameSearch: "other show s01 e01", isPlayable: true,
            primaryURL: "https://x.test/a.mp4", primaryFormat: "mp4")
        owned.showKey = "show|other show|2020"
        owned.showTitle = "Other Show"
        context.insert(owned)
        let row = FilmRow(owned)
        let picks = [tmdb(1, "Other Show"), tmdb(2, "Not Owned")]
        let adult = YouMayAlsoLikeV2.items(
            recommendations: picks, libraryRows: [row],
            excludingKey: "mine", excludingShowKey: "show|great show|2020",
            isKids: false)
        #expect(adult.count == 2)
        #expect(adult[0].libraryFilm?.key == "owned")
        #expect(adult[1].libraryFilm == nil)
        // Kids: approved in-library only, never a TMDB-only card.
        #expect(YouMayAlsoLikeV2.items(
            recommendations: picks, libraryRows: [row],
            excludingKey: "mine", excludingShowKey: "",
            isKids: true).count == 1)
        // A show never recommends itself.
        #expect(YouMayAlsoLikeV2.items(
            recommendations: picks, libraryRows: [row],
            excludingKey: "mine",
            excludingShowKey: "show|other show|2020",
            isKids: false).map(\.title.id) == [2])
    }
}
