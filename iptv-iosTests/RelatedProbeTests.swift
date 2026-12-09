// RelatedProbeTests.swift
//
// Milestone 3 of the rebuild (docs/REBUILD.md B.3.2 /
// B.7): the executor law for the related-films service.
// The suite is @MainActor, like the detail view that will
// call the service, so the probe assertion is the one that
// would have caught the Dec 8 trace's biggest main-thread
// cost (the detail re-filtering the whole library inside
// body): the pass must run OFF the main thread even when
// requested FROM it. The probe is recorded inside the
// work (at entry and inside each page), so a regression
// to a synchronous call from the view fails here even
// though the results would look identical.

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

@Suite(.serialized)
@MainActor
struct RelatedProbeTests {

    @Test func relatedRunsOffMainThread() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        context.insert(FilmV2(
            key: "self", title: "Self Film", year: 2000, group: "Action",
            kind: "movies", nameSearch: "self film", isPlayable: true))
        context.insert(FilmV2(
            key: "kin", title: "Kin Film", year: 2000, group: "Action",
            kind: "movies", nameSearch: "kin film", isPlayable: true))
        context.insert(FilmSourceV2(
            filmKey: "kin", url: "https://x/kin.mp4", format: "mp4",
            sourceSlug: "on", rank: 0, engineRaw: "avPlayer"))
        try context.save()

        let service = RelatedFilmsService(container: container)
        let result = await service.related(
            target: RelatedTargetV2(
                key: "self", kind: "movies", group: "Action", year: 2000),
            enabledSourceIds: ["on"], tmdbKeys: [])
        #expect(result.ranOnMainThread == false)
        #expect(result.related.map(\.key) == ["kin"])
        #expect(await service.probe.lastRunOnMainThread == false)
    }
}
