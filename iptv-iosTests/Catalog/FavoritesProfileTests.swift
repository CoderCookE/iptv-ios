// FavoritesProfileTests.swift
//
// Per-profile favorites (Eric, Dec 10, 2026 23:45 EST;
// landed Dec 11). Written, not run - no Xcode on the
// build machine.

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

@Suite(.serialized)
@MainActor
struct FavoritesProfileTests {

    private func profile(
        _ id: String, kind: ProfileKindV2 = .standard, at: Double
    ) -> ViewingProfileV2 {
        let row = ViewingProfileV2(
            id: id, name: id, createdAt: Date(timeIntervalSince1970: at))
        var settings = ProfileSettings()
        settings.kind = kind
        row.settings = settings
        return row
    }

    @Test func compositeKeysSurviveChannelKeysWithSeparators() {
        let key = FavoriteProfileV2.key(
            profileId: "p1", channelKey: "user-x|ESPN|HD")
        #expect(FavoriteProfileV2.profileId(ofFavoriteKey: key) == "p1")
        #expect(FavoriteProfileV2.channelKey(ofFavoriteKey: key) == "user-x|ESPN|HD")
        // Legacy bare ids read as unassigned, channel whole.
        #expect(FavoriteProfileV2.profileId(ofFavoriteKey: "user-x|ESPN") == "")
        #expect(FavoriteProfileV2.channelKey(ofFavoriteKey: "user-x|ESPN") == "user-x|ESPN")
        #expect(FavoriteProfileV2.key(profileId: "p1", channelKey: "c")
            != FavoriteProfileV2.key(profileId: "p2", channelKey: "c"))
        // Same count, different stars, different signature:
        // the count-only cache key bug this replaced.
        #expect(FavoriteProfileV2.signature(["a", "b"])
            != FavoriteProfileV2.signature(["a", "c"]))
    }

    @Test func migrationCopiesToStandardNeverKidsAndIsIdempotent() throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        context.insert(profile("eric", at: 1))
        context.insert(profile("meghan", at: 2))
        context.insert(profile("kid", kind: .kids, at: 3))
        // Legacy shared rows: bare key, no profile.
        context.insert(FavoriteV2(
            key: "s|news", name: "News", profileId: ""))
        context.insert(FavoriteV2(
            key: "s|sport", name: "Sport", profileId: ""))
        // A star Eric already made for himself wins over
        // the copy.
        context.insert(FavoriteV2(
            key: "s|news", name: "My News", profileId: "eric"))
        try context.save()

        FavoritesProfileV2.migrateSharedFavorites(context: context)
        var rows = try context.fetch(FetchDescriptor<FavoriteV2>())
        #expect(rows.allSatisfy { !$0.profileId.isEmpty })
        #expect(Set(rows.filter { $0.profileId == "eric" }.map(\.contentKey))
            == ["s|news", "s|sport"])
        #expect(Set(rows.filter { $0.profileId == "meghan" }.map(\.contentKey))
            == ["s|news", "s|sport"])
        #expect(rows.filter { $0.profileId == "kid" }.isEmpty)
        #expect(rows.first {
            $0.profileId == "eric" && $0.contentKey == "s|news"
        }?.name == "My News")
        // Idempotent: a second launch changes nothing.
        let count = rows.count
        FavoritesProfileV2.migrateSharedFavorites(context: context)
        rows = try context.fetch(FetchDescriptor<FavoriteV2>())
        #expect(rows.count == count)
    }

    @Test func oneProfilesUnstarAndDeletionLeaveTheOthers() throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        context.insert(FavoriteV2(key: "s|a", name: "A", profileId: "p1"))
        context.insert(FavoriteV2(key: "s|a", name: "A", profileId: "p2"))
        context.insert(FavoriteV2(key: "s|b", name: "B", profileId: "p2"))
        try context.save()
        FavoritesProfileV2.deleteFavorites(profileId: "p1", context: context)
        try context.save()
        let rows = try context.fetch(FetchDescriptor<FavoriteV2>())
        #expect(Set(rows.map(\.contentKey)) == ["s|a", "s|b"])
        #expect(rows.allSatisfy { $0.profileId == "p2" })
    }

    @Test func syncTombstoneIsPerProfileAndCapsDoNotEvict() {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        func day(_ n: Double) -> Date { t0.addingTimeInterval(n * 86_400) }
        func star(_ profile: String, _ channel: String, _ at: Date) -> SyncedFavoriteV2 {
            let id = FavoriteProfileV2.key(profileId: profile, channelKey: channel)
            return SyncedFavoriteV2(
                syncId: id, updatedAt: at, name: channel, tvgId: "", createdAt: at)
        }
        var cloud = SetupSyncDocumentV2()
        for item in [star("p1", "s|a", day(1)), star("p2", "s|a", day(1))] {
            cloud.favorites[item.syncId] = item
        }
        // p1 un-stars: only p1's copy tombstones.
        var local = SetupSyncDocumentV2()
        local.tombstones["favorite|\(FavoriteProfileV2.key(profileId: "p1", channelKey: "s|a"))"] = day(5)
        let merged = SetupSyncLogicV2.merged(local: local, cloud: cloud, now: day(6))
        #expect(merged.favorites.count == 1)
        #expect(merged.favorites.values.first.map {
            FavoriteProfileV2.profileId(ofFavoriteKey: $0.syncId)
        } == "p2")
        // Re-starring later wins back.
        var back = SetupSyncDocumentV2()
        let again = star("p1", "s|a", day(9))
        back.favorites[again.syncId] = again
        #expect(SetupSyncLogicV2.merged(local: back, cloud: merged, now: day(10))
            .favorites.count == 2)
        // One heavy starrer past the per-profile cap never
        // evicts a light one's list.
        var heavy = SetupSyncDocumentV2()
        for i in 0..<300 {
            let item = star("p1", "s|\(i)", day(Double(i)))
            heavy.favorites[item.syncId] = item
        }
        let light = star("p2", "s|keep", day(0))
        heavy.favorites[light.syncId] = light
        let capped = SetupSyncLogicV2.merged(
            local: heavy, cloud: SetupSyncDocumentV2(), now: day(301))
        #expect(capped.favorites[light.syncId] != nil)
        #expect(capped.favorites.count
            == SetupSyncLogicV2.favoriteCapPerProfile + 1)
    }

    @Test func epgTiersCurrentStarsFirstEveryoneElsesStillWanted() {
        var current = EpgProfileWantV2(
            isKids: false, playlistEnabled: true, adultVisible: false,
            hiddenLiveCategories: ["Sports"], approvedChannelKeys: [])
        current.isCurrent = true
        current.favoriteChannelKeys = ["p|mine"]
        var other = EpgProfileWantV2(
            isKids: false, playlistEnabled: true, adultVisible: false,
            hiddenLiveCategories: [], approvedChannelKeys: [])
        other.favoriteChannelKeys = ["p|theirs"]
        let kids = EpgProfileWantV2(
            isKids: true, playlistEnabled: true, adultVisible: false,
            hiddenLiveCategories: [], approvedChannelKeys: ["p|kid"])
        let all = [current, other, kids]
        let stars: Set<String> = ["p|mine", "p|theirs"]
        func tier(_ key: String, _ cats: [String]) -> Int? {
            EpgWantedLogicV2.tier(
                channelKey: key, categories: cats, profiles: all,
                favoriteKeys: stars)
        }
        // My star in my hidden category leads; their star
        // in my hidden category is tier three, not dropped
        // and not tier one; kids approval beside it.
        #expect(tier("p|mine", ["Sports"]) == 1)
        #expect(tier("p|plain", ["News"]) == 2)
        #expect(tier("p|theirs", ["Sports"]) == 3)
        #expect(tier("p|kid", ["Sports"]) == 3)
        #expect(tier("p|rest", ["Sports"]) == 4)
    }

    @Test func loadOrderingCurrentStarsFirstNothingDropped() {
        let items = ["theirs-fav", "mine", "rest", "mine-fav", "mine-theirs"]
        let out = LoadOrderingV2.ordered(
            items, isCurrentProfiles: { $0.hasPrefix("mine") },
            favoriteSlugs: ["theirs-fav", "mine-fav", "mine-theirs"],
            slug: { $0 }, currentFavoriteSlugs: ["mine-fav"])
        #expect(out.first == "mine-fav")
        #expect(out.last == "rest")
        #expect(Set(out) == Set(items))
        // A current source only someone else starred does
        // not jump ahead of the current profile's own.
        #expect(out.firstIndex(of: "mine-theirs")! > 0)
    }
}

@Suite struct GuideLandingTests {
    @Test func favoritesWhenThereAreAnyDefaultWhenThereAreNone() {
        #expect(GuideLandingV2.favoritesOnly(hasFavorites: true))
        #expect(!GuideLandingV2.favoritesOnly(hasFavorites: false))
    }
}

@Suite struct ImportedStallTests {
    @Test func aMinuteWithoutProgressWhileTryingIsAStall() {
        #expect(ImportedStallV2.isStalled(
            position: 120, lastPosition: 120.2,
            secondsSinceProgress: 61, intendedPlaying: true))
        #expect(!ImportedStallV2.isStalled(
            position: 120, lastPosition: 120.2,
            secondsSinceProgress: 61, intendedPlaying: false))
        #expect(!ImportedStallV2.isStalled(
            position: 180, lastPosition: 120,
            secondsSinceProgress: 61, intendedPlaying: true))
        #expect(!ImportedStallV2.isStalled(
            position: 120, lastPosition: 120,
            secondsSinceProgress: 30, intendedPlaying: true))
    }

    @Test func importedRowsJoinContinueWatchingOnlyWhenAsked() {
        #expect(TVContinueWatchingLogic.isImported("yt|abc"))
        #expect(TVContinueWatchingLogic.isImported("vimeo|1"))
        #expect(!TVContinueWatchingLogic.isImported("src|film"))
    }
}

@Suite struct RecentRemovalTests {
    @Test func focusLandsOnTheNeighbour() {
        #expect(RecentlyViewedV2.focusAfterRemoval(
            keys: ["a", "b", "c"], removing: "b") == "c")
        #expect(RecentlyViewedV2.focusAfterRemoval(
            keys: ["a", "b", "c"], removing: "c") == "b")
        #expect(RecentlyViewedV2.focusAfterRemoval(
            keys: ["a"], removing: "a") == nil)
    }
}
