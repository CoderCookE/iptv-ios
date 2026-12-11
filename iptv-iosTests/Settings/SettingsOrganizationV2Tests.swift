// SettingsOrganizationV2Tests.swift
//
// M11d of the rebuild (docs/REBUILD.md B.7): the
// Settings redesign's shared logic, pinned from the
// iOS test target —
//
//   - the inventory: five sections in order, every
//     inventoried item exactly once, no section empty,
//     the iOS-only items the recorded cuts and no more;
//   - at-a-glance status: attention outranks
//     not-loaded, a nil count is never a zero, a
//     VOD-only source never shows channels, a failure
//     after a success still reads as a failure, and
//     the Data line names the TMDB key's presence only;
//   - display redaction: a playlist address's sign-in
//     query values and userinfo password never reach a
//     screen, harmless parameters stay;
//   - config-from-a-URL: scheme filling (LAN http,
//     else https), explicit schemes honoured and
//     non-http refused, the one config shape decoded,
//     empty / oversized / wrong documents refused with
//     their own errors;
//   - the filters the controls unlocked: country
//     mapping including "xx", only-guide-data, the film
//     toggles field for field, rail switches over held
//     rails;
//   - header-override editing: the dirty check both
//     editors use (trimmed, whitespace-only is empty,
//     fields independent).

import Foundation
import Testing
@testable import iptv_ios

@Suite(.serialized)
struct SettingsOrganizationV2Tests {

    @Test func fiveSectionsInOrderAndNothingInventoriedTwice() {
        #expect(SettingsAreaV2.allCases
            == [.sources, .profile, .playback, .data, .about])
        #expect(SettingsAreaV2.allCases.map(\.title)
            == ["Sources", "Profile", "Playback", "Data", "About"])
        let ids = SettingsOrganizationV2.inventory.map(\.id)
        #expect(Set(ids).count == ids.count)
        for area in SettingsAreaV2.allCases {
            #expect(!SettingsOrganizationV2.items(in: area).isEmpty)
        }
        // The old list's sections, each accounted for.
        for expected in [
            "livePlaylists", "onDemandPlaylists", "archiveAndApiSources",
            "missingTitles", "notImportedKnownSources", "sampleSources",
            "importedVideos", "profileSwitching", "guideCountry",
            "genreRails", "decadeRails", "curatedTmdbLists",
            "watchProviders", "recentlyWatched", "vpnStatus", "proxyLog",
            "configImportFile", "configImportURL", "configExport",
            "iCloudSync", "tmdbKey", "tmdbCache", "versionAndMilestone",
        ] {
            #expect(ids.contains(expected), "missing \(expected)")
        }
        // iOS-only is the recorded cuts, not drift: no TV
        // imported player, no TV TMDB rails, no Files app.
        let iosOnly = Set(SettingsOrganizationV2.inventory
            .filter { $0.platforms == .iOSOnly }.map(\.id))
        #expect(iosOnly == [
            "importedVideos", "importedVideosRail", "tmdbRailToggles",
            "curatedTmdbLists", "configImportFile", "configExport",
        ])
        // Config import is Data (and reachable from
        // Sources), the proxy log is Playback, imported
        // videos manage like a source.
        func area(_ id: String) -> SettingsAreaV2? {
            SettingsOrganizationV2.inventory.first { $0.id == id }?.area
        }
        #expect(area("configImportURL") == .data)
        #expect(area("proxyLog") == .playback)
        #expect(area("importedVideos") == .sources)
        #expect(area("watchProviders") == .profile)
    }

    @Test func statusLinesSayTheThingToFixFirst() {
        #expect(SettingsStatusLogicV2.sourcesSubtitle(
            total: 0, on: 0, failed: 0, notLoaded: 0) == "No sources yet")
        #expect(SettingsStatusLogicV2.sourcesSubtitle(
            total: 5, on: 4, failed: 0, notLoaded: 0) == "5 sources · 4 on")
        #expect(SettingsStatusLogicV2.sourcesSubtitle(
            total: 5, on: 4, failed: 1, notLoaded: 2)
            == "5 sources · 4 on · 1 needs attention")
        #expect(SettingsStatusLogicV2.sourcesSubtitle(
            total: 1, on: 1, failed: 0, notLoaded: 1)
            == "1 source · 1 on · 1 not loaded yet")
        #expect(SettingsStatusLogicV2.profileSubtitle(
            activeName: "Eric", profileCount: 1) == "Eric")
        #expect(SettingsStatusLogicV2.profileSubtitle(
            activeName: "Eric", profileCount: 3) == "Eric · 3 profiles")
        // Presence only — there is no parameter a key
        // value could even arrive through.
        #expect(SettingsStatusLogicV2.dataSubtitle(
            iCloudAvailable: true, tmdbKeySaved: false)
            == "iCloud sync on · No TMDB key")
        #expect(SettingsStatusLogicV2.playbackSubtitle(proxyEntries: 0)
            .contains("empty"))
    }

    @Test func countsNeverInventAZeroOrTheWrongHalf() {
        #expect(SettingsStatusLogicV2.countsText(
            isLive: true, isVod: false, channels: nil, titles: nil) == nil)
        #expect(SettingsStatusLogicV2.countsText(
            isLive: false, isVod: true, channels: 0, titles: 42) == "42 titles")
        #expect(SettingsStatusLogicV2.countsText(
            isLive: true, isVod: true, channels: 1, titles: 1)
            == "1 channel · 1 title")
        #expect(SettingsStatusLogicV2.countsText(
            isLive: true, isVod: false, channels: 0, titles: nil) == "0 channels")
    }

    @Test func loadStateKeepsFailuresVisible() {
        let then = Date(timeIntervalSince1970: 1_700_000_000)
        #expect(SettingsStatusLogicV2.loadStateText(
            lastFetchedAt: nil, lastFetchError: nil) == "Not loaded yet")
        #expect(SettingsStatusLogicV2.loadStateText(
            lastFetchedAt: nil, lastFetchError: "HTTP 403")
            == "Could not load: HTTP 403")
        // Loaded once, failed since: still a failure.
        #expect(SettingsStatusLogicV2.loadStateText(
            lastFetchedAt: then, lastFetchError: "HTTP 403")
            == "Last load failed: HTTP 403")
        #expect(SettingsStatusLogicV2.loadStateText(
            lastFetchedAt: then, lastFetchError: nil) == nil)
        #expect(SettingsStatusLogicV2.storageText(bytes: nil) == "Not measured yet")
        #expect(SettingsStatusLogicV2.storageText(bytes: 0) == "Not measured yet")
        #expect(!SettingsStatusLogicV2.storageText(bytes: 5_000_000).isEmpty)
    }

    @Test func displayURLRedactsSignInsAndKeepsTheRest() {
        let xtream = SettingsStatusLogicV2.displayURL(
            "http://panel.example/get.php?username=eric&password=hunter2&type=m3u_plus")
        #expect(!xtream.contains("hunter2"))
        #expect(xtream.contains("panel.example/get.php"))
        #expect(xtream.contains("type=m3u_plus"))
        let tokened = SettingsStatusLogicV2.displayURL(
            "https://host.example/list.m3u?token=abc123&country=us")
        #expect(!tokened.contains("abc123"))
        #expect(tokened.contains("country=us"))
        let userinfo = SettingsStatusLogicV2.displayURL(
            "https://eric:hunter2@host.example/list.m3u")
        #expect(!userinfo.contains("hunter2"))
        // Nothing sensitive: unchanged in substance.
        #expect(SettingsStatusLogicV2.displayURL(
            "https://host.example/list.m3u") == "https://host.example/list.m3u")
        // Not an address at all: shown as stored.
        #expect(SettingsStatusLogicV2.displayURL("not a url") == "not a url")
    }

    // MARK: - Config from a URL

    @Test func configAddressSchemeFilling() throws {
        // LAN reads as http; a public name as https.
        #expect(try ConfigURLImportV2.validatedURL(
            "192.168.1.20:8000/playlists.json").absoluteString
            == "http://192.168.1.20:8000/playlists.json")
        #expect(try ConfigURLImportV2.validatedURL(
            "mac.local:8000/playlists.json").scheme == "http")
        #expect(try ConfigURLImportV2.validatedURL(
            "example.com/playlists.json").scheme == "https")
        // An explicit scheme is honoured, whitespace trimmed.
        #expect(try ConfigURLImportV2.validatedURL(
            "  http://example.com/p.json ").scheme == "http")
        #expect(throws: ConfigURLImportV2.Failure.unsupportedScheme("ftp")) {
            try ConfigURLImportV2.validatedURL("ftp://example.com/p.json")
        }
        #expect(throws: ConfigURLImportV2.Failure.invalidAddress) {
            try ConfigURLImportV2.validatedURL("   ")
        }
        #expect(throws: ConfigURLImportV2.Failure.invalidAddress) {
            try ConfigURLImportV2.validatedURL("two words")
        }
    }

    @Test func configDecodeIsTheOneFormat() throws {
        let good = """
        {"version":2,"playlists":[{"id":"a","name":"A",
        "url":"https://h.example/a.m3u","kind":"live"}],
        "onDemandSources":[]}
        """
        let config = try ConfigURLImportV2.decode(Data(good.utf8))
        #expect(config.playlists.count == 1)
        #expect(config.playlists.first?.id == "a")
        #expect(throws: ConfigURLImportV2.Failure.emptyConfig) {
            try ConfigURLImportV2.decode(
                Data(#"{"version":2,"playlists":[],"onDemandSources":[]}"#.utf8))
        }
        // A playlist file or a web page is not a config.
        #expect(throws: ConfigURLImportV2.Failure.notAConfig) {
            try ConfigURLImportV2.decode(Data("#EXTM3U\n#EXTINF:-1,CNN\n".utf8))
        }
        #expect(throws: ConfigURLImportV2.Failure.tooLarge) {
            try ConfigURLImportV2.decode(
                Data(count: ConfigURLImportV2.maxBytes + 1))
        }
        // Sources alone are a real config.
        let sourcesOnly = """
        {"version":2,"playlists":[],"onDemandSources":[
        {"id":"ia","type":"archive_collection","name":"IA"}]}
        """
        #expect(try ConfigURLImportV2.decode(Data(sourcesOnly.utf8))
            .onDemandSources?.count == 1)
    }

    // MARK: - The unlocked filters

    @Test func guideFilterAppliesCountryAndOnlyGuideData() {
        let us = TVGuideFilterLogic.filter(
            slugs: ["p"], defaultCountry: "us", onlyGuideData: true)
        #expect(us.country == "us")
        #expect(us.onlyGuideData)
        // The iPhone mapping, exactly: "" is all, "xx" is
        // the stored empty country.
        #expect(TVGuideFilterLogic.filter(
            slugs: ["p"], defaultCountry: "").country == nil)
        #expect(TVGuideFilterLogic.filter(
            slugs: ["p"], defaultCountry: "xx").country == "")
        // Channels with no playable address stay hidden
        // whatever the titles switch says.
        #expect(us.hideUnplayable)
    }

    @Test func filmFilterAppliesTheTogglesFieldForField() {
        let filter = TVFilmFilterLogic.filter(
            sourceIds: ["v"], mode: "movies", adultVisible: false,
            hideUnplayable: false, hideWebmOnly: true, localOnly: true)
        #expect(!filter.hideUnplayable)
        #expect(filter.hideWebmOnly)
        #expect(filter.localOnly)
        // Defaults are the iPhone defaults.
        let plain = TVFilmFilterLogic.filter(
            sourceIds: ["v"], mode: "tv", adultVisible: true)
        #expect(plain.hideUnplayable)
        #expect(!plain.hideWebmOnly)
        #expect(!plain.localOnly)
        // Any toggle moves the signature, so the tab's
        // catalog key reloads under the new state.
        #expect(filter.signature != TVFilmFilterLogic.filter(
            sourceIds: ["v"], mode: "movies", adultVisible: false).signature)
    }

    @Test func railSwitchesOverHeldRails() {
        let rails = ["Action", "Comedy", "Drama"].map {
            TVFilmRail(id: $0, title: $0, rows: [], totalCount: 3)
        }
        #expect(TVRailVisibilityLogic.shown(
            rails, masterOn: true, hiddenRaw: "").count == 3)
        #expect(TVRailVisibilityLogic.shown(
            rails, masterOn: false, hiddenRaw: "").isEmpty)
        let hidden = HiddenRailSet.encode(["Comedy"])
        #expect(TVRailVisibilityLogic.shown(
            rails, masterOn: true, hiddenRaw: hidden).map(\.id)
            == ["Action", "Drama"])
        // A hidden id with no rail hides nothing else.
        #expect(TVRailVisibilityLogic.shown(
            rails, masterOn: true,
            hiddenRaw: HiddenRailSet.encode(["Horror"])).count == 3)
    }

    @Test func headerEditorDirtyRules() {
        // The comparison both editors save on: trimmed,
        // whitespace-only is empty, fields independent.
        let saved = PlaylistHeaderOverrides(
            referer: "https://example.com/", userAgent: "")
        #expect(PlaylistHeaderOverrides(
            referer: "  https://example.com/  ", userAgent: "   ") == saved)
        #expect(PlaylistHeaderOverrides(
            referer: "https://example.com/", userAgent: "Mozilla/5.0") != saved)
        #expect(PlaylistHeaderOverrides(referer: "", userAgent: "").isEmpty)
        // One field set never disturbs the other at play time.
        let resolved = saved.resolved(
            playlistReferer: "https://playlist.example/",
            playlistUserAgent: "PlaylistAgent/1")
        #expect(resolved.referer == "https://example.com/")
        #expect(resolved.userAgent == "PlaylistAgent/1")
    }
}
