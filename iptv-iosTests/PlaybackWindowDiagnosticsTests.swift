// PlaybackWindowDiagnosticsTests.swift - written, not run.
import Foundation
import Testing
@testable import iptv_ios

@Suite struct PlaybackWindowDiagnosticsTests {
    @Test func sixSegmentWindowClampsForty() {
        let playlist = (0..<6).map { "#EXTINF:6.0,\nseg\($0).txt" }
            .joined(separator: "\n")
        let durations = LiveWindowV2.durations(playlist: playlist)
        #expect(durations.count == 6)
        #expect(LiveWindowV2.clamped(target: 40, durations: durations) == 30)
        #expect(LiveWindowV2.clamped(target: 20, durations: durations) == 20)
        #expect(LiveWindowV2.note(durations: durations).contains("36s"))
    }
    @Test func nextNeededNeverGuesses() {
        let segments = ["6687", "6688", "6689", "6690", "6691", "6692"]
        #expect(LiveWindowV2.nextNeeded(after: nil, in: segments) == nil)
        #expect(LiveWindowV2.nextNeeded(after: "6689", in: segments) == "6690")
        #expect(LiveWindowV2.nextNeeded(after: "6692", in: segments) == nil)
    }
    @Test func lowMemoryWatchdogGetsHonestTime() {
        #expect(BoundedStartV2.deadlines(live: true, lowMemory: true).last?.at == 60)
        #expect(BoundedStartV2.deadlines(live: true, lowMemory: false).last?.at == 35)
    }
    @Test func diagnosticsCapKeepsHeadAndFailure() {
        let text = "Steps at top\n" + String(repeating: "log line\n", count: 3000)
            + "Player error at bottom"
        let capped = LastDiagnosticsV2.capped(text)
        #expect(capped.count <= LastDiagnosticsV2.capCharacters + 100)
        #expect(capped.hasPrefix("Steps at top"))
        #expect(capped.hasSuffix("Player error at bottom"))
    }
}
