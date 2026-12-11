// IngestProbeTests.swift
//
// Milestone 2 of the rebuild (docs/REBUILD.md B.3.2 /
// B.7): the executor law for ingest. The suite is
// @MainActor, like the views that will call the service,
// so the probe assertion is the one that would have caught
// the Dec 8 executor trap (A.2): the refresh — the parse,
// both diff sessions, every save — must run OFF the main
// thread even when requested FROM it. The probes are
// recorded inside the work (the service's own run and each
// session's methods), so a regression to a plain class
// called synchronously from a view fails here even though
// the counts would look identical.

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

@Suite(.serialized)
@MainActor
struct IngestProbeTests {

    private static let text = """
    #EXTM3U
    #EXTINF:-1 tvg-id="ABC.us" group-title="News",ABC News
    https://edge.example/abc.m3u8
    #EXTINF:7200 group-title="Sci-Fi",Dune (2021)
    https://cdn.example/dune.mp4
    """

    @Test func refreshRunsOffMainThread() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let service = IngestService(container: container)

        let report = try await service.refresh(
            input: IngestPlaylistInput(slug: "both-src", kind: .both),
            text: Self.text)
        #expect(report.ranOnMainThread == false)
        #expect(report.channels.ranOnMainThread == false)
        #expect(report.films.ranOnMainThread == false)
        #expect(await service.probe.lastRunOnMainThread == false)
        #expect(report.channels.added == 1)
        #expect(report.films.added == 1)
    }

    @Test func concurrentRefreshesForOneSlugDoNotCorrupt() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let service = IngestService(container: container)
        let input = IngestPlaylistInput(slug: "guide-src", kind: .live)
        let liveText = """
        #EXTM3U
        #EXTINF:-1 tvg-id="ABC.us" group-title="News",ABC News
        https://edge.example/abc.m3u8
        """

        // Two callers at once for the same slug: one job
        // does the work (the second joins it, per the
        // single-flight rule), and between them the
        // playlist's channels are added exactly once —
        // never twice, never interleaved into a corrupt
        // store. A joiner awaits the OWNER'S report
        // verbatim (IngestService: "joins the running
        // refresh and awaits its report"), so the two
        // reports are either the same value — both saying
        // one added, which is one job described twice,
        // not two adds — or, if the tiny job finished and
        // cleared its registry entry before the second
        // caller reached the actor, a second refresh that
        // diffed against the landed row and added nothing.
        // Summing the reports (the original assertion)
        // counted a joined job twice and failed the first
        // CI run, Dec 11, 2026; the store counts below are
        // what "exactly once" means either way.
        async let first = service.refresh(input: input, text: liveText)
        async let second = service.refresh(input: input, text: liveText)
        let reports = try await [first, second]
        #expect(reports.allSatisfy { !$0.ranOnMainThread })
        #expect(reports.map(\.channels.added).max() == 1)
        #expect(reports[0] == reports[1]
            || reports.reduce(0) { $0 + $1.channels.added } == 1)

        let context = ModelContext(container)
        #expect(try context.fetchCount(FetchDescriptor<ChannelV2>()) == 1)
        #expect(try context.fetchCount(FetchDescriptor<ChannelOriginV2>()) == 1)
    }
}
