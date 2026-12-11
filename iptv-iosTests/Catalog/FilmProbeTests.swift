// FilmProbeTests.swift
//
// Milestone 3 of the rebuild (docs/REBUILD.md B.3.2 /
// B.7): the executor law for the film catalog service.
// The suite is @MainActor, like the view that will call
// the service, so the probe assertions are the ones that
// would have caught the Dec 8 trace's film-catalog hang
// (the unindexed title sort running on Thread 1): every
// entry point — page, byKeys, sources, search, counts —
// must run OFF the main thread even when requested FROM
// it. The probe is recorded inside the work (at each entry
// point and inside the paged passes), so a regression to a
// plain class called synchronously from the view fails
// here even though the results would look identical.

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

@Suite(.serialized)
@MainActor
struct FilmProbeTests {

    private func makeService() throws -> FilmCatalogService {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        context.insert(FilmV2(
            key: "a", title: "Alpha Film", year: 1994, kind: "movies",
            nameSearch: "alpha film", isPlayable: true,
            primaryURL: "https://files.example/a.mp4", primaryFormat: "mp4"))
        context.insert(FilmSourceV2(
            filmKey: "a", url: "https://files.example/a.mp4",
            format: "mp4", sourceSlug: "v1", rank: 0,
            engineRaw: "avPlayer"))
        try context.save()
        return FilmCatalogService(container: container)
    }

    private var filter: FilmLoadFilterV2 {
        FilmLoadFilterV2(sourceIds: ["v1"], mode: "movies", localOnly: false,
                         hideWebmOnly: false, hideUnplayable: true,
                         adultVisible: false)
    }

    @Test func pageRunsOffMainThread() async throws {
        let service = try makeService()
        let slice = await service.page(filter: filter, offset: 0)
        #expect(slice.ranOnMainThread == false)
        #expect(slice.keys == ["a"])
        #expect(await service.probe.lastRunOnMainThread == false)
    }

    @Test func byKeysRunsOffMainThread() async throws {
        let service = try makeService()
        let result = await service.byKeys(["a"])
        #expect(result.ranOnMainThread == false)
        #expect(result.rows.map(\.key) == ["a"])
        #expect(await service.probe.lastRunOnMainThread == false)
    }

    @Test func sourcesRunsOffMainThread() async throws {
        let service = try makeService()
        let result = await service.sources(forFilmKey: "a")
        #expect(result.ranOnMainThread == false)
        #expect(result.sources.count == 1)
        #expect(await service.probe.lastRunOnMainThread == false)
    }

    @Test func searchRunsOffMainThread() async throws {
        let service = try makeService()
        let result = await service.search(filter: filter, query: "alpha")
        #expect(result.ranOnMainThread == false)
        #expect(result.keys == ["a"])
        #expect(await service.probe.lastRunOnMainThread == false)
    }

    @Test func countsRunsOffMainThread() async throws {
        let service = try makeService()
        let counts = await service.counts()
        #expect(counts.ranOnMainThread == false)
        #expect(counts.titleCounts == ["v1": 1])
        #expect(await service.probe.lastRunOnMainThread == false)
    }
}
