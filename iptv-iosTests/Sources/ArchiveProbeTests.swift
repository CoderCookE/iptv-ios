// ArchiveProbeTests.swift
//
// Milestone 6 of the rebuild (docs/REBUILD.md B.3.2):
// ArchiveSourceService's probe test, invoked from a
// @MainActor suite. The refresh paths that need no
// network (an m3u no-op, a missing-field failure) still
// pass through the actor, so the probe assertion is
// meaningful here: a regression to a @MainActor loader —
// v1's shape — fails this suite even though the results
// would look identical.

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

@Suite(.serialized)
@MainActor
struct ArchiveProbeTests {

    @Test func refreshRunsOffMainThread() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let service = ArchiveSourceService(container: container)

        let spec = ArchiveSourceSpecV2(id: "vod-panel", type: .m3u, name: "Panel")
        let result = try await service.refresh(spec: spec)
        #expect(result.ranOnMainThread == false)
        #expect(await service.probe.lastRunOnMainThread == false)
    }
}
