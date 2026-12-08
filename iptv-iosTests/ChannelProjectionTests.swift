// ChannelProjectionTests.swift
//
// Tests for the stored channel filter projection (see
// CatalogProjection.swift). These pin the semantics the Guide's
// paged fetches rely on: exact category matching via padded key
// strings, the playable test for every streamURL/originsJSON
// combination, lowercased search names, and normalised tvg keys.
// Written with Swift Testing, matching the existing test target.

import Testing
@testable import iptv_ios

struct ChannelProjectionTests {

    // MARK: - Padded key strings / exact category matching

    @Test func paddedKeysWrapsAndJoins() {
        #expect(CatalogProjection.paddedKeys(["News", "Sports"]) == ";News;Sports;")
        #expect(CatalogProjection.paddedKeys(["News"]) == ";News;")
        #expect(CatalogProjection.paddedKeys([]) == "")
        #expect(CatalogProjection.paddedKeys(["", "News"]) == ";News;")
    }

    @Test func exactMatchDoesNotFalsePositiveOnPrefixLabels() {
        // The case that blocked predicate filtering: "Adult" must
        // NOT match a channel whose only category is "Adult Swim".
        let adultSwim = ChannelProjection.categoryKeys(categories: ["Adult Swim"])
        #expect(!CatalogProjection.containsKey(adultSwim, "Adult"))
        #expect(CatalogProjection.containsKey(adultSwim, "Adult Swim"))

        let adult = ChannelProjection.categoryKeys(categories: ["Adult", "Movies"])
        #expect(CatalogProjection.containsKey(adult, "Adult"))
        #expect(!CatalogProjection.containsKey(adult, "Adul"))
        #expect(!CatalogProjection.containsKey(adult, "Movies Extra"))
    }

    @Test func categoryKeysFromJoinedFormMatchesArrayForm() {
        #expect(ChannelProjection.categoryKeys(categoriesJoined: "News;Sports")
            == ChannelProjection.categoryKeys(categories: ["News", "Sports"]))
        #expect(ChannelProjection.categoryKeys(categoriesJoined: "") == "")
        #expect(ChannelProjection.categoryKeys(categoriesJoined: "News") == ";News;")
    }

    // MARK: - isPlayable matrix

    @Test func isPlayableForEveryStreamAndOriginsCombination() {
        // Nothing at all.
        #expect(!ChannelProjection.isPlayable(streamURL: "", originsJSON: ""))
        // An explicitly empty origins list is not playable.
        #expect(!ChannelProjection.isPlayable(streamURL: "", originsJSON: "[]"))
        // Origins present, no bare stream URL: playable.
        #expect(ChannelProjection.isPlayable(
            streamURL: "", originsJSON: "[{\"url\":\"https://x/y.m3u8\"}]"))
        // Bare stream URL only (pre-originsJSON rows): playable.
        #expect(ChannelProjection.isPlayable(streamURL: "https://x/y.m3u8", originsJSON: ""))
        // Stream URL wins even over an empty origins list.
        #expect(ChannelProjection.isPlayable(streamURL: "https://x/y.m3u8", originsJSON: "[]"))
    }

    // MARK: - Search / tvg keys

    @Test func nameSearchLowercases() {
        #expect(ChannelProjection.nameSearch(name: "ABC News HD") == "abc news hd")
        #expect(ChannelProjection.nameSearch(name: "") == "")
    }

    @Test func tvgKeyStripsSuffixLikeTheEpgParser() {
        #expect(ChannelProjection.tvgKey(tvgId: "ABC.us@SD") == "ABC.us")
        #expect(ChannelProjection.tvgKey(tvgId: "ABC.us") == "ABC.us")
        #expect(ChannelProjection.tvgKey(tvgId: "") == "")
    }

    // MARK: - GuideChannel init computes the projection

    @Test func guideChannelInitStoresProjection() {
        let channel = GuideChannel(
            key: "k1",
            playlistSlug: "p1",
            name: "ABC News",
            tvgId: "ABC.us@SD",
            categories: ["News", "Adult Swim"],
            streamURL: "",
            originsJSON: "[{\"url\":\"https://x/y.m3u8\"}]"
        )
        #expect(channel.isPlayable)
        #expect(channel.categoryKeys == ";News;Adult Swim;")
        #expect(channel.nameSearch == "abc news")
        #expect(channel.tvgKey == "ABC.us")
    }

    @Test func guideChannelRefreshProjectionRecomputes() {
        let channel = GuideChannel(
            key: "k2",
            playlistSlug: "p1",
            name: "Old Name",
            categories: ["News"],
            streamURL: "https://x/y.m3u8"
        )
        channel.name = "New Name"
        channel.categoriesJoined = "Sports"
        channel.streamURL = ""
        channel.originsJSON = "[]"
        channel.refreshProjection()
        #expect(channel.nameSearch == "new name")
        #expect(channel.categoryKeys == ";Sports;")
        #expect(!channel.isPlayable)
    }
}
