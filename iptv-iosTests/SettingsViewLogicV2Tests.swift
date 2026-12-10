// SettingsViewLogicV2Tests.swift
//
// Milestone 6 of the rebuild (docs/REBUILD.md B.7): the
// v2 Settings surface's pure logic, pinned —
//
//   - the counts signature moves when the source set or
//     a load stamp moves, and only then (the .task(id:)
//     boundary that keeps counts passes out of body);
//   - the combined on/off state: empty is never "all on";
//   - the unloaded selection: unknown counts (nil) select
//     NOTHING, a loaded source is never selected, an off
//     source is never selected;
//   - subtitles: never-loaded, failed-with-count,
//     failed-without-count, counting (nil count), and
//     loaded forms for both playlist and Archive rows,
//     with the sign-in / VPN / Off suffix composition;
//   - the Load-missing-titles message forms;
//   - the known-source factory builds a v2 row with the
//     entry's fields and its seed queries in the blob.

import Foundation
import Testing
@testable import iptv_ios

@Suite(.serialized)
struct SettingsViewLogicV2Tests {

    @Test func countsSignatureTracksSetAndStamps() {
        let stamp = Date(timeIntervalSince1970: 100)
        let a = SettingsViewLogicV2.countsSignature(
            playlists: [("panel", stamp)], sources: [("ia-feature", nil)])
        let b = SettingsViewLogicV2.countsSignature(
            playlists: [("panel", stamp)], sources: [("ia-feature", nil)])
        #expect(a == b)
        let restamped = SettingsViewLogicV2.countsSignature(
            playlists: [("panel", Date(timeIntervalSince1970: 200))], sources: [("ia-feature", nil)])
        #expect(restamped != a)
        let added = SettingsViewLogicV2.countsSignature(
            playlists: [("panel", stamp), ("new", nil)], sources: [("ia-feature", nil)])
        #expect(added != a)
    }

    @Test func combinedOnOffState() {
        #expect(SettingsViewLogicV2.allSourcesOn(vodPlaylistStates: [], archiveStates: []) == false)
        #expect(SettingsViewLogicV2.allSourcesOn(vodPlaylistStates: [true], archiveStates: [true]) == true)
        #expect(SettingsViewLogicV2.allSourcesOn(vodPlaylistStates: [true], archiveStates: [false]) == false)
        #expect(SettingsViewLogicV2.enabledCount(vodPlaylistStates: [true, false], archiveStates: [true]) == 2)
    }

    @Test func unloadedSelectionRules() {
        let entries = [
            (id: "a", isEnabled: true),
            (id: "b", isEnabled: true),
            (id: "c", isEnabled: false),
        ]
        // Counts unknown: nothing is "known unloaded".
        #expect(SettingsViewLogicV2.unloadedEnabledIds(entries: entries, counts: nil) == [])
        // a has no entry in counts (0), b has titles, c is off.
        #expect(SettingsViewLogicV2.unloadedEnabledIds(entries: entries, counts: ["b": 5, "c": 0]) == ["a"])
    }

    @Test func vodSubtitleForms() {
        let stamp = Date(timeIntervalSince1970: 100)
        let never = SettingsViewLogicV2.vodSubtitle(
            count: nil, lastFetchedAt: nil, lastFetchError: nil,
            loadingLabel: nil, stateSuffix: "")
        #expect(never.hasPrefix("Not loaded yet"))

        let counting = SettingsViewLogicV2.vodSubtitle(
            count: nil, lastFetchedAt: stamp, lastFetchError: nil,
            loadingLabel: nil, stateSuffix: "")
        #expect(counting == "Counting titles…")

        let loaded = SettingsViewLogicV2.vodSubtitle(
            count: 1, lastFetchedAt: stamp, lastFetchError: nil,
            loadingLabel: nil, stateSuffix: " · Off")
        #expect(loaded == "1 title · Off")

        let failed = SettingsViewLogicV2.vodSubtitle(
            count: 3, lastFetchedAt: stamp, lastFetchError: "boom",
            loadingLabel: nil, stateSuffix: "")
        #expect(failed == "3 titles · last load failed: boom")

        let failedNoCount = SettingsViewLogicV2.vodSubtitle(
            count: nil, lastFetchedAt: stamp, lastFetchError: "boom",
            loadingLabel: nil, stateSuffix: "")
        #expect(failedNoCount == "Last load failed: boom")

        let loading = SettingsViewLogicV2.vodSubtitle(
            count: 3, lastFetchedAt: stamp, lastFetchError: nil,
            loadingLabel: "Loading films…", stateSuffix: "")
        #expect(loading == "3 titles · Loading films…")
    }

    @Test func archiveSubtitleForms() {
        let stamp = Date(timeIntervalSince1970: 100)
        #expect(SettingsViewLogicV2.archiveSubtitle(
            kindLabel: "Internet Archive", count: nil,
            lastFetchedAt: nil, lastFetchError: nil
        ).contains("Not loaded yet"))
        #expect(SettingsViewLogicV2.archiveSubtitle(
            kindLabel: "NASA API", count: 2,
            lastFetchedAt: stamp, lastFetchError: nil
        ) == "NASA API · 2 titles")
        #expect(SettingsViewLogicV2.archiveSubtitle(
            kindLabel: "NASA API", count: nil,
            lastFetchedAt: stamp, lastFetchError: "boom"
        ) == "NASA API · last load failed: boom")
    }

    @Test func suffixAndLiveSubtitleComposition() {
        #expect(SettingsViewLogicV2.playlistStateSuffix(
            authKindLabel: nil, vpnFragment: nil, isEnabled: true) == "")
        #expect(SettingsViewLogicV2.playlistStateSuffix(
            authKindLabel: "Username + password",
            vpnFragment: "VPN only · locked", isEnabled: false
        ) == " · Sign-in saved: Username + password · VPN only · locked · Off")

        #expect(SettingsViewLogicV2.vpnFragment(vpnOnly: false, vpnDetected: true, privateRelayOnly: false) == nil)
        #expect(SettingsViewLogicV2.vpnFragment(vpnOnly: true, vpnDetected: true, privateRelayOnly: false) == "VPN only · VPN connected")
        #expect(SettingsViewLogicV2.vpnFragment(vpnOnly: true, vpnDetected: false, privateRelayOnly: true) == "VPN only · locked (Private Relay only)")
        #expect(SettingsViewLogicV2.vpnFragment(vpnOnly: true, vpnDetected: false, privateRelayOnly: false) == "VPN only · locked")

        #expect(SettingsViewLogicV2.liveSubtitle(
            kindLabel: "Live TV", authKindLabel: nil, loadLabel: "Not loaded",
            vpnFragment: nil, isEnabled: true
        ) == "Live TV · No sign-in · Not loaded")
    }

    @Test func loadMissingMessageForms() {
        #expect(SettingsViewLogicV2.loadMissingMessage(loaded: 0, failed: [])
            == "Nothing to load — every switched-on source already has titles.")
        #expect(SettingsViewLogicV2.loadMissingMessage(loaded: 1, failed: [])
            == "Loaded 1 title.")
        #expect(SettingsViewLogicV2.loadMissingMessage(loaded: 2, failed: ["NASA: boom"])
            == "Loaded 2 titles. Failed: NASA: boom")
    }

    @Test func missingKnownAndFactory() {
        let missing = SettingsViewLogicV2.missingKnownEntries(existingIds: ["ia-feature", "nasa"])
        #expect(missing.count == KnownOnDemandSources.all.count - 2)
        #expect(!missing.contains { $0.id == "ia-feature" })

        let nasa = KnownOnDemandSources.all.first { $0.id == "nasa" }
        #expect(nasa != nil)
        guard let nasa else { return }
        let row = SettingsViewLogicV2.makeSourceV2(from: nasa)
        #expect(row.id == "nasa")
        #expect(row.type == .archive_api)
        #expect(row.isEnabled == true)
        #expect(row.seedQueries == nasa.seedQueries)
        #expect(row.lastFetchedAt == nil)
    }

    // MARK: - Watch provider groups (M9)

    private func directoryProvider(
        _ id: Int, _ name: String
    ) -> TmdbProviderV2 {
        TmdbProviderV2(
            providerId: id, providerName: name,
            logoPath: nil, displayPriority: nil)
    }

    @Test func watchProviderGroupsUnionDirectoryAndPrefs() {
        let directory = [
            directoryProvider(8, "Netflix"),
            directoryProvider(337, "Disney Plus"),
            directoryProvider(212, "Hoopla"),
        ]
        let prefs: [Int: ProviderPrefStateV2] = [
            8: ProviderPrefStateV2(
                name: "Netflix", isEnabled: false,
                lastSeenCategory: "Subscription"),
            212: ProviderPrefStateV2(
                name: "Hoopla", isEnabled: true,
                lastSeenCategory: "Free"),
            // Seen in a title, not in the directory:
            // it still lists, named by its pref row.
            999: ProviderPrefStateV2(
                name: "Obscure TV", isEnabled: true,
                lastSeenCategory: "Rent"),
        ]
        let groups = SettingsViewLogicV2.watchProviderGroups(
            directory: directory, prefs: prefs)
        #expect(groups.map(\.category) == [.free, .subscription, .rent, .other])
        let free = groups.first { $0.category == .free }
        #expect(free?.rows.map(\.name) == ["Hoopla"])
        #expect(free?.allOn == true)
        let subscription = groups.first { $0.category == .subscription }
        #expect(subscription?.rows.map(\.name) == ["Netflix"])
        #expect(subscription?.rows.first?.isEnabled == false)
        #expect(subscription?.allOn == false)
        let rent = groups.first { $0.category == .rent }
        #expect(rent?.rows.map(\.name) == ["Obscure TV"])
        // Disney Plus has no pref row: default ON, and
        // never seen → Other.
        let other = groups.first { $0.category == .other }
        #expect(other?.rows.map(\.name) == ["Disney Plus"])
        #expect(other?.rows.first?.isEnabled == true)
    }

    @Test func importedVideoGroupsGroupByPlaylist() {
        let t0 = Date(timeIntervalSince1970: 100)
        let t1 = Date(timeIntervalSince1970: 200)
        let single = ImportedVideoValueV2(
            platform: .vimeo, videoId: "9", title: "Solo",
            watchURL: "https://vimeo.com/9", importedAt: t1)
        let memberB = ImportedVideoValueV2(
            platform: .youtube, videoId: "b", title: "B",
            watchURL: "https://www.youtube.com/watch?v=b",
            playlistKey: "ytpl|PL1", playlistTitle: "My List", importedAt: t1)
        let memberA = ImportedVideoValueV2(
            platform: .youtube, videoId: "a", title: "A",
            watchURL: "https://www.youtube.com/watch?v=a",
            playlistKey: "ytpl|PL1", playlistTitle: "My List", importedAt: t0)
        let groups = SettingsViewLogicV2.importedVideoGroups([single, memberB, memberA])
        #expect(groups.map(\.group) == ["My List", "Single videos"])
        #expect(groups.first?.playlistKey == "ytpl|PL1")
        #expect(groups.first?.videos.map(\.videoId) == ["a", "b"])
        #expect(groups.last?.playlistKey == nil)
    }

    @Test func watchProviderGroupsSortRowsByNameWithinCategory() {
        let directory = [
            directoryProvider(2, "Zulu Stream"),
            directoryProvider(1, "Alpha Stream"),
        ]
        let prefs: [Int: ProviderPrefStateV2] = [
            1: ProviderPrefStateV2(
                name: "Alpha Stream", isEnabled: true,
                lastSeenCategory: "Free with ads"),
            2: ProviderPrefStateV2(
                name: "Zulu Stream", isEnabled: false,
                lastSeenCategory: "Ads"),
        ]
        let groups = SettingsViewLogicV2.watchProviderGroups(
            directory: directory, prefs: prefs)
        // The legacy stored string "Free with ads"
        // canonicalises to Ads, like "Ads" itself.
        #expect(groups.map(\.category) == [.ads])
        #expect(groups.first?.rows.map(\.name) == ["Alpha Stream", "Zulu Stream"])
        #expect(groups.first?.allOn == false)
    }
    @Test func loadedButEmptyNeedsBothCountsAndAStamp() {
        let stamp = Date()
        #expect(SettingsViewLogicV2.isLoadedButEmpty(
            kind: .both, lastFetchedAt: stamp, channelCount: 0, titleCount: 0))
        #expect(!SettingsViewLogicV2.isLoadedButEmpty(
            kind: .both, lastFetchedAt: stamp, channelCount: 5, titleCount: 0))
        #expect(!SettingsViewLogicV2.isLoadedButEmpty(
            kind: .both, lastFetchedAt: stamp, channelCount: nil, titleCount: 0))
        #expect(!SettingsViewLogicV2.isLoadedButEmpty(
            kind: .live, lastFetchedAt: nil, channelCount: 0, titleCount: nil))
        #expect(SettingsViewLogicV2.isLoadedButEmpty(
            kind: .vod, lastFetchedAt: stamp, channelCount: nil, titleCount: 0))
    }
}
