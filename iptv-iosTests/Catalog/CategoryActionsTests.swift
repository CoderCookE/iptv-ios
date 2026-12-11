// CategoryActionsTests.swift
//
// Dec 11, 2026: hold a category to hide it or share it
// to a kids profile, and the invalidation that makes a
// clear in Settings reach the Guide. Written, not run -
// no Xcode here.

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

@Suite(.serialized)
@MainActor
struct CategoryActionsTests {

    @Test func adultAndKidsBlocksAreRulesNotUI() {
        #expect(CategoryActionsLogicV2.canShare(
            category: "Kids", activeIsKids: false, kidsCount: 1))
        #expect(!CategoryActionsLogicV2.canShare(
            category: "XXX Adult", activeIsKids: false, kidsCount: 2))
        #expect(!CategoryActionsLogicV2.canShare(
            category: "Kids", activeIsKids: true, kidsCount: 1))
        #expect(!CategoryActionsLogicV2.canShare(
            category: "Kids", activeIsKids: false, kidsCount: 0))
        #expect(CategoryActionsLogicV2.canHide(activeIsKids: false))
        #expect(!CategoryActionsLogicV2.canHide(activeIsKids: true))
    }

    @Test func hidingMergedCategoryWritesEverySlugInSettingsStore() {
        let stored = CategoryActionsLogicV2.hiddenStored(
            ["river": ["vod|Movies | Horror"]],
            category: "Sports", slugs: ["river", "pluto"])
        // The exact store and shape Settings toggles.
        #expect(HiddenCategoriesV2.isHidden(
            stored, slug: "river", kind: .live, name: "Sports"))
        #expect(HiddenCategoriesV2.isHidden(
            stored, slug: "pluto", kind: .live, name: "Sports"))
        #expect(HiddenCategoriesV2.isHidden(
            stored, slug: "river", kind: .vod, name: "Movies | Horror"))
        // No slug, no invented write.
        #expect(CategoryActionsLogicV2.hiddenStored(
            stored, category: "News", slugs: []) == stored)
        // Selection: hidden pick clears, any other stands.
        #expect(CategoryActionsLogicV2.selectionAfterHiding(
            hidden: "Sports", selected: "Sports") == nil)
        #expect(CategoryActionsLogicV2.selectionAfterHiding(
            hidden: "Sports", selected: "News") == "News")
    }

    /// The whole loop Eric named: scan says which slugs
    /// carry it, hide writes Settings' store, the Guide
    /// scan loses it, Settings' own unhide (the same
    /// HiddenCategoriesV2.setting flip its toggle makes)
    /// brings it back. Favorites exempt throughout.
    @Test func hideFromGuideUnhideInSettingsRoundTrip() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        func channel(_ key: String, _ slug: String, _ cats: String) {
            context.insert(ChannelV2(
                key: key, playlistSlug: slug, name: key,
                primaryStreamURL: "http://panel.example/live/\(key).ts",
                isPlayable: true, categoryKeys: cats,
                nameSearch: key.lowercased()))
        }
        channel("s1", "river", ";Sports;")
        channel("s2", "pluto", ";Sports;")
        channel("n1", "river", ";News;")
        let profile = ViewingProfileV2(id: "p1", name: "Eric")
        context.insert(profile)
        try context.save()

        let service = GuideCatalogService(container: container)
        var filter = GuideFilterV2(slugs: ["river", "pluto"])
        filter.kidsRestriction = KidsRestrictionV2()
        let before = await service.scan(filter)
        #expect(before.categorySlugs["Sports"] == ["pluto", "river"])

        #expect(GuideCategoryActionsV2.hide(
            category: "Sports",
            slugs: before.categorySlugs["Sports"] ?? [],
            profile: profile, context: context))
        // Settings reads the same row and sees it off.
        let read = try #require(try ModelContext(container).fetch(
            FetchDescriptor<ViewingProfileV2>()).first)
        #expect(HiddenCategoriesV2.isHidden(
            read.settings.hiddenCategories,
            slug: "pluto", kind: .live, name: "Sports"))

        filter.hiddenCategories = HiddenCategoriesV2.names(
            read.settings.hiddenCategories, kind: .live)
        let hidden = await service.scan(filter, refreshEpoch: 1)
        #expect(hidden.keys == ["n1"])
        #expect(hidden.categoryCounts["Sports"] == nil)

        // Settings unhides one playlist's copy; that copy
        // returns to the Guide, the other stays hidden.
        var settings = read.settings
        settings.hiddenCategories = HiddenCategoriesV2.setting(
            settings.hiddenCategories, slug: "river",
            kind: .live, name: "Sports", hidden: false)
        read.settings = settings
        try context.save()
        filter.hiddenCategories = HiddenCategoriesV2.names(
            settings.hiddenCategories, kind: .live)
        let back = await service.scan(filter, refreshEpoch: 2)
        #expect(Set(back.keys) == ["n1", "s1"])
        #expect(back.categoryCounts["Sports"] == 1)
    }

    /// Share: exact new count, adult refused in the logic,
    /// a channel also in an adult category never rides
    /// along, approvals individual in the kid's own list.
    @Test func shareSnapshotCountsAndAdultBlock() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        let playlist = PlaylistV2(
            slug: "river", name: "River",
            url: "https://example.com/river.m3u", kind: .live)
        context.insert(playlist)
        func channel(_ key: String, _ cats: String) {
            context.insert(ChannelV2(
                key: key, playlistSlug: "river", name: key,
                primaryStreamURL: "http://panel.example/live/\(key).ts",
                isPlayable: true, categoryKeys: cats,
                nameSearch: key.lowercased()))
        }
        channel("k1", ";Kids;")
        channel("k2", ";Kids;")
        channel("x1", ";Kids;XXX Adult;")
        var kidSettings = ProfileSettings()
        kidSettings.kind = .kids
        kidSettings.approvedChannelKeys = ["k1"]
        let kid = ViewingProfileV2(id: "kid1", name: "Aubrey")
        context.insert(kid)
        kid.settings = kidSettings
        try context.save()

        let outcome = await GuideCategoryActionsV2.prepareShare(
            category: "Kids", kids: [kid], playlists: [playlist],
            container: container)
        guard case .pending(let pending) = outcome else {
            Issue.record("expected a pending share")
            return
        }
        #expect(pending.entries.count == 1)
        #expect(pending.entries[0].keys == ["k2"])
        _ = GuideCategoryActionsV2.applyShare(
            pending, profiles: [kid], context: context)
        #expect(Set(kid.settings.approvedChannelKeys) == ["k1", "k2"])

        let adult = await GuideCategoryActionsV2.prepareShare(
            category: "XXX Adult", kids: [kid], playlists: [playlist],
            container: container)
        guard case .refused = adult else {
            Issue.record("adult category must be refused")
            return
        }
    }

    /// A clear made anywhere is what the Guide re-reads:
    /// fresh inputs after WatchHistoryV2.clearChannels
    /// hold no recents, this profile only, and the epoch
    /// moved so the rebuild key cannot stand still.
    @Test func clearRecentsFreshInputsAndEpoch() throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        // Named, not the active id in shared
        // UserDefaults a parallel suite may move
        // mid-test (Dec 11, 2026 CI race).
        let mine = "p1"
        context.insert(RecentlyWatchedV2(
            key: "c1", name: "One", profileId: mine))
        let other = RecentlyWatchedV2(
            key: "c2", name: "Two", profileId: mine + "-someone-else")
        context.insert(other)
        try context.save()
        #expect(GuideUserInputsV2.read(
            context: context, profileId: mine).recentsStored)

        let epochBefore = CatalogInvalidationV2.shared.epoch
        WatchHistoryV2.clearChannels(context: context, profileId: mine)
        #expect(CatalogInvalidationV2.shared.epoch > epochBefore)
        let fresh = GuideUserInputsV2.read(context: context, profileId: mine)
        #expect(!fresh.recentsStored)
        #expect(fresh.recentsKeys.isEmpty)
        // The other profile's history is untouched.
        let left = try context.fetch(FetchDescriptor<RecentlyWatchedV2>())
        #expect(left.count == 1)
        #expect(left[0].profileId == mine + "-someone-else")
    }
}
