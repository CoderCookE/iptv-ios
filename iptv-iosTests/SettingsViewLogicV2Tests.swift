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
}
