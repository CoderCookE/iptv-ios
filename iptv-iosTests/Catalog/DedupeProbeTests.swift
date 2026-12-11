// DedupeProbeTests.swift
//
// Milestone 5 of the rebuild (docs/REBUILD.md B.3.2 /
// B.7): the executor law for the dedupe service. The
// suite is @MainActor, like the entry path that starts
// the pass, so the probe assertion is the one that would
// catch a regression to main-thread store work: the pass
// must run OFF the main thread even when requested FROM
// it. The probe is recorded inside the work (at the scan
// and in every chunk), so a regression fails here even
// though the merge results would look identical.

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

@Suite(.serialized)
@MainActor
struct DedupeProbeTests {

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

    private func makeService(_ container: ModelContainer) -> DedupeService {
        DedupeService(container: container, defaults: freshDefaults())
    }

    @Test func runRunsOffMainThread() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        context.insert(FilmV2(
            key: "vod|dup|0", title: "Dup", year: 0, kind: "movies",
            nameSearch: "dup", isPlayable: true,
            primaryURL: "https://x/1.mp4", primaryFormat: "mp4"))
        context.insert(FilmSourceV2(
            filmKey: "vod|dup|0", url: "https://x/1.mp4", format: "mp4",
            sourceSlug: "v1", rank: 0, engineRaw: "avPlayer"))
        context.insert(FilmV2(
            key: "vod|dup|2010", title: "Dup", year: 2010, kind: "movies",
            nameSearch: "dup", isPlayable: true,
            primaryURL: "https://x/2.mp4", primaryFormat: "mp4"))
        context.insert(FilmSourceV2(
            filmKey: "vod|dup|2010", url: "https://x/2.mp4", format: "mp4",
            sourceSlug: "v1", rank: 0, engineRaw: "avPlayer"))
        try context.save()

        let service = makeService(container)
        let outcome = await service.run()
        #expect(outcome.entriesMerged == 1)
        #expect(outcome.ranOnMainThread == false)
        #expect(await service.probe.lastRunOnMainThread == false)
    }

    @Test func emptyCatalogRunStillRunsOffMainThread() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let service = makeService(container)
        let outcome = await service.run()
        #expect(outcome.entriesMerged == 0)
        #expect(outcome.saves == 0)
        #expect(outcome.ranOnMainThread == false)
    }
}
