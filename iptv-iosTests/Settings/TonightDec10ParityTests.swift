// TonightDec10ParityTests.swift
//
// Dec 10, 2026 evening run: Programming search, EPG
// wanted channels, truthful KVS status, profile
// tombstones, settings round-trips. Written on a
// machine with no Xcode; Eric's test run is the check.

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

@Suite("Programming search")
struct ProgrammingSearchTests {
    private func channel(
        _ key: String, name: String, tvg: String, cats: String = ";News;"
    ) -> ChannelV2 {
        ChannelV2(
            key: key, playlistSlug: "p1", name: name, tvgId: tvg,
            primaryStreamURL: "https://example.com/s.m3u8",
            hasGuideData: true, isPlayable: true, categoryKeys: cats,
            nameSearch: name.lowercased(), tvgKey: tvg, fetchedAt: Date())
    }

    @Test("Title and description match; on now first; kids and hidden hold")
    func programming() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        context.insert(channel("p1|abc", name: "ABC", tvg: "abc"))
        context.insert(channel("p1|nbc", name: "NBC", tvg: "nbc"))
        context.insert(channel("p1|hid", name: "Hidden", tvg: "hid",
                               cats: ";Secret;"))
        // On now, title match.
        context.insert(ProgrammeV2(
            channelId: "abc", title: "Evening News", desc: "Today",
            start: now.addingTimeInterval(-600),
            end: now.addingTimeInterval(1200), fetchedAt: now))
        // Upcoming, description-only match.
        context.insert(ProgrammeV2(
            channelId: "nbc", title: "Late Show",
            desc: "The evening news team visits",
            start: now.addingTimeInterval(3600),
            end: now.addingTimeInterval(7200), fetchedAt: now))
        // Hidden category: stored, never surfaced.
        context.insert(ProgrammeV2(
            channelId: "hid", title: "Evening News Secret", desc: "",
            start: now.addingTimeInterval(-60),
            end: now.addingTimeInterval(3600), fetchedAt: now))
        // Ended: not Programming.
        context.insert(ProgrammeV2(
            channelId: "abc", title: "Evening News Earlier", desc: "",
            start: now.addingTimeInterval(-7200),
            end: now.addingTimeInterval(-3600), fetchedAt: now))
        try context.save()

        var filter = GuideFilterV2()
        filter.slugs = ["p1"]
        filter.hiddenCategories = ["p1": ["Secret"]]
        filter.kidsRestriction = KidsRestrictionV2()
        let service = GuideCatalogService(container: container)
        let found = await service.searchProgramming(
            query: "evening news", filter: filter, now: now)
        #expect(found.hasGuideData)
        #expect(found.rows.map(\.title) == ["Evening News", "Late Show"])
        #expect(found.rows.first?.isOnNow(at: now) == true)
        #expect(found.guideThrough != nil)
        #expect(!found.ranOnMainThread)

        // Kids, nothing approved: no Programming at all.
        filter.kidsRestriction = KidsRestrictionV2(isKids: true)
        let kids = await service.searchProgramming(
            query: "evening news", filter: filter, now: now)
        #expect(kids.rows.isEmpty)
        // One approved channel: exactly its programme.
        filter.kidsRestriction = KidsRestrictionV2(
            isKids: true, approvedChannelKeys: ["p1|nbc"])
        let approved = await service.searchProgramming(
            query: "evening news", filter: filter, now: now)
        #expect(approved.rows.map(\.title) == ["Late Show"])
    }

    @Test("No guide data is distinct from no matches; caps are honest")
    func statesAndCaps() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        var filter = GuideFilterV2()
        filter.slugs = ["p1"]
        filter.kidsRestriction = KidsRestrictionV2()
        let empty = await GuideCatalogService(container: container)
            .searchProgramming(query: "news", filter: filter)
        #expect(!empty.hasGuideData)
        #expect(ProgrammingTextV2.emptyLine(empty).contains("No guide data yet"))
        var capped = ProgrammingSearchResultV2()
        capped.hasGuideData = true
        capped.capped = true
        #expect(ProgrammingTextV2.countLine(capped, searching: false)
            .contains("add a word"))
        #expect(ProgrammingSearchLogicV2.rowLimit == 100)
        #expect(ProgrammingSearchLogicV2.anchor(["the", "shawshank"])
            == "shawshank")
    }
}

@Suite("EPG wanted channels")
struct EpgWantedTests {
    private func profile(
        kids: Bool = false, enabled: Bool = true, adult: Bool = false,
        hidden: Set<String> = [], approved: Set<String> = []
    ) -> EpgProfileWantV2 {
        EpgProfileWantV2(
            isKids: kids, playlistEnabled: enabled, adultVisible: adult,
            hiddenLiveCategories: hidden, approvedChannelKeys: approved)
    }

    @Test("Hidden in all skipped; visible in one, favourite, approved kept")
    func wanted() {
        let hidden = profile(hidden: ["Sports"])
        #expect(!EpgWantedLogicV2.isWanted(
            channelKey: "p|a", categories: ["Sports"],
            profiles: [hidden, hidden], favoriteKeys: []))
        #expect(EpgWantedLogicV2.isWanted(
            channelKey: "p|a", categories: ["Sports"],
            profiles: [hidden, profile()], favoriteKeys: []))
        #expect(EpgWantedLogicV2.isWanted(
            channelKey: "p|a", categories: ["Sports"],
            profiles: [hidden], favoriteKeys: ["p|a"]))
        #expect(EpgWantedLogicV2.isWanted(
            channelKey: "p|a", categories: ["Sports"],
            profiles: [hidden, profile(kids: true, approved: ["p|a"])],
            favoriteKeys: []))
        // Kids alone want nothing unapproved; adult needs
        // a profile with adult visible.
        #expect(!EpgWantedLogicV2.isWanted(
            channelKey: "p|a", categories: ["News"],
            profiles: [profile(kids: true)], favoriteKeys: []))
        #expect(!EpgWantedLogicV2.isWanted(
            channelKey: "p|x", categories: ["XXX Adult"],
            profiles: [profile()], favoriteKeys: []))
        #expect(EpgWantedLogicV2.isWanted(
            channelKey: "p|x", categories: ["XXX Adult"],
            profiles: [profile(), profile(adult: true)], favoriteKeys: []))
        // Disabled everywhere: no fetch at all.
        #expect(!EpgWantedLogicV2.playlistWanted(
            profiles: [profile(enabled: false)], hasFavorites: false))
        #expect(EpgWantedLogicV2.playlistWanted(
            profiles: [profile(enabled: false)], hasFavorites: true))
    }

    @Test("Re-showing owes Loading, and the verdict names the skipped")
    func owed() {
        let states = [GuideEpgStateV2(
            slug: "p1", hasGuide: true, loaded: true,
            failed: false, refetchOwed: true)]
        #expect(GuideEpgLoadingV2.loadingSlugs(
            states: states, downloading: []) == ["p1"])
        let verdict = GuideEpgLoadingV2.verdict(
            matched: 10, total: 100, loading: [], failed: [],
            guideLess: [], skippedHidden: 40)
        #expect(verdict?.contains("of 100 channels") == true)
        #expect(verdict?.contains("40 in categories no profile shows") == true)
    }
}

@Suite("Sync status and settings")
struct SyncStatusTests {
    @Test("Eric's TV: no container token, KVS data present, status Working")
    func status() {
        #expect(KvsStatusV2.derive(KvsStatusFactsV2(
            identityTokenPresent: false, synchronizeSucceeded: true,
            hasStoredData: true)) == .working)
        #expect(KvsStatusV2.derive(KvsStatusFactsV2(
            synchronizeSucceeded: true)) == .reachableEmpty)
        #expect(KvsStatusV2.derive(KvsStatusFactsV2(
            identityTokenPresent: true)) == .accountPresentUnproven)
        #expect(KvsStatusV2.derive(KvsStatusFactsV2()) == .unavailable)
        #expect(KvsStatusV2.derive(KvsStatusFactsV2(
            lastExternalChangeAt: Date())) == .working)
        #expect(KvsStatusV2.usageLine(bytes: 800 * 1024)
            .contains("Getting close"))
    }

    @Test("Profile tombstones merge, prune, and spare the last profile")
    func tombstones() {
        let now = Date()
        let merged = ProfileTombstonesV2.merged(
            ["a": now.timeIntervalSince1970,
             "old": now.addingTimeInterval(-200 * 86_400).timeIntervalSince1970],
            ["b": now.timeIntervalSince1970], now: now)
        #expect(Set(merged.keys) == ["a", "b"])
        #expect(ProfileTombstonesV2.deletable(
            localIds: ["a", "c"], tombstones: merged) == ["a"])
        #expect(ProfileTombstonesV2.deletable(
            localIds: ["a"], tombstones: merged).isEmpty)
    }

    @Test("Settings round-trip; old payloads and new fields decode")
    func roundTrip() throws {
        var settings = ProfileSettings()
        settings.kind = .kids
        settings.approvedChannelKeys = ["p|a"]
        settings.approvedFilmKeys = ["film|2020"]
        settings.hiddenCategories = ["p": ["live|Sports", "vod|Horror"]]
        settings.sourceEnabled = ["p": false]
        settings.adultVisible = false
        settings.defaultGuideCountry = "us"
        let data = try JSONEncoder().encode(settings)
        let back = try JSONDecoder().decode(ProfileSettings.self, from: data)
        #expect(back == settings)
        // A pre-kids build's payload: no kind, no approvals.
        let old = try JSONDecoder().decode(
            ProfileSettings.self,
            from: Data(#"{"adultVisible":true,"onlyGuideData":true}"#.utf8))
        #expect(old.kind == .standard)
        #expect(old.adultVisible && old.onlyGuideData)
        #expect(old.approvedChannelKeys.isEmpty)
        // An empty payload is defaults, never a throw.
        let empty = try JSONDecoder().decode(
            ProfileSettings.self, from: Data("{}".utf8))
        #expect(empty == ProfileSettings())
    }
}

@Suite("EPG priority tiers")
struct EpgTierTests {
    @Test("Current favourites, current visible, kids approved, other visible")
    func tiers() {
        var current = EpgProfileWantV2(
            isKids: false, playlistEnabled: true, adultVisible: false,
            hiddenLiveCategories: ["Sports"], approvedChannelKeys: [])
        current.isCurrent = true
        // The current profile's OWN star (Dec 11, 2026):
        // tier one is no longer any star it can see.
        current.favoriteChannelKeys = ["p|a"]
        let other = EpgProfileWantV2(
            isKids: false, playlistEnabled: true, adultVisible: false,
            hiddenLiveCategories: [], approvedChannelKeys: [])
        let kids = EpgProfileWantV2(
            isKids: true, playlistEnabled: true, adultVisible: false,
            hiddenLiveCategories: [], approvedChannelKeys: ["p|kid"])
        let all = [current, other, kids]
        func tier(_ key: String, _ cats: [String], favs: Set<String> = []) -> Int? {
            EpgWantedLogicV2.tier(
                channelKey: key, categories: cats, profiles: all,
                favoriteKeys: favs)
        }
        // Favourite in a hidden category still leads (the
        // scan's exemption); plain visible next; a kids
        // approval the current profile hides is tier 3;
        // Sports only the other profile sees is tier 4.
        #expect(tier("p|a", ["Sports"], favs: ["p|a"]) == 1)
        #expect(tier("p|b", ["News"]) == 2)
        #expect(tier("p|kid", ["Sports"]) == 3)
        #expect(tier("p|c", ["Sports"]) == 4)
        // Switch: the other profile current re-tiers Sports
        // to 2 without any data moving.
        var switched = all
        switched[0].isCurrent = false
        switched[1].isCurrent = true
        #expect(EpgWantedLogicV2.tier(
            channelKey: "p|c", categories: ["Sports"],
            profiles: switched, favoriteKeys: []) == 2)
        // Disabled everywhere stays unwanted.
        var off = current; off.playlistEnabled = false
        #expect(EpgWantedLogicV2.tier(
            channelKey: "p|b", categories: ["News"],
            profiles: [off], favoriteKeys: []) == nil)
    }
}

// MARK: - Real-TV -12312 (Dec 10, 2026)

@Suite struct LiveFallbackTests {
    @Test func boundedSteps() {
        #expect(LiveFallbackV2.step(terminalFailuresThisOpening: 1) == .retrySamePlayer)
        #expect(LiveFallbackV2.step(terminalFailuresThisOpening: 2) == .otherPlayer)
        #expect(LiveFallbackV2.step(terminalFailuresThisOpening: 3) == .showError)
        #expect(LiveFallbackV2.step(terminalFailuresThisOpening: 9) == .showError)
    }

    @Test func segmentTypesShared() {
        // One proxy, both platforms: .txt TS is MP2T,
        // text/plain never relayed as media.
        #expect(ProxySegmentContentType.served(
            pathExtension: "txt", upstream: "text/plain") == "video/MP2T")
        #expect(ProxySegmentContentType.served(
            pathExtension: "", upstream: "text/plain") == "video/MP2T")
    }

    @Test func sequenceNote() {
        let text = "#EXTM3U\n#EXT-X-MEDIA-SEQUENCE:61\n#EXTINF:10,\na.txt\n#EXTINF:10,\nb.txt\n"
        // Enriched after this test was written: the note
        // also carries LiveWindowV2's window/segment sizes
        // (the -12312 photos needed to show whether the
        // window, not just the sequence, was the problem).
        // Two #EXTINF:10 segments, exactly.
        #expect(LocalProxyServer.mediaSequenceNote(text)
            == "sequence 61, 2 segments, window 20s, segments about 10.0s")
        #expect(LocalProxyServer.mediaSequenceNote("#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1\nv.m3u8\n")
            == "master or unsequenced")
    }
}

@Suite struct BufferingTests {
    @Test func cacheKeyIncludesHostAndEvicts() throws {
        var cache = SegmentCacheV2(capacity: 2)
        let a = try #require(URL(string: "https://edge1.example/hls/s_61.txt"))
        let b = try #require(URL(string: "https://edge2.example/hls/s_61.txt"))
        let c = try #require(URL(string: "https://edge1.example/hls/s_62.txt"))
        cache.store(Data("one".utf8), for: a)
        // Same name, different edge: never the same entry.
        #expect(cache.data(for: b) == nil)
        cache.store(Data("two".utf8), for: b)
        cache.store(Data("three".utf8), for: c)
        #expect(cache.data(for: a) == nil) // oldest evicted
        #expect(cache.data(for: c) != nil)
    }

    @Test func bufferDefaults() {
        #expect(PlaybackBufferV2.liveSeconds == 25)
        #expect(PlaybackBufferV2.vlcLiveMilliseconds == 6_000)
        #expect(PlaybackBufferV2.prefetchSegmentsPerSession == 4)
    }
}

@Suite struct VpnClassificationTests {
    @Test func prefixesAndAddresses() {
        #expect(VpnClassificationV2.isTunnel("utun4"))
        #expect(VpnClassificationV2.isTunnel("ipsec0"))
        #expect(!VpnClassificationV2.isTunnel("en0"))
        #expect(VpnClassificationV2.isTunnelIPv4("10.2.0.2"))
        #expect(!VpnClassificationV2.isTunnelIPv4("169.254.1.1"))
        #expect(!VpnClassificationV2.isTunnelIPv4("fe80::1"))
        #expect(VpnClassificationV2.state(details: []) == .none)
        #expect(VpnClassificationV2.statusLine(.relayOnly).contains("cannot tell"))
    }
}

@Suite struct PreloadBudgetTests {
    @Test func budgetRule() {
        // Local work always absorbed; fast network = no hold;
        // slow network lands at the budget with Loading rows.
        #expect(PreloadBudgetV2.shouldHold(elapsed: 99, localDone: false, networkDone: false))
        #expect(!PreloadBudgetV2.shouldHold(elapsed: 1, localDone: true, networkDone: true))
        #expect(PreloadBudgetV2.shouldHold(elapsed: 4, localDone: true, networkDone: false))
        #expect(PreloadBudgetV2.shouldHold(elapsed: 8, localDone: true, networkDone: false))
        #expect(!PreloadBudgetV2.shouldHold(elapsed: 10, localDone: true, networkDone: false))
        #expect(PreloadBudgetV2.statusLine(favoritesReady: 0, kids: false, guideLoading: true)
            == "Loading the guide…")
        #expect(PreloadBudgetV2.statusLine(favoritesReady: 12, kids: true, guideLoading: true)
            .contains("approved"))
    }
}
