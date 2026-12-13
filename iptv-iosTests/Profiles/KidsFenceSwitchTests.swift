// KidsFenceSwitchTests.swift
//
// Dec 11, 2026, Eric (real device): "the kids profiles
// are totally messed up, if you switch to a kids profile
// from a parent account they show all of the parents
// content, the on-demand shows everything and doesn't
// filter it just down to approved."
//
// The data was never wrong: Paige's parent menu read
// "0 Channels, 2 titles approved" while her On Demand
// showed everything. The fence lived in a defaults
// snapshot (KidsRestrictionV2.current()) captured as a
// filter DEFAULT, and On Demand - unlike both Guides -
// never observed CatalogInvalidationV2, the signal a
// profile switch bumps. Its catalog key could stay at
// the parent's value and its held rows kept serving.
//
// Pinned here:
//   - the restriction derives from the profile ROW
//     (KidsRestrictionV2.from / .active), not mirrors;
//   - after switchProfile parent -> kid IN ONE SESSION,
//     the active restriction is the kid's, and a film
//     catalog page under a filter built from it returns
//     exactly the cold-launch kid set (approved only);
//   - the two filters' signatures differ, so no cache
//     built under the parent can serve the kid;
//   - the Guide hold menu offers NO kids items when the
//     active ROW is a kid, even if the caller's mirror
//     flag is stale (menuKids);
//   - settled-empty rails do not render, loading rails
//     do (RailVisibilityV2), and TV's shown() drops
//     rails the fence emptied.

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

@Suite(.serialized)
@MainActor
struct KidsFenceSwitchTests {


    // MARK: - Defaults hygiene
    //
    // switchProfile's apply() writes the whole mirror
    // set into UserDefaults.standard, which every other
    // suite in this process reads through filter
    // defaults. Snapshot and restore ALL of it, or this
    // suite poisons the catalog suites (it did: their
    // filters inherited Paige's restriction).

    private var mirrorKeys: [String] {
        [AppSettingsKey.activeProfileId, AppSettingsKey.activeProfileKind,
         AppSettingsKey.kidsApprovedFilms, AppSettingsKey.kidsApprovedChannels,
         AppSettingsKey.kidsHiddenFilms, AppSettingsKey.kidsMovieCeiling,
         AppSettingsKey.kidsTVCeiling, AppSettingsKey.kidsRequirePinToSwitch,
         AppSettingsKey.favoritesOnly, AppSettingsKey.onlyGuideData,
         AppSettingsKey.adultVisible, AppSettingsKey.hideUnplayable,
         AppSettingsKey.hideWebmOnly, AppSettingsKey.localOnly,
         AppSettingsKey.showTmdbDetails, AppSettingsKey.showWhereToWatch,
         AppSettingsKey.showTrending, AppSettingsKey.showSuggestions,
         AppSettingsKey.showFeatured, AppSettingsKey.showCuratedRails,
         AppSettingsKey.showGenreRails, AppSettingsKey.showDecadeRails,
         AppSettingsKey.showContinueWatching, AppSettingsKey.showImportedVideos,
         AppSettingsKey.showNewlyAdded, AppSettingsKey.showHighestRated,
         AppSettingsKey.hiddenGenreRails, AppSettingsKey.hiddenCuratedRails,
         AppSettingsKey.hiddenDecadeRails, AppSettingsKey.moviesOrTV,
         AppSettingsKey.defaultGuideCountry, AppSettingsKey.defaultGuideCategory]
    }

    private func snapshotDefaults() -> [String: Any] {
        var snap: [String: Any] = [:]
        for key in mirrorKeys {
            if let value = UserDefaults.standard.object(forKey: key) {
                snap[key] = value
            }
        }
        return snap
    }

    private func restoreDefaults(_ snap: [String: Any]) {
        for key in mirrorKeys {
            if let value = snap[key] {
                UserDefaults.standard.set(value, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
    }

    private func makeProfiles() throws -> (ModelContainer, ViewingProfileV2, ViewingProfileV2) {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        let parent = ViewingProfileV2(name: "Parent")
        var parentSettings = ProfileSettings()
        parentSettings.kind = .standard
        parent.settings = parentSettings
        let kid = ViewingProfileV2(name: "Paige")
        var kidSettings = ProfileSettings()
        kidSettings.kind = .kids
        kidSettings.approvedFilmKeys = ["a"]
        kidSettings.approvedChannelKeys = []
        kid.settings = kidSettings
        context.insert(parent)
        context.insert(kid)
        try context.save()
        return (container, parent, kid)
    }

    @Test func restrictionComesFromTheRowNotTheMirrors() throws {
        let (_, parent, kid) = try makeProfiles()
        let kidRestriction = KidsRestrictionV2.from(settings: kid.settings)
        #expect(kidRestriction.isKids)
        #expect(kidRestriction.approvedFilmKeys == ["a"])
        #expect(kidRestriction.allowsFilm("a"))
        #expect(!kidRestriction.allowsFilm("b"))
        let parentRestriction = KidsRestrictionV2.from(settings: parent.settings)
        #expect(!parentRestriction.isKids)
        #expect(parentRestriction.allowsFilm("b"))
        // Signatures differ, so a parent-built cache can
        // never serve the kid.
        #expect(kidRestriction.signature != parentRestriction.signature)
    }

    @Test func switchParentToKidMakesTheKidTheActiveRestriction() throws {
        let (container, parent, kid) = try makeProfiles()
        let context = ModelContext(container)
        let savedDefaults = snapshotDefaults()
        defer { restoreDefaults(savedDefaults) }
        ProfileStoreV2.activeProfileId = parent.id
        #expect(!KidsRestrictionV2.active(profiles: [parent, kid]).isKids)
        ProfileStoreV2.switchProfile(
            to: kid, profiles: [parent, kid], context: context)
        let after = KidsRestrictionV2.active(profiles: [parent, kid])
        #expect(after.isKids)
        #expect(after.approvedFilmKeys == ["a"])
        // And the mirrors agree (apply wrote them) - the
        // row is the truth, the mirrors a courtesy.
        #expect(KidsRestrictionV2.current() == after)
    }

    @Test func kidFilterPagesOnlyApprovedAfterSwitch() async throws {
        let (container, parent, kid) = try makeProfiles()
        let context = ModelContext(container)
        func film(_ key: String, _ title: String) {
            context.insert(FilmV2(
                key: key, title: title, year: 2000, group: "Movies",
                kind: "movies", nameSearch: title.lowercased(),
                isPlayable: true, isWebmOnly: false,
                primaryURL: "https://files.example/\(key).mp4",
                primaryFormat: "mp4"))
            context.insert(FilmSourceV2(
                filmKey: key, url: "https://files.example/\(key).mp4",
                format: "mp4", sourceSlug: "v1", rank: 0,
                engineRaw: "avPlayer"))
        }
        film("a", "Approved Film")
        film("b", "Unapproved Film")
        try context.save()

        // The state a switch leaves behind (active id =
        // the kid) without calling switchProfile here:
        // this suite runs in parallel with the catalog
        // suites in one process, and switchProfile's
        // apply() writes kids mirrors into the shared
        // defaults other suites read through filter
        // defaults. The switch itself is exercised in
        // switchParentToKidMakesTheKidTheActiveRestriction;
        // this test pins the fence the switch must produce.
        let savedActive = ProfileStoreV2.activeProfileId
        defer { ProfileStoreV2.activeProfileId = savedActive }
        ProfileStoreV2.activeProfileId = kid.id

        // The filter exactly as On Demand now builds it:
        // restriction from the active profile's row.
        var filter = FilmLoadFilterV2(
            sourceIds: ["v1"], mode: "movies", localOnly: false,
            hideWebmOnly: false, hideUnplayable: true,
            adultVisible: false)
        filter.kidsRestriction = KidsRestrictionV2.active(profiles: [parent, kid])
        let service = FilmCatalogService(container: container)
        let kidSlice = await service.page(filter: filter, offset: 0)
        #expect(kidSlice.keys == ["a"])

        // The parent's filter over the same store sees
        // both - and its signature differs from the kid's.
        var parentFilter = filter
        parentFilter.kidsRestriction = KidsRestrictionV2.from(settings: parent.settings)
        #expect(parentFilter.signature != filter.signature)
        let parentSlice = await service.page(filter: parentFilter, offset: 0)
        #expect(Set(parentSlice.keys) == ["a", "b"])
    }

    @Test func menuKidsIsEmptyInAKidsSessionEvenWithAStaleFlag() throws {
        let (_, parent, kid) = try makeProfiles()
        let savedActive = ProfileStoreV2.activeProfileId
        defer { ProfileStoreV2.activeProfileId = savedActive }
        ProfileStoreV2.activeProfileId = kid.id
        // The caller claims "not a kids session" (a mirror
        // that lagged the switch); the ROW says otherwise.
        #expect(KidsApprovalV2.menuKids(
            profiles: [parent, kid], activeIsKids: false).isEmpty)
        // And in the parent's session the kid is offered.
        ProfileStoreV2.activeProfileId = parent.id
        #expect(KidsApprovalV2.menuKids(
            profiles: [parent, kid], activeIsKids: false).map(\.id) == [kid.id])
    }

    @Test func settledEmptyRailsHideLoadingRailsShow() {
        #expect(!RailVisibilityV2.shouldShow(visibleCount: 0, settled: true))
        #expect(RailVisibilityV2.shouldShow(visibleCount: 0, settled: false))
        #expect(RailVisibilityV2.shouldShow(visibleCount: 3, settled: true))
        // TV's shown() drops a rail the fence emptied,
        // keeps one with rows.
        let empty = TVFilmRail(id: "Action", title: "Action", rows: [], totalCount: 0)
        let one = TVFilmRail(
            id: "Drama", title: "Drama",
            rows: [FilmRow(FilmV2(
                key: "a", title: "A", year: 2000, group: "Movies",
                kind: "movies", nameSearch: "a",
                isPlayable: true, isWebmOnly: false,
                primaryURL: "", primaryFormat: "mp4"))],
            totalCount: 1)
        #expect(TVRailVisibilityLogic.shown(
            [empty, one], masterOn: true, hiddenRaw: "").map(\.id) == ["Drama"])
    }

    // MARK: - The reverse direction (Dec 13, 2026)
    //
    // Eric, switching kids -> parent on device: the Guide
    // said "No channels to show" / "None of your 1
    // favorite can show under the current filter." The
    // stale fence runs both ways: the preload signature's
    // matches() never compared the kids restriction, so a
    // scan warmed under the kid (approved channels only -
    // for Paige, none) could be adopted by the parent's
    // Guide, whose favorites bucket then lacked the
    // parent's star entirely.

    @Test func switchKidToParentRestoresTheStandardRestriction() throws {
        let (container, parent, kid) = try makeProfiles()
        let context = ModelContext(container)
        let savedDefaults = snapshotDefaults()
        defer { restoreDefaults(savedDefaults) }
        ProfileStoreV2.switchProfile(
            to: kid, profiles: [parent, kid], context: context)
        #expect(KidsRestrictionV2.active(profiles: [parent, kid]).isKids)
        ProfileStoreV2.switchProfile(
            to: parent, profiles: [parent, kid], context: context)
        let after = KidsRestrictionV2.active(profiles: [parent, kid])
        #expect(!after.isKids)
        #expect(after == KidsRestrictionV2())
        #expect(KidsRestrictionV2.current() == after)
    }

    @Test func parentGuideScanAfterKidScanSeesTheFavoriteAgain() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        func channel(_ key: String, _ name: String) {
            context.insert(ChannelV2(
                key: key, playlistSlug: "p1", name: name,
                tvgId: key, country: "us",
                primaryStreamURL: "https://x/\(key).m3u8",
                hasGuideData: true, isPlayable: true,
                categoryKeys: IngestProjection.paddedKeys(["News"]),
                nameSearch: name.lowercased(), tvgKey: key))
        }
        channel("fav", "Favorite News")
        channel("other", "Other News")
        try context.save()
        let service = GuideCatalogService(container: container)

        // The kid's scan over the same service (its actor
        // caches are the adoption risk): approved only.
        var kidFilter = GuideFilterV2(slugs: ["p1"])
        kidFilter.kidsRestriction = KidsRestrictionV2(
            isKids: true, approvedFilmKeys: [],
            approvedChannelKeys: ["other"], hiddenFilmKeys: [],
            movieCeiling: "", tvCeiling: "")
        let kidScan = await service.scan(kidFilter)
        #expect(kidScan.keys == ["other"])

        // The parent's scan, same service: the whole
        // catalog, and the Favorites selection holds the
        // parent's star again.
        var parentFilter = GuideFilterV2(slugs: ["p1"])
        parentFilter.kidsRestriction = KidsRestrictionV2()
        parentFilter.favoriteKeys = ["fav"]
        let parentScan = await service.scan(parentFilter)
        #expect(Set(parentScan.keys) == ["fav", "other"])
        var favoritesFilter = parentFilter
        favoritesFilter.favoritesOnly = true
        let favoritesScan = await service.scan(favoritesFilter)
        #expect(favoritesScan.keys == ["fav"])
        #expect(favoritesScan.favoritesCount == 1)
        // The two scans' cache keys differ, in both
        // directions, by the fence itself.
        #expect(GuideScanCacheKeyV2(
            filter: kidFilter, refreshEpoch: 0, refreshCompleted: -1)
            != GuideScanCacheKeyV2(
                filter: parentFilter, refreshEpoch: 0, refreshCompleted: -1))
    }

    @Test func preloadSignatureNeverMatchesAcrossTheFence() {
        var kidFilter = GuideFilterV2(slugs: ["p1"])
        kidFilter.kidsRestriction = KidsRestrictionV2(
            isKids: true, approvedFilmKeys: [],
            approvedChannelKeys: [], hiddenFilmKeys: [],
            movieCeiling: "", tvCeiling: "")
        var parentFilter = GuideFilterV2(slugs: ["p1"])
        parentFilter.kidsRestriction = KidsRestrictionV2()
        let kidSignature = GuidePreloadSignatureV2(
            profileId: "kid", filter: kidFilter)
        let parentSignature = GuidePreloadSignatureV2(
            profileId: "parent", filter: parentFilter)
        #expect(!kidSignature.matches(parentFilter))
        #expect(!parentSignature.matches(kidFilter))
        #expect(kidSignature.matches(kidFilter))
        #expect(parentSignature.matches(parentFilter))
    }
}
