// SourceAdminProbeTests.swift
//
// Milestone 6 of the rebuild (docs/REBUILD.md B.3.2):
// every catalog service carries a probe test invoked
// from a @MainActor suite asserting its work ran OFF
// the main thread. SourceAdminService's purges are
// catalog-scale deletes; this suite is the one that
// would catch a regression to view-context deletion —
// the counts would look identical, the executor would
// not.

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

@Suite(.serialized)
@MainActor
struct SourceAdminProbeTests {

    @Test func purgesRunOffMainThread() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        context.insert(ChannelV2(key: "ch-1", playlistSlug: "panel", name: "One", primaryStreamURL: "https://edge.example/1.m3u8"))
        context.insert(FilmV2(key: "vod|solo|2001", title: "Solo", year: 2001, kind: "movies"))
        context.insert(FilmSourceV2(filmKey: "vod|solo|2001", url: "https://cdn.example/solo.mp4", format: "mp4", sourceSlug: "panel", rank: 0, engineRaw: "avPlayer"))
        try context.save()

        let service = SourceAdminService(container: container)
        let report = await service.purgePlaylist(slug: "panel")
        #expect(report.ranOnMainThread == false)
        #expect(await service.probe.lastRunOnMainThread == false)

        let filmReport = await service.purgeFilmSources(slug: "ia-feature")
        #expect(filmReport.ranOnMainThread == false)

        // M11a's counted fetch is a catalog entry point
        // like the purges: same probe rule (B.3.2).
        let counts = await service.channelCounts(slugs: ["panel"])
        #expect(counts.ranOnMainThread == false)
    }
}
