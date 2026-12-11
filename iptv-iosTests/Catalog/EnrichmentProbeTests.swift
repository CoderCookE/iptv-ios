// EnrichmentProbeTests.swift
//
// Milestone 9 of the rebuild (docs/REBUILD.md B.3.2):
// the executor law for the enrichment service. The
// suite is @MainActor, like the entry path that starts
// the post-entry sequence, so the probe assertion is
// the one that would catch a regression to main-thread
// store work: the pass, the held-rows enrichment and
// the cache-only warm must all run OFF the main thread
// even when requested FROM it. The probe is recorded
// inside the work (in the scan pages and at each
// entry), so a regression fails here even though the
// enrichment results would look identical.

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

@Suite(.serialized)
@MainActor
struct EnrichmentProbeTests {

    /// This store's own bookkeeping: the completion
    /// fingerprint describes one store, and the standard
    /// defaults would let another test's same-sized
    /// catalog stamp this one done (Dec 11, 2026, first
    /// CI run).
    private func freshDefaults() -> UserDefaults {
        let name = "catalog.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    private func makeService(
        container: ModelContainer
    ) -> EnrichmentService {
        let tmdb = TmdbServiceV2(
            container: container,
            fetcher: { _ in Data("{\"results\":[]}".utf8) },
            keyProvider: { "test-key" })
        return EnrichmentService(
            container: container, tmdb: tmdb, defaults: freshDefaults())
    }

    @Test func runRunsOffMainThread() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        context.insert(FilmV2(
            key: "vod|probe film|2020", title: "Probe Film",
            year: 2020, kind: "movies", nameSearch: "probe film"))
        try context.save()

        let service = makeService(container: container)
        let outcome = await service.run()
        #expect(outcome.filmsScanned == 1)
        #expect(outcome.ranOnMainThread == false)
        #expect(await service.probe.lastRunOnMainThread == false)
    }

    @Test func enrichGenresAndWarmRunOffMainThread() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let service = makeService(container: container)
        let input = TmdbFilmInputV2(
            key: "vod|probe film|2020", title: "Probe Film",
            year: 2020, kind: "movies")

        _ = await service.enrichGenres(for: [input])
        #expect(await service.probe.lastRunOnMainThread == false)

        let warm = await service.warm(mode: "movies", films: [input])
        #expect(warm.ranOnMainThread == false)
        #expect(await service.probe.lastRunOnMainThread == false)
    }

    @Test func emptyCatalogRunStillRunsOffMainThread() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let service = makeService(container: container)
        let outcome = await service.run()
        #expect(outcome.filmsScanned == 0)
        #expect(outcome.ranOnMainThread == false)
    }
}
