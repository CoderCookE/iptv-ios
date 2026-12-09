// PlayerModelRefusalTests.swift
//
// Milestone 7 of the rebuild (docs/REBUILD.md B.5):
// the four v2 player models' refusal layer — the
// plays that must end before any player, proxy
// session or drawable exists, worded plainly. These
// paths are the ones a user hits with a locked or
// emptied source, and they are exercised here without
// touching the network or a real stream: every case
// returns from play() before the proxy starts.

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

@Suite(.serialized)
@MainActor
struct PlayerModelRefusalTests {

    private func makeService() throws -> PlaybackService {
        PlaybackService(container: try RebuildSchema.makeContainer(inMemory: true))
    }

    // MARK: - Live AVPlayer

    @Test func liveAvPlayerRefusesVpnOnlyChannelWithoutVpn() async throws {
        let model = LivePlayerModelV2(service: try makeService())
        let data = ChannelPlayDataV2(
            channelKey: "panel|abc", channelName: "ABC", playlistSlug: "panel",
            vpnOnly: true,
            origins: [StreamOrigin(url: "https://edge.example/abc.m3u8")])
        await model.play(data: data, vpnDetected: false)
        #expect(model.errorMessage == VpnMonitor.vpnRestrictedMessage)
        #expect(model.player == nil)
        #expect(model.isActive == false)
        #expect(model.currentTitle == nil)
    }

    @Test func liveAvPlayerRefusesChannelWithNoOrigins() async throws {
        let model = LivePlayerModelV2(service: try makeService())
        await model.play(data: ChannelPlayDataV2(channelName: "ABC"), vpnDetected: true)
        #expect(model.errorMessage == "This channel has no stream address saved.")
        #expect(model.player == nil)
    }

    // MARK: - Film AVPlayer

    @Test func filmAvPlayerRefusalNamesTheReason() async throws {
        let service = try makeService()

        // Every stored source VPN-locked: the VPN
        // message, not the switched-off one.
        let lockedModel = FilmPlayerModelV2(service: service)
        var locked = FilmPlayDataV2(filmKey: "vod|vault|2001", title: "Vault")
        locked.storedSourceCount = 1
        locked.allSourcesVpnLocked = true
        await lockedModel.play(
            data: locked, resumeFrom: nil, enabledSetProvided: true)
        #expect(lockedModel.errorMessage == VpnMonitor.vpnRestrictedMessage)

        // Stored sources exist, a real enabled set was
        // applied, none survived: switched off.
        let offModel = FilmPlayerModelV2(service: service)
        var off = FilmPlayDataV2(filmKey: "vod|dune|2021", title: "Dune")
        off.storedSourceCount = 3
        await offModel.play(
            data: off, resumeFrom: nil, enabledSetProvided: true)
        #expect(offModel.errorMessage
            == "This title's sources are all switched off in Settings → On Demand sources.")
        // The refusal is a diagnostic record too (v1's
        // rule): the sheet's Details can show it.
        #expect(offModel.diagnostic?.steps.contains(
            where: { $0.label == "Play refused — no source to try" }) == true)

        // Nothing stored at all: no playable file.
        let emptyModel = FilmPlayerModelV2(service: service)
        await emptyModel.play(
            data: FilmPlayDataV2(filmKey: "vod|none|0", title: "None"),
            resumeFrom: nil, enabledSetProvided: true)
        #expect(emptyModel.errorMessage == "This title has no playable file saved.")

        // No enabled set could be read (nil at the
        // fetch): "switched off" must NOT be claimed —
        // every source was tried and the film simply
        // has none playable stored.
        let unreadModel = FilmPlayerModelV2(service: service)
        var unread = FilmPlayDataV2(filmKey: "vod|dune|2021", title: "Dune")
        unread.storedSourceCount = 3
        await unreadModel.play(
            data: unread, resumeFrom: nil, enabledSetProvided: false)
        #expect(unreadModel.errorMessage == "This title has no playable file saved.")
    }

    // MARK: - VLC film

    @Test func vlcFilmRefusesWhenNoSourceRoutesToVlc() async throws {
        let model = VlcFilmPlayerModelV2(service: try makeService())
        var data = FilmPlayDataV2(filmKey: "vod|dune|2021", title: "Dune")
        data.sources = [FilmPlaySourceV2(
            url: "https://cdn.example/dune.mp4", format: "mp4",
            sourceSlug: "panel", referer: "", userAgent: "",
            authorization: "", engine: .avPlayer)]
        await model.play(data: data, resumeFrom: nil)
        #expect(model.errorMessage
            == "None of this title's VLC sources can be tried — they are switched off or need a VPN.")
        #expect(model.isPlaying == false)
        #expect(model.diagnostic?.steps.contains(
            where: { $0.label == "Play refused — no VLC source to try" }) == true)
    }

    // MARK: - VLC live

    @Test func vlcLiveRefusesVpnOnlyChannelWithoutVpn() async throws {
        let model = VlcLivePlayerModelV2(service: try makeService())
        let data = ChannelPlayDataV2(
            channelKey: "panel|ts", channelName: "TS Channel", playlistSlug: "panel",
            vpnOnly: true,
            origins: [StreamOrigin(url: "https://edge.example/stream.ts")])
        await model.play(data: data, vpnDetected: false)
        #expect(model.errorMessage == VpnMonitor.vpnRestrictedMessage)
        #expect(model.isPlaying == false)
    }

    @Test func vlcLiveRefusesChannelWithNoOrigins() async throws {
        let model = VlcLivePlayerModelV2(service: try makeService())
        await model.play(data: ChannelPlayDataV2(channelName: "ABC"), vpnDetected: true)
        #expect(model.errorMessage == "This channel has no stream address saved.")
    }
}
