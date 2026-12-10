// EpgProbeTests.swift
//
// Milestone 8 of the rebuild (docs/REBUILD.md B.3.2 /
// B.7): the executor law for EPG ingest. The suite is
// @MainActor, like the load flow that will call the
// service, so the probe assertion is the one that would
// have caught the Dec 8 executor trap (A.2): the fetch's
// parse, the coverage marking, the delete, the batched
// inserts and the prune must all run OFF the main thread
// even when requested FROM it. The probe is recorded
// inside the work, so a regression to a plain class
// called synchronously from a view fails here even
// though the stored results would look identical.

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

@Suite(.serialized)
@MainActor
struct EpgProbeTests {

    private static let guideXML: String = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMddHHmmss Z"
        let now = Date()
        let start = formatter.string(from: now.addingTimeInterval(-1800))
        let stop = formatter.string(from: now.addingTimeInterval(1800))
        return """
            <?xml version="1.0" encoding="UTF-8"?>
            <tv>
            <channel id="ABC.us"><display-name>ABC</display-name></channel>
            <programme start="\(start)" stop="\(stop)" channel="ABC.us"><title>Probe Show</title></programme>
            </tv>
            """
    }()

    @Test func ingestRunsOffMainThread() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let seed = ModelContext(container)
        let playlist = PlaylistV2(
            slug: "p1", name: "P1",
            url: "https://example.com/p1.m3u", kind: .live,
            epgURL: "https://guides.example/guide.xml")
        seed.insert(playlist)
        seed.insert(ChannelV2(
            key: "c1", playlistSlug: "p1", name: "ABC", tvgId: "ABC.us",
            primaryStreamURL: "https://example.com/abc.m3u8",
            tvgKey: IngestProjection.tvgKey(tvgId: "ABC.us")))
        try seed.save()

        let service = EpgIngestService(container: container) { _, _, _ in
            Data(Self.guideXML.utf8)
        }
        let report = try await service.ingest(
            input: EpgIngestInput(playlist: playlist), force: true)
        #expect(report.didRun)
        #expect(report.programmesStored == 1)
        #expect(report.ranOnMainThread == false)
        #expect(await service.probe.lastRunOnMainThread == false)
    }

    @Test func pruneRunsOffMainThread() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let seed = ModelContext(container)
        let now = Date()
        seed.insert(ProgrammeV2(
            channelId: "ABC.us", title: "Stale", desc: "",
            start: now.addingTimeInterval(-3 * 3600),
            end: now.addingTimeInterval(-2 * 3600), fetchedAt: now))
        try seed.save()

        let service = EpgIngestService(container: container)
        let pruned = await service.pruneStaleProgrammes()
        #expect(pruned == 1)
        #expect(await service.probe.lastRunOnMainThread == false)
    }
}
