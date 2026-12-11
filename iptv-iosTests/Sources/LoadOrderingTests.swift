// LoadOrderingTests.swift
// Written, not run (no Xcode on the build machine).
import Foundation
import Testing
@testable import iptv_ios

@Suite struct LoadOrderingTests {
    @Test func currentProfileThenFavoritesStableNothingDropped() {
        let items = ["other-fav", "mine", "rest", "mine-fav", "mine2"]
        let out = LoadOrderingV2.ordered(
            items, isCurrentProfiles: { $0.hasPrefix("mine") },
            favoriteSlugs: ["other-fav", "mine-fav"], slug: { $0 })
        #expect(out == ["mine-fav", "mine", "mine2", "other-fav", "rest"])
        #expect(Set(out) == Set(items))
    }
    @Test func noFavoritesNoCurrentKeepsArrivalOrder() {
        let items = ["a", "b", "c"]
        #expect(LoadOrderingV2.ordered(
            items, isCurrentProfiles: { _ in false },
            favoriteSlugs: [], slug: { $0 }) == items)
    }
    @Test func preloadSignatureRefusesDifferentRecents() {
        var warmed = GuideFilterV2()
        warmed.recentlyViewedKeys = ["x", "y"]
        let signature = GuidePreloadSignatureV2(profileId: nil, filter: warmed)
        #expect(signature.matches(warmed))
        var other = warmed; other.recentlyViewedKeys = ["y", "x"]
        #expect(!signature.matches(other))
        var pinned = warmed; pinned.recentlyViewedOnly = true
        #expect(!signature.matches(pinned))
    }
}
