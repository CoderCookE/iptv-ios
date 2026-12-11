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

@Suite struct VlcInstantErrorAuditTests {
    @Test func proxyPathsLogShapeNeverQueryOrWholeSession() {
        #expect(LocalProxyServer.redactedProxyPath(
            "/play/12345678-aaaa-bbbb?u=secretstuff") == "/play/12345678")
        #expect(LocalProxyServer.redactedProxyPath("/favicon.ico") == "/favicon.ico")
    }
    @Test func vlcLineNamesConstructionWithoutCredentials() {
        let line = VlcDiagnosticsV2.line(
            proxyURL: URL(string: "http://127.0.0.1:51234/play/12345678-aaaa")!,
            cachingMilliseconds: 9000,
            originURL: "http://panel.example/live/user/pass/1.ts",
            drawableInWindow: false, drawablePresent: true)
        #expect(line.contains("127.0.0.1:51234/play/12345678"))
        #expect(line.contains(":network-caching=9000"))
        #expect(line.contains("origin .ts"))
        #expect(line.contains("NOT in a window"))
        #expect(!line.contains("pass"))
    }
    @Test func fallbackIsBoundedBothWays() {
        #expect(LiveFallbackV2.step(terminalFailuresThisOpening: 1) == .retrySamePlayer)
        #expect(LiveFallbackV2.step(terminalFailuresThisOpening: 2) == .otherPlayer)
        #expect(LiveFallbackV2.step(terminalFailuresThisOpening: 3) == .showError)
    }
}
