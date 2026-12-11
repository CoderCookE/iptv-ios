// SyncMergeTests.swift
// Eric's rename repro, as merge rules.
import Foundation
import Testing
@testable import iptv_ios

@Suite struct SyncMergeTests {
    private func profile(_ id: String, _ name: String, at: Double) -> SyncedProfileRecordV2 {
        SyncedProfileRecordV2(id: id, name: name, settingsJSON: "{}",
                              createdAt: 1, updatedAt: at)
    }
    @Test func renameBeatsTheStaleCloudBlob() {
        let merged = SyncMergeV2.mergeProfiles(
            local: [profile("p", "Eric", at: 200)],
            remote: [profile("p", "Default", at: 100)],
            tombstones: [:])
        #expect(merged.records.first?.name == "Eric")
    }
    @Test func concurrentEditsToDifferentProfilesBothSurvive() {
        let merged = SyncMergeV2.mergeProfiles(
            local: [profile("a", "A2", at: 200), profile("b", "B", at: 100)],
            remote: [profile("a", "A", at: 100), profile("b", "B2", at: 210)],
            tombstones: [:])
        #expect(Set(merged.records.map(\.name)) == ["A2", "B2"])
    }
    @Test func deleteVersusRenameNewestWins() {
        #expect(SyncMergeV2.mergeProfiles(
            local: [profile("p", "Renamed", at: 100)], remote: [],
            tombstones: ["p": 200]).deleted == ["p"])
        #expect(SyncMergeV2.mergeProfiles(
            local: [profile("p", "Renamed", at: 300)], remote: [],
            tombstones: ["p": 200]).records.first?.name == "Renamed")
    }
    @Test func changedContentStampsNowUnchangedKeepsItsStamp() {
        let hash = SyncMergeV2.hash("Eric")
        #expect(SyncMergeV2.localStamp(contentHash: hash,
            recorded: (100, hash), remote: nil, now: 999) == 100)
        #expect(SyncMergeV2.localStamp(contentHash: hash,
            recorded: (100, SyncMergeV2.hash("Default")), remote: nil, now: 999) == 999)
        #expect(SyncMergeV2.localStamp(contentHash: hash,
            recorded: nil, remote: (150, hash), now: 999) == 150)
    }
    @Test func toggleNewestWinsPerKey() {
        #expect(SyncMergeV2.toggleWinner(local: ("1", 200), remote: ("0", 100)).value == "1")
        #expect(SyncMergeV2.toggleWinner(local: ("1", 100), remote: ("0", 200)).value == "0")
    }
}
