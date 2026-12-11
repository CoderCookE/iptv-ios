import Foundation
import Testing
@testable import iptv_ios

@Suite struct KidsSnapshotTests {
    @Test func snapshotIsIndividualAndBounded() {
        #expect(KidsApprovalLogicV2.snapshotMerged(
            existing: ["a"], categoryKeys: ["a", "b", "c"]) == ["a", "b", "c"])
        #expect(KidsApprovalLogicV2.snapshotVerdict(
            newCount: 40, existingCount: 10) == nil)
        #expect(KidsApprovalLogicV2.snapshotVerdict(
            newCount: 0, existingCount: 10) != nil)
        #expect(KidsApprovalLogicV2.snapshotVerdict(
            newCount: 5000, existingCount: 0) != nil)
        #expect(KidsApprovalLogicV2.snapshotVerdict(
            newCount: 900, existingCount: 1500) != nil)
    }
}
