// TmdbProbeTests.swift
//
// Milestone 9 of the rebuild (docs/REBUILD.md B.3.2):
// the executor law for the TMDB cache store. The suite
// is @MainActor, like the views that will call into
// the TMDB layer, so the probe assertion is the one
// that would have caught the Dec 8 executor trap
// (A.2): cache reads, writes, preference upserts and
// stats must all run OFF the main thread even when
// requested FROM it. The service itself is an actor
// composing this store, so its hops inherit the same
// guarantee; the store is where the SwiftData work
// actually happens, so the store is what is probed.

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

@Suite(.serialized)
@MainActor
struct TmdbProbeTests {

    @Test func cacheStoreWorkRunsOffMainThread() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let store = TmdbCacheStoreV2(container: container)

        await store.write(
            key: "title|probe|2020", kind: "metadata",
            value: TmdbDetailsV2(id: 1, title: "Probe"))
        #expect(await store.probe.lastRunOnMainThread == false)

        let read: TmdbDetailsV2? = await store.read(
            key: "title|probe|2020", kind: "metadata", ttlDays: 30)
        #expect(read?.id == 1)
        #expect(await store.probe.lastRunOnMainThread == false)

        let provider = TmdbProviderV2(
            providerId: 8, providerName: "Netflix", logoPath: nil, displayPriority: 1)
        await store.noteProvidersSeen([(provider: provider, category: "Subscription")])
        #expect(await store.probe.lastRunOnMainThread == false)

        let prefs = await store.providerPrefs()
        #expect(prefs[8]?.lastSeenCategory == "Subscription")
        #expect(await store.probe.lastRunOnMainThread == false)

        let stats = await store.stats()
        #expect(stats.count == 1)
        #expect(stats.ranOnMainThread == false)
    }
}
