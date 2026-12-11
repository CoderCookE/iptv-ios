// RecentlyViewedTests.swift
import Foundation
import Testing
@testable import iptv_ios

@Suite struct RecentlyViewedTests {
    private func at(_ s: Double) -> Date { Date(timeIntervalSince1970: s) }
    @Test func mostRecentFirstAndRewatchLeads() {
        #expect(RecentlyViewedV2.orderedKeys([
            (key: "a", watchedAt: at(1)), (key: "b", watchedAt: at(2)),
            (key: "a", watchedAt: at(3))]) == ["a", "b"])
    }
    @Test func capIsThirtyAndTrimNamesTheRest() {
        let rows = (0..<40).map { (key: "k\($0)", watchedAt: at(Double($0))) }
        #expect(RecentlyViewedV2.orderedKeys(rows).count == 30)
        #expect(RecentlyViewedV2.orderedKeys(rows).first == "k39")
        #expect(Set(RecentlyViewedV2.keysToTrim(rows)) == Set((0..<10).map { "k\($0)" }))
    }
    @Test func clearIsAnEmptyList() {
        #expect(RecentlyViewedV2.orderedKeys([]).isEmpty)
        #expect(RecentlyViewedV2.emptyMessage.contains("will show up here"))
    }
    // Per-profile and kids filtering live in the scan and
    // the row keys: history keys are per profile by
    // construction, and the scan applies the kids
    // restriction before the recents clause. Pin the key
    // half here; the scan half is GuideCatalogServiceTests'
    // kids coverage over the same loop.
    @Test func historyKeysArePerProfile() {
        #expect(HistoryProfileV2.key(profileId: "p1", contentKey: "c")
            != HistoryProfileV2.key(profileId: "p2", contentKey: "c"))
    }
}
