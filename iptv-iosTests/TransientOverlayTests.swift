// TransientOverlayTests.swift
// Written, not run (no Xcode on the build machine).
import Foundation
import Testing
@testable import iptv_ios

@Suite struct TransientOverlayTests {
    @Test func fourSecondsOrTheStateItNamesNothingElse() {
        #expect(TransientNoticeV2.seconds == 4)
        #expect(TransientNoticeV2.isShown(timerShown: true, pinned: false))
        #expect(TransientNoticeV2.isShown(timerShown: false, pinned: true))
        // The Dec 11, 2026 bug: a healthy stream, timer
        // done, no state to name - the picture is bare.
        #expect(!TransientNoticeV2.isShown(timerShown: false, pinned: false))
    }
    @Test func anOlderToastNeverClearsANewerStatus() {
        #expect(TransientNoticeV2.shouldClear(current: "a", shown: "a"))
        #expect(!TransientNoticeV2.shouldClear(current: "b", shown: "a"))
        #expect(!TransientNoticeV2.shouldClear(current: nil, shown: "a"))
    }
}
