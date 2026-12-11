// HistoryImportedSyncTests.swift - written, not run.
import Foundation
import Testing
@testable import iptv_ios

@Suite struct HistoryImportedSyncTests {
    private func at(_ s: Double) -> Date { Date(timeIntervalSince1970: s) }
    @Test func oldDocumentDecodes() throws {
        let old = Data("{\"version\":1,\"tombstones\":{}}".utf8)
        let doc = try JSONDecoder().decode(SetupSyncDocumentV2.self, from: old)
        #expect(doc.recents.isEmpty && doc.imported.isEmpty)
    }
    @Test func clearTombstoneBeatsStaleRecentRewatchWinsBack() {
        var local = SetupSyncDocumentV2()
        local.tombstones["recent|hist|p1|ch"] = at(200)
        var cloud = SetupSyncDocumentV2()
        cloud.recents["hist|p1|ch"] = SyncedRecentV2(
            syncId: "hist|p1|ch", updatedAt: at(100), name: "Ch")
        #expect(SetupSyncLogicV2.merged(local: local, cloud: cloud, now: at(300))
            .recents.isEmpty)
        cloud.recents["hist|p1|ch"]?.updatedAt = at(250)
        #expect(SetupSyncLogicV2.merged(local: local, cloud: cloud, now: at(300))
            .recents.count == 1)
    }
    @Test func recentsCappedPerProfile() {
        var items: [String: SyncedRecentV2] = [:]
        for n in 0..<40 {
            items["hist|p1|c\(n)"] = SyncedRecentV2(
                syncId: "hist|p1|c\(n)", updatedAt: at(Double(n)), name: "c")
        }
        items["hist|p2|x"] = SyncedRecentV2(
            syncId: "hist|p2|x", updatedAt: at(1), name: "x")
        let kept = SetupSyncLogicV2.cappedHistory(items, perProfile: 30, total: 150)
        #expect(kept.count == 31 && kept["hist|p2|x"] != nil)
    }
}
