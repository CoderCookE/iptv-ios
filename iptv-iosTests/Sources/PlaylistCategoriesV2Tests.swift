// PlaylistCategoriesV2Tests.swift
//
// Dec 10, 2026 category show/hide: hidden categories
// excluded from Guide, On Demand and search, favourites
// exempt, a merged film surviving through its other
// source, counts correct, and the hidden set surviving
// a cold launch (a fresh read of the profile row) and
// a settings round-trip (the synced payload's shape).
// Written, not run - no Xcode here.

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

@Suite(.serialized)
@MainActor
struct PlaylistCategoriesV2Tests {

    private func store() throws -> ModelContainer {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        func channel(_ key: String, _ name: String, _ cats: String) {
            context.insert(ChannelV2(
                key: key, playlistSlug: "river", name: name,
                primaryStreamURL: "http://panel.example/live/\(key).ts",
                isPlayable: true, categoryKeys: cats,
                nameSearch: name.lowercased()))
        }
        channel("n1", "News One", ";News;")
        channel("s1", "Sports One", ";Sports;")
        channel("s2", "Sports Two", ";Sports;")
        func film(_ key: String, _ title: String, _ group: String, slugs: [String]) {
            context.insert(FilmV2(
                key: key, title: title, year: 2024, group: group,
                kind: "movies", nameSearch: title.lowercased(),
                isPlayable: true, primaryURL: "https://x.example/\(key).mp4",
                primaryFormat: "mp4"))
            for slug in slugs {
                context.insert(FilmSourceV2(
                    filmKey: key, url: "https://x.example/\(slug)/\(key).mp4",
                    format: "mp4", sourceSlug: slug, rank: 0,
                    engineRaw: "avPlayer"))
            }
        }
        film("a", "Action Film", "Movies | Action", slugs: ["river"])
        film("d", "Drama Film", "Movies | Drama", slugs: ["river"])
        film("m", "Merged Film", "Movies | Action", slugs: ["river", "archive"])
        try context.save()
        return container
    }

    @Test func hiddenLiveCategoryLeavesGuideAndSearchButNotFavourites() async throws {
        let container = try store()
        let service = GuideCatalogService(container: container)
        var filter = GuideFilterV2(
            slugs: ["river"], favoriteKeys: ["s2"],
            hiddenCategories: ["river": ["Sports"]])
        let scan = await service.scan(filter)
        // Sports One gone, favourite Sports Two stays,
        // and the drawer counts do not list Sports for
        // the hidden channel.
        #expect(Set(scan.keys) == ["n1", "s2"])
        filter.searchQuery = "sports"
        let searched = await service.scan(filter, refreshEpoch: 1)
        #expect(searched.keys == ["s2"])
    }

    @Test func hiddenVodCategoryLeavesGridRailsAndSearch() async throws {
        let container = try store()
        let service = FilmCatalogService(container: container)
        let filter = FilmLoadFilterV2(
            sourceIds: ["river", "archive"], mode: "movies",
            localOnly: false, hideWebmOnly: false,
            hideUnplayable: true, adultVisible: false,
            hiddenCategories: ["river": ["Movies | Action"]])
        let slice = await service.page(filter: filter, offset: 0, limit: 100)
        // Action Film gone; Merged Film survives through
        // Archive, which hides nothing.
        #expect(Set(slice.keys) == ["d", "m"])
        let scan = await service.railScan(filter: filter)
        #expect(scan.totalCount == 2)
        // Search reads title, year and GROUP together
        // (the Dec 11 search rebuild), so "action" is not
        // an empty answer here: Merged Film's group is
        // Movies | Action and the film is legitimately
        // visible through Archive, which hides nothing -
        // the grid above just kept it. What the hidden
        // category must guarantee is that Action Film,
        // whose only source hides the category, is not
        // in the answer, by group or by title.
        let found = await service.search(filter: filter, query: "action")
        #expect(found.keys == ["m"])
        // The signature moves with the hidden set, so no
        // cache can repaint the old catalog.
        var shown = filter
        shown.hiddenCategories = [:]
        #expect(shown.signature != filter.signature)
    }

    @Test func countsArePerSideAndDistinct() async throws {
        let container = try store()
        let categories = await PlaylistCategoryServiceV2(container: container)
            .categories(slug: "river", includeLive: true, includeVod: true, stamp: 1)
        #expect(categories.first { $0.kind == .live && $0.name == "Sports" }?.count == 2)
        #expect(categories.first { $0.kind == .live && $0.name == "News" }?.count == 1)
        #expect(categories.first { $0.kind == .vod && $0.name == "Movies | Action" }?.count == 2)
        #expect(categories.first { $0.kind == .vod && $0.name == "Movies | Drama" }?.count == 1)
    }

    @Test func hiddenSetSurvivesColdLaunchAndSyncShape() throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        let profile = ViewingProfileV2(id: "p1", name: "Kids")
        context.insert(profile)
        var settings = profile.settings
        settings.hiddenCategories = HiddenCategoriesV2.setting(
            [:], slug: "river", kind: .live, name: "Adult", hidden: true)
        settings.hiddenCategories = HiddenCategoriesV2.setting(
            settings.hiddenCategories, slug: "river",
            kind: .vod, name: "Movies | Horror", hidden: true)
        profile.settings = settings
        try context.save()

        // Cold launch: a fresh context reads the row.
        let fresh = ModelContext(container)
        let read = try #require(try fresh.fetch(
            FetchDescriptor<ViewingProfileV2>()).first)
        #expect(HiddenCategoriesV2.isHidden(
            read.settings.hiddenCategories, slug: "river",
            kind: .live, name: "Adult"))
        // Live and VOD names never collide.
        #expect(!HiddenCategoriesV2.isHidden(
            read.settings.hiddenCategories, slug: "river",
            kind: .vod, name: "Adult"))
        #expect(HiddenCategoriesV2.names(
            read.settings.hiddenCategories, kind: .vod)
            == ["river": ["Movies | Horror"]])

        // The synced shape is the settings JSON itself:
        // encode/decode round-trips, and a snapshot
        // (profile switch) preserves it.
        let data = try JSONEncoder().encode(read.settings)
        let decoded = try JSONDecoder().decode(ProfileSettings.self, from: data)
        #expect(decoded.hiddenCategories == read.settings.hiddenCategories)
        let snapshot = ProfileStoreV2.snapshotCurrentSettings(preserving: read)
        #expect(snapshot.hiddenCategories == read.settings.hiddenCategories)

        // Showing the last hidden category drops the slug:
        // hidden only, compact.
        var stored = HiddenCategoriesV2.setting(
            read.settings.hiddenCategories, slug: "river",
            kind: .live, name: "Adult", hidden: false)
        stored = HiddenCategoriesV2.setting(
            stored, slug: "river", kind: .vod,
            name: "Movies | Horror", hidden: false)
        #expect(stored.isEmpty)
    }
}
