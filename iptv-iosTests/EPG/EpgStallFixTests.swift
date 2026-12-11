// EpgStallFixTests.swift
//
// Dec 11, 2026, Eric's Apple TV: "Loading guide - 6,773
// channels covered, but it doesn't make any progress."
// The parse reported nothing between coverage and
// commit, and paid two DateFormatter parses plus title
// and description capture for every programme element
// in a multi-day panel guide, wanted or not, in-window
// or not. These pin the fix's rules: timestamps by
// arithmetic (exact epochs, zones, leap day), unwanted
// channels skipped at the tag, a heartbeat during the
// parse, the label saying the moving count, and what
// counts as stalled rather than slow.

import Foundation
import Testing
@testable import iptv_ios

@Suite(.serialized)
struct EpgStallFixTests {

    @Test func fastTimestampsAreExact() {
        #expect(EpgParserV2.parseTimestamp("20261211130000 +0000")
            == Date(timeIntervalSince1970: 1_796_994_000))
        #expect(EpgParserV2.parseTimestamp("20260101000000")
            == Date(timeIntervalSince1970: 1_767_225_600))
        #expect(EpgParserV2.parseTimestamp("20280229235959 +0000")
            == Date(timeIntervalSince1970: 1_835_481_599))
        // Zones: +0100 is an hour earlier in UTC, -0530
        // five and a half later, colon spelling too.
        let utc = Date(timeIntervalSince1970: 1_796_994_000)
        #expect(EpgParserV2.parseTimestamp("20261211140000 +0100") == utc)
        #expect(EpgParserV2.parseTimestamp("20261211073000 -0530") == utc)
        #expect(EpgParserV2.parseTimestamp("20261211140000 +01:00") == utc)
        #expect(EpgParserV2.parseTimestamp("20261211130000 Z") == utc)
        // Off-shape never invents a date.
        #expect(EpgParserV2.fastTimestamp("20261311130000 +0000") == nil)
        #expect(EpgParserV2.fastTimestamp("2026121113") == nil)
        #expect(EpgParserV2.fastTimestamp("not a timestamp") == nil)
    }

    @Test func unwantedChannelsSkipAndHeartbeatReports() async throws {
        // Detached: 25,000 elements of synchronous XML on
        // the main actor starves parallel @MainActor suites
        // (CI rounds 2-3: the preload-budget timing test at
        // 17.2s and 14.4s against a 10s scheduler allowance,
        // a test this branch does not touch). The parser is
        // nonisolated in production; its test should be too.
        let outcome = try await Task.detached {
            let now = Date(timeIntervalSince1970: 1_796_994_000)
            var xml = "<?xml version=\"1.0\"?><tv>"
            xml += "<channel id=\"keep\"><display-name>K</display-name></channel>"
            // 25,000 unwanted in-window programmes (one
            // heartbeat), then the one wanted programme.
            for _ in 0..<25_000 {
                xml += "<programme start=\"20261211130000 +0000\" stop=\"20261211140000 +0000\" channel=\"other\"><title>X</title><desc>Y</desc></programme>"
            }
            xml += "<programme start=\"20261211130000 +0000\" stop=\"20261211140000 +0000\" channel=\"keep\"><title>Mine</title></programme>"
            xml += "<programme start=\"20261220130000 +0000\" stop=\"20261220140000 +0000\" channel=\"keep\"><title>Far</title></programme></tv>"
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("epg-stall-\(UUID().uuidString).xml")
            try Data(xml.utf8).write(to: url)
            defer { try? FileManager.default.removeItem(at: url) }
            var heartbeats: [(Int, Int)] = []
            var kept: [EpgProgrammeEntryV2] = []
            let result = EpgParserV2.parse(
                fileURL: url, now: now, acceptedChannelIds: ["keep"],
                onHeartbeat: { seen, count in heartbeats.append((seen, count)) }
            ) { kept.append(contentsOf: $0) }
            return (result.ok, result.count, kept.map(\.title),
                    heartbeats.count, heartbeats.first?.0 ?? -1,
                    heartbeats.first?.1 ?? -1)
        }.value
        #expect(outcome.0)
        #expect(outcome.1 == 1)
        #expect(outcome.2 == ["Mine"])
        #expect(outcome.3 == 1)
        #expect(outcome.4 == 25_000)
        #expect(outcome.5 == 0)
    }

    @Test func labelShowsTheMovingParseCount() {
        var snap = SourceLoadSnapshotV2(stage: .loadingGuide)
        snap.guideCovered = 6_773
        snap.guideElementsSeen = 400_000
        snap.guideProgrammesKept = 90_000
        let label = SourceLoadPresentationV2.label(for: snap, isVod: false)
        #expect(label.contains("reading programs"))
        #expect(label.contains("6,773") || label.contains("6773"))
        snap.programmesStored = 12_000
        snap.guideTier = 2
        #expect(SourceLoadPresentationV2.label(for: snap, isVod: false)
            .contains("priority 2 of 4"))
    }

    @Test func stalledIsSilenceNotPace() {
        let start = Date(timeIntervalSince1970: 1_000)
        #expect(!EpgAttemptLogV2.isStalled(
            lastProgressAt: start,
            now: start.addingTimeInterval(119), finished: false))
        #expect(EpgAttemptLogV2.isStalled(
            lastProgressAt: start,
            now: start.addingTimeInterval(121), finished: false))
        #expect(!EpgAttemptLogV2.isStalled(
            lastProgressAt: start,
            now: start.addingTimeInterval(9_999), finished: true))
    }
}
