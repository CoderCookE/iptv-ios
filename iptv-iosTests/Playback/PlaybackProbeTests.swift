// PlaybackProbeTests.swift
//
// Milestone 7 of the rebuild (docs/REBUILD.md B.3.2):
// PlaybackService's executor probe. The play path is
// the one place a view is waiting on the answer, so a
// regression to main-thread store work here would read
// as a tap that hangs the sheet. Invoked from a
// @MainActor suite, mirroring the real callers (the
// player models are @MainActor).

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

@Suite(.serialized)
@MainActor
struct PlaybackProbeTests {

    @Test func playbackServiceRunsOffMainThread() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        context.insert(ChannelV2(
            key: "panel|abc", playlistSlug: "panel", name: "ABC",
            primaryStreamURL: "https://edge.example/abc.m3u8"))
        context.insert(FilmV2(
            key: "vod|dune|2021", title: "Dune", year: 2021, kind: "movies"))
        try context.save()

        let service = PlaybackService(container: container)
        let channel = await service.channelPlayData(channelKey: "panel|abc")
        #expect(channel.ranOnMainThread == false)
        let film = await service.filmPlayData(
            filmKey: "vod|dune|2021", enabledSourceIds: nil, vpnDetected: false)
        #expect(film.ranOnMainThread == false)
        let resume = await service.resumePosition(forKey: "vod|dune|2021")
        #expect(resume.ranOnMainThread == false)
        let saved = await service.saveResume(
            key: "vod|dune|2021", positionSeconds: 10, durationSeconds: 100,
            title: "Dune", year: 2021, posterURL: "", group: "Movies")
        #expect(saved.ranOnMainThread == false)
        let watched = await service.recordRecentlyWatched(key: "panel|abc", name: "ABC")
        #expect(watched.ranOnMainThread == false)
        let deleted = await service.deleteResume(forKey: "vod|dune|2021")
        #expect(deleted.ranOnMainThread == false)
        #expect(await service.probe.lastRunOnMainThread == false)
    }
}
