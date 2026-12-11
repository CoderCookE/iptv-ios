// PlaybackServiceTests.swift
//
// Milestone 7 of the rebuild (docs/REBUILD.md B.5):
// the playback store seam. Pins the play-data rules
// the player models inherit: origins as records in
// rank order (no JSON), the playlist's VPN-only flag
// riding along, film sources filtered to switched-on
// and not VPN-locked, the routing table's verdict per
// source, and the resume / recently-watched writes
// landing as v2 rows with scalar display fields.

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

@Suite(.serialized)
struct PlaybackServiceTests {

    private func makeContainer() throws -> ModelContainer {
        try RebuildSchema.makeContainer(inMemory: true)
    }

    // MARK: - Channels

    @Test func channelPlayDataCarriesOriginsInRankOrder() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        context.insert(PlaylistV2(
            slug: "panel", name: "Panel", url: "https://panel.example/get.php",
            kind: .both, vpnOnly: true))
        context.insert(ChannelV2(
            key: "panel|abc", playlistSlug: "panel", name: "ABC",
            primaryStreamURL: "https://edge.example/abc.m3u8"))
        // Inserted out of order on purpose: the fetch
        // sorts by rank.
        context.insert(ChannelOriginV2(
            channelKey: "panel|abc", url: "https://edge2.example/abc.m3u8", rank: 1))
        context.insert(ChannelOriginV2(
            channelKey: "panel|abc", url: "https://edge.example/abc.m3u8",
            referer: "https://tvnow.example/", userAgent: "Agent/1.0", rank: 0))
        try context.save()

        let service = PlaybackService(container: container)
        let data = await service.channelPlayData(channelKey: "panel|abc")
        #expect(data.channelName == "ABC")
        #expect(data.playlistSlug == "panel")
        #expect(data.vpnOnly == true)
        #expect(data.origins.map(\.url) == [
            "https://edge.example/abc.m3u8",
            "https://edge2.example/abc.m3u8",
        ])
        #expect(data.origins.first?.referer == "https://tvnow.example/")
        #expect(data.origins.first?.userAgent == "Agent/1.0")
        // No auth on the playlist: the resolved header
        // is empty, never a stored value (B.8.2).
        #expect(data.origins.first?.authorization == "")
    }

    @Test func channelPlayDataForUnknownKeyIsEmpty() async throws {
        let container = try makeContainer()
        let service = PlaybackService(container: container)
        let data = await service.channelPlayData(channelKey: "nope|missing")
        #expect(data.origins.isEmpty)
        #expect(data.channelName.isEmpty)
    }

    // MARK: - Films

    private func seedFilm(_ context: ModelContext) {
        context.insert(PlaylistV2(
            slug: "panel", name: "Panel", url: "https://panel.example/get.php", kind: .both))
        context.insert(FilmV2(
            key: "vod|dune|2021", title: "Dune", year: 2021, kind: "movies"))
        context.insert(FilmSourceV2(
            filmKey: "vod|dune|2021", url: "https://cdn.example/dune.mp4",
            format: "mp4", sourceSlug: "panel", rank: 0, engineRaw: "avPlayer"))
        context.insert(FilmSourceV2(
            filmKey: "vod|dune|2021", url: "https://cdn.example/dune.mkv",
            format: "mkv", sourceSlug: "panel", rank: 5, engineRaw: "vlc"))
        context.insert(FilmSourceV2(
            filmKey: "vod|dune|2021", url: "https://other.example/dune.mp4",
            format: "mp4", sourceSlug: "off", rank: 1, engineRaw: "avPlayer"))
        context.insert(FilmSourceV2(
            filmKey: "vod|dune|2021", url: "https://ia.example/dune.webm",
            format: "webm", sourceSlug: "ia-1", rank: 3, engineRaw: "vlc"))
    }

    @Test func filmPlayDataFiltersToEnabledSourcesAndRoutesEach() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        seedFilm(context)
        try context.save()

        let service = PlaybackService(container: container)
        let data = await service.filmPlayData(
            filmKey: "vod|dune|2021",
            enabledSourceIds: ["panel", "ia-1"],
            vpnDetected: false)
        #expect(data.title == "Dune")
        #expect(data.storedSourceCount == 4)
        // Rank order, the switched-off source gone.
        #expect(data.sources.map(\.url) == [
            "https://cdn.example/dune.mp4",
            "https://ia.example/dune.webm",
            "https://cdn.example/dune.mkv",
        ])
        #expect(data.sources.map(\.engine) == [.avPlayer, .vlc, .vlc])
        #expect(data.allSourcesVpnLocked == false)
    }

    @Test func filmPlayDataWithNilEnabledSetTriesEverything() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        seedFilm(context)
        try context.save()

        let service = PlaybackService(container: container)
        let data = await service.filmPlayData(
            filmKey: "vod|dune|2021", enabledSourceIds: nil, vpnDetected: false)
        #expect(data.sources.count == 4)
    }

    @Test func filmPlayDataExcludesVpnLockedSourcesUntilVpnDetected() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        context.insert(PlaylistV2(
            slug: "locked", name: "Locked", url: "https://locked.example/get.php",
            kind: .vod, vpnOnly: true))
        context.insert(FilmV2(
            key: "vod|vault|2001", title: "Vault", year: 2001, kind: "movies"))
        context.insert(FilmSourceV2(
            filmKey: "vod|vault|2001", url: "https://locked.example/vault.mp4",
            format: "mp4", sourceSlug: "locked", rank: 0, engineRaw: "avPlayer"))
        try context.save()

        let service = PlaybackService(container: container)
        let locked = await service.filmPlayData(
            filmKey: "vod|vault|2001", enabledSourceIds: nil, vpnDetected: false)
        #expect(locked.sources.isEmpty)
        #expect(locked.allSourcesVpnLocked == true)

        let open = await service.filmPlayData(
            filmKey: "vod|vault|2001", enabledSourceIds: nil, vpnDetected: true)
        #expect(open.sources.count == 1)
        #expect(open.allSourcesVpnLocked == false)
    }

    @Test func filmPlayDataRoutesExtensionlessXtreamMovieToAVPlayer() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        context.insert(FilmV2(
            key: "vod|panel film|0", title: "Panel Film", year: 0, kind: "movies"))
        context.insert(FilmSourceV2(
            filmKey: "vod|panel film|0",
            url: "http://panel.example/movie/user/pass/12345",
            format: "other", sourceSlug: "panel", rank: 6, engineRaw: "avPlayer"))
        try context.save()

        let service = PlaybackService(container: container)
        let data = await service.filmPlayData(
            filmKey: "vod|panel film|0", enabledSourceIds: nil, vpnDetected: false)
        #expect(data.sources.first?.engine == .avPlayer)
    }

    // MARK: - Resume + recently watched
    // A named profile, never the active id in shared
    // UserDefaults a parallel suite may move between
    // calls (Dec 11, 2026 CI race).

    @Test func resumeRoundTripsWithScalarDisplayFields() async throws {
        let container = try makeContainer()
        let service = PlaybackService(container: container)

        let empty = await service.resumePosition(forKey: "vod|dune|2021", profileId: "p1")
        #expect(empty.positionSeconds == nil)

        _ = await service.saveResume(
            key: "vod|dune|2021", positionSeconds: 300, durationSeconds: 900,
            title: "Dune", year: 2021, posterURL: "https://img.example/d.jpg",
            group: "Movies", profileId: "p1")
        let saved = await service.resumePosition(forKey: "vod|dune|2021", profileId: "p1")
        #expect(saved.positionSeconds == 300)
        #expect(saved.durationSeconds == 900)

        // The display record is scalars on the row
        // (B.8.9) — Continue Watching renders from it.
        let context = ModelContext(container)
        let rows = try context.fetch(FetchDescriptor<ResumePositionV2>())
        #expect(rows.count == 1)
        #expect(rows.first?.title == "Dune")
        #expect(rows.first?.year == 2021)
        #expect(rows.first?.posterURL == "https://img.example/d.jpg")

        // An upsert moves the one row, never a second.
        _ = await service.saveResume(
            key: "vod|dune|2021", positionSeconds: 450, durationSeconds: 900,
            title: "Dune", year: 2021, posterURL: "https://img.example/d.jpg",
            group: "Movies", profileId: "p1")
        let moved = await service.resumePosition(forKey: "vod|dune|2021", profileId: "p1")
        #expect(moved.positionSeconds == 450)
        #expect(try context.fetchCount(FetchDescriptor<ResumePositionV2>()) == 1)

        _ = await service.deleteResume(forKey: "vod|dune|2021", profileId: "p1")
        let gone = await service.resumePosition(forKey: "vod|dune|2021", profileId: "p1")
        #expect(gone.positionSeconds == nil)
    }

    @Test func recentlyWatchedUpsertsOneRow() async throws {
        let container = try makeContainer()
        let service = PlaybackService(container: container)
        _ = await service.recordRecentlyWatched(key: "panel|abc", name: "ABC", profileId: "p1")
        _ = await service.recordRecentlyWatched(key: "panel|abc", name: "ABC News", profileId: "p1")
        let context = ModelContext(container)
        let rows = try context.fetch(FetchDescriptor<RecentlyWatchedV2>())
        #expect(rows.count == 1)
        #expect(rows.first?.name == "ABC News")
    }
}
