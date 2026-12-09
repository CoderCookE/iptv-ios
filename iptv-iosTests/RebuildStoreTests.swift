// RebuildStoreTests.swift
//
// Milestone 1 of the rebuild (docs/REBUILD.md B.3 / B.7):
// the store foundation's two promises —
//
//   - the container factory builds the full v2 schema;
//   - catalog work runs OFF the main thread even when
//     requested FROM it. The suite is @MainActor, like the
//     views that will call the services, so the probe
//     assertion is the one that would have caught the
//     Dec 8 executor trap (A.2): under this project's
//     default MainActor isolation a merely `nonisolated`
//     function inherits the caller's executor, and only
//     an actor (or @concurrent) forces the work off main.
//     The probe is recorded INSIDE the actor's method, so
//     a regression to a plain class called synchronously
//     from the view fails here even though the counts
//     would look identical.

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

@Suite(.serialized)
@MainActor
struct RebuildStoreTests {

    /// The factory builds a container over all fourteen
    /// B.1 entities, and an empty store counts zero —
    /// off the main thread.
    @Test func factoryBuildsAndCountsRunOffMainThread() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let store = RebuildStore(container: container)

        let counts = await store.counts()
        #expect(counts.ranOnMainThread == false)
        #expect(counts == RebuildCounts())
        #expect(await store.probe.lastRunOnMainThread == false)
    }

    /// Counts reflect what was seeded, per table, with no
    /// row materialised — fetchCount only.
    @Test func countsReflectSeededRows() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        context.insert(PlaylistV2(slug: "panel", name: "Panel", url: "https://panel.example/get.php", kind: .both))
        context.insert(ChannelV2(key: "ch-1", playlistSlug: "panel", name: "Channel One", primaryStreamURL: "https://edge.example/ch1.m3u8"))
        context.insert(ChannelOriginV2(channelKey: "ch-1", url: "https://edge.example/ch1.m3u8", rank: 0))
        context.insert(FilmV2(key: "vod|dune|2021", title: "Dune", year: 2021, kind: "movies"))
        context.insert(FilmSourceV2(filmKey: "vod|dune|2021", url: "https://cdn.example/dune.mp4", format: "mp4", sourceSlug: "panel", rank: 0, engineRaw: "avPlayer"))
        context.insert(ResumePositionV2(key: "vod|dune|2021", positionSeconds: 612, durationSeconds: 9_360, title: "Dune", year: 2021))
        try context.save()

        let store = RebuildStore(container: container)
        let counts = await store.counts()
        #expect(counts.ranOnMainThread == false)
        #expect(counts.playlists == 1)
        #expect(counts.channels == 1)
        #expect(counts.channelOrigins == 1)
        #expect(counts.films == 1)
        #expect(counts.filmSources == 1)
        #expect(counts.programmes == 0)
        #expect(counts.favorites == 0)
        #expect(counts.resumePositions == 1)
    }
}
