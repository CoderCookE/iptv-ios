// PlaylistHeaderOverridesTests.swift
//
// Per-playlist Referer / User-Agent overrides (Eric's
// decision, Dec 10, 2026). Pins THE precedence rule
// (PlaylistHeaderOverrides, SharedTypes.swift) and its
// play-time application in PlaybackService:
//
//   - a non-empty manual override wins over the headers
//     the playlist file supplied, each field independently;
//   - empty (or whitespace-only) leaves the stored headers
//     and a fetch's default User-Agent untouched;
//   - live origins take their channel's playlist overrides;
//   - film sources take EACH SOURCE'S OWN playlist
//     overrides, and a slug naming no playlist (Archive /
//     API) keeps its stored headers;
//   - stored rows are never rewritten — resolution is
//     play-time only, so clearing needs no re-ingest.

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

@Suite(.serialized)
struct PlaylistHeaderOverridesTests {

    // MARK: - The precedence rule, purely

    @Test func overrideWinsOverPlaylistHeaders() {
        let overrides = PlaylistHeaderOverrides(
            referer: "https://manual.example/", userAgent: "Manual/2.0")
        let resolved = overrides.resolved(
            playlistReferer: "https://file.example/", playlistUserAgent: "File/1.0")
        #expect(resolved.referer == "https://manual.example/")
        #expect(resolved.userAgent == "Manual/2.0")
    }

    @Test func fieldsOverrideIndependently() {
        let refererOnly = PlaylistHeaderOverrides(referer: "https://manual.example/")
        let a = refererOnly.resolved(
            playlistReferer: "https://file.example/", playlistUserAgent: "File/1.0")
        #expect(a.referer == "https://manual.example/")
        #expect(a.userAgent == "File/1.0")

        let agentOnly = PlaylistHeaderOverrides(userAgent: "Manual/2.0")
        let b = agentOnly.resolved(
            playlistReferer: "https://file.example/", playlistUserAgent: "File/1.0")
        #expect(b.referer == "https://file.example/")
        #expect(b.userAgent == "Manual/2.0")
    }

    @Test func emptyAndWhitespaceLeaveHeadersUntouched() {
        let none = PlaylistHeaderOverrides.none.resolved(
            playlistReferer: "https://file.example/", playlistUserAgent: "File/1.0")
        #expect(none.referer == "https://file.example/")
        #expect(none.userAgent == "File/1.0")

        let blank = PlaylistHeaderOverrides(referer: "  \n ", userAgent: "   ")
        #expect(blank.isEmpty)
        let resolved = blank.resolved(
            playlistReferer: "https://file.example/", playlistUserAgent: "File/1.0")
        #expect(resolved.referer == "https://file.example/")
        #expect(resolved.userAgent == "File/1.0")
    }

    @Test func overridesAreTrimmed() {
        let overrides = PlaylistHeaderOverrides(
            referer: "  https://manual.example/ \n", userAgent: " Manual/2.0 ")
        #expect(overrides.referer == "https://manual.example/")
        #expect(overrides.userAgent == "Manual/2.0")
    }

    @Test func applyToRequestReplacesOnlySetFields() throws {
        let url = try #require(URL(string: "https://host.example/list.m3u"))
        var request = URLRequest(url: url)
        request.setValue("IPTV-iOS/1.0", forHTTPHeaderField: "User-Agent")
        PlaylistHeaderOverrides(referer: "https://manual.example/").apply(to: &request)
        #expect(request.value(forHTTPHeaderField: "Referer") == "https://manual.example/")
        // The fetch's own default survives an empty override.
        #expect(request.value(forHTTPHeaderField: "User-Agent") == "IPTV-iOS/1.0")

        PlaylistHeaderOverrides(userAgent: "Manual/2.0").apply(to: &request)
        #expect(request.value(forHTTPHeaderField: "User-Agent") == "Manual/2.0")
        #expect(request.value(forHTTPHeaderField: "Referer") == "https://manual.example/")
    }

    // MARK: - Live playback resolution

    @Test func channelOriginsTakePlaylistOverrides() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        context.insert(PlaylistV2(
            slug: "gated", name: "Gated", url: "https://gated.example/list.m3u",
            kind: .live, userAgentOverride: "Manual/2.0"))
        context.insert(ChannelV2(
            key: "gated|abc", playlistSlug: "gated", name: "ABC",
            primaryStreamURL: "https://edge.example/abc.m3u8"))
        context.insert(ChannelOriginV2(
            channelKey: "gated|abc", url: "https://edge.example/abc.m3u8",
            referer: "https://file.example/", userAgent: "File/1.0", rank: 0))
        context.insert(ChannelOriginV2(
            channelKey: "gated|abc", url: "https://edge2.example/abc.m3u8", rank: 1))
        try context.save()

        let service = PlaybackService(container: container)
        let data = await service.channelPlayData(channelKey: "gated|abc")
        // User-Agent overridden on every origin; the file's
        // Referer stands where it had one.
        #expect(data.origins.map(\.userAgent) == ["Manual/2.0", "Manual/2.0"])
        #expect(data.origins.map(\.referer) == ["https://file.example/", ""])

        // The stored rows still say what the file said.
        let stored = try context.fetch(FetchDescriptor<ChannelOriginV2>(
            sortBy: [SortDescriptor(\.rank)]))
        #expect(stored.first?.userAgent == "File/1.0")
        #expect(stored.first?.referer == "https://file.example/")
    }

    @Test func channelWithoutOverridesPlaysAsBefore() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        context.insert(PlaylistV2(
            slug: "plain", name: "Plain", url: "https://plain.example/list.m3u",
            kind: .live, refererOverride: "   "))
        context.insert(ChannelV2(
            key: "plain|abc", playlistSlug: "plain", name: "ABC",
            primaryStreamURL: "https://edge.example/abc.m3u8"))
        context.insert(ChannelOriginV2(
            channelKey: "plain|abc", url: "https://edge.example/abc.m3u8",
            referer: "https://file.example/", userAgent: "File/1.0", rank: 0))
        try context.save()

        let service = PlaybackService(container: container)
        let data = await service.channelPlayData(channelKey: "plain|abc")
        #expect(data.origins.first?.referer == "https://file.example/")
        #expect(data.origins.first?.userAgent == "File/1.0")
    }

    // MARK: - Film playback resolution

    @Test func filmSourcesTakeTheirOwnPlaylistOverrides() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        context.insert(PlaylistV2(
            slug: "gated", name: "Gated", url: "https://gated.example/list.m3u",
            kind: .vod, refererOverride: "https://manual.example/",
            userAgentOverride: "Manual/2.0"))
        context.insert(PlaylistV2(
            slug: "plain", name: "Plain", url: "https://plain.example/list.m3u",
            kind: .vod))
        context.insert(FilmV2(
            key: "vod|dune|2021", title: "Dune", year: 2021, kind: "movies"))
        context.insert(FilmSourceV2(
            filmKey: "vod|dune|2021", url: "https://gated.example/dune.mp4",
            format: "mp4", sourceSlug: "gated",
            userAgent: "File/1.0", referer: "https://file.example/",
            rank: 0, engineRaw: "avPlayer"))
        context.insert(FilmSourceV2(
            filmKey: "vod|dune|2021", url: "https://plain.example/dune.mp4",
            format: "mp4", sourceSlug: "plain",
            userAgent: "Plain/1.0", referer: "",
            rank: 1, engineRaw: "avPlayer"))
        // An Archive / API slug names no playlist: untouched.
        context.insert(FilmSourceV2(
            filmKey: "vod|dune|2021", url: "https://ia.example/dune.mp4",
            format: "mp4", sourceSlug: "ia-1",
            userAgent: "", referer: "",
            rank: 2, engineRaw: "avPlayer"))
        try context.save()

        let service = PlaybackService(container: container)
        let data = await service.filmPlayData(
            filmKey: "vod|dune|2021", enabledSourceIds: nil, vpnDetected: false)
        #expect(data.sources.map(\.userAgent) == ["Manual/2.0", "Plain/1.0", ""])
        #expect(data.sources.map(\.referer) == ["https://manual.example/", "", ""])
        // The proxy origin carries the resolved pair.
        #expect(data.sources.first?.streamOrigin.userAgent == "Manual/2.0")
    }
}
