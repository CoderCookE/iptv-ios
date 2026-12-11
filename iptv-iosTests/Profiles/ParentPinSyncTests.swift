// ParentPinSyncTests.swift - written, not run.
import Foundation
import Testing
@testable import iptv_ios

@Suite struct ParentPinSyncTests {
    @Test func firstDeviceWinsMigration() {
        let remote = (record: "saltA|hashA", stamp: 100.0)
        let winner = ParentPinSyncV2.winner(
            local: "saltB|hashB", recorded: nil, remote: remote, now: 200)
        #expect(winner?.record == "saltA|hashA")
    }
    @Test func noLocalAdoptsAndDeliberateChangeWins() {
        let remote = (record: "saltA|hashA", stamp: 100.0)
        #expect(ParentPinSyncV2.winner(
            local: nil, recorded: nil, remote: remote, now: 200)?.record == "saltA|hashA")
        let recorded = (stamp: 100.0, hash: SyncMergeV2.hash("saltA|hashA"))
        #expect(ParentPinSyncV2.winner(
            local: "saltC|hashC", recorded: recorded,
            remote: remote, now: 300)?.record == "saltC|hashC")
    }
    @Test func encodeDecodeKeepsSaltedRecordWhole() {
        let raw = ParentPinSyncV2.encode((record: "salt|hash", stamp: 42))
        #expect(ParentPinSyncV2.decode(raw)?.record == "salt|hash")
        #expect(ParentPinSyncV2.decode(raw)?.stamp == 42)
        #expect(ParentPinSyncV2.decode(nil) == nil)
    }
}
