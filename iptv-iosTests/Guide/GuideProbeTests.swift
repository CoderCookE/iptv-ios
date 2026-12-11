// GuideProbeTests.swift
//
// Milestone 3 of the rebuild (docs/REBUILD.md B.3.2 /
// B.7): the executor law for the Guide catalog service.
// The suite is @MainActor, like the view that will call
// the service, so the probe assertions are the ones that
// would have caught the Dec 8 executor trap (A.2): every
// entry point — scan, page, window, search — must run OFF
// the main thread even when requested FROM it. The probe
// is recorded inside the work (inside the scan's chunk
// closures, inside the window fetch's chunks, at each
// entry point), so a regression to a plain class called
// synchronously from the view fails here even though the
// results would look identical.

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

@Suite(.serialized)
@MainActor
struct GuideProbeTests {

    private func makeService() throws -> GuideCatalogService {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        context.insert(ChannelV2(
            key: "a", playlistSlug: "p1", name: "Alpha News",
            tvgId: "alpha.us", country: "us",
            primaryStreamURL: "https://x/a.m3u8", hasGuideData: true,
            isPlayable: true,
            categoryKeys: IngestProjection.paddedKeys(["News"]),
            nameSearch: "alpha news", tvgKey: "alpha.us"))
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        context.insert(ProgrammeV2(
            channelId: "alpha.us", title: "Morning News",
            start: base, end: base.addingTimeInterval(1800)))
        try context.save()
        return GuideCatalogService(container: container)
    }

    @Test func scanRunsOffMainThread() async throws {
        let service = try makeService()
        let result = await service.scan(GuideFilterV2(slugs: ["p1"]))
        #expect(result.ranOnMainThread == false)
        #expect(result.keys == ["a"])
        #expect(await service.probe.lastRunOnMainThread == false)
    }

    @Test func pageRunsOffMainThread() async throws {
        let service = try makeService()
        let result = await service.page(keys: ["a"])
        #expect(result.ranOnMainThread == false)
        #expect(result.rows.map(\.key) == ["a"])
        #expect(await service.probe.lastRunOnMainThread == false)
    }

    @Test func windowRunsOffMainThread() async throws {
        let service = try makeService()
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let result = await service.window(
            channelIds: ["alpha.us"], windowStart: base, hoursShown: 2)
        #expect(result.ranOnMainThread == false)
        #expect(result.programmesByChannel["alpha.us"]?.count == 1)
        #expect(await service.probe.lastRunOnMainThread == false)
    }

    @Test func programmeSearchRunsOffMainThread() async throws {
        let service = try makeService()
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let result = await service.searchProgrammes(
            query: "News", windowStart: base,
            windowEnd: base.addingTimeInterval(7200))
        #expect(result.ranOnMainThread == false)
        #expect(result.channelIds == ["alpha.us"])
        #expect(await service.probe.lastRunOnMainThread == false)
    }
}
