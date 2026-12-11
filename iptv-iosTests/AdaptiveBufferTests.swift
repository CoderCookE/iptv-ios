// AdaptiveBufferTests.swift
// The 25-45s adaptive buffer policy and stall detector,
// pure values driven with an injected clock.

import Foundation
import Testing
@testable import iptv_ios

@Suite struct AdaptiveBufferTests {
    @Test func laddersStayInsideTwentyFiveToFortyFive() {
        #expect(AdaptiveBufferPolicyV2.liveSteps == [25, 31, 38, 45])
        #expect(AdaptiveBufferPolicyV2.vodSteps == [35, 40, 45])
        #expect(AdaptiveBufferPolicyV2.seconds(step: 99, live: true) == 45)
        #expect(AdaptiveBufferPolicyV2.seconds(step: -1, live: false) == 35)
    }
    @Test func escalationRespectsCooldownAndCeiling() {
        #expect(AdaptiveBufferPolicyV2.escalatedStep(current: 0, live: true, secondsSinceLastStep: nil) == 1)
        #expect(AdaptiveBufferPolicyV2.escalatedStep(current: 1, live: true, secondsSinceLastStep: 10) == nil)
        #expect(AdaptiveBufferPolicyV2.escalatedStep(current: 1, live: true, secondsSinceLastStep: 120) == 2)
        #expect(AdaptiveBufferPolicyV2.escalatedStep(current: 3, live: true, secondsSinceLastStep: nil) == nil)
        #expect(AdaptiveBufferPolicyV2.escalatedStep(current: 2, live: false, secondsSinceLastStep: nil) == nil)
    }
    @Test func decayNeedsALongCleanSession() {
        #expect(AdaptiveBufferPolicyV2.decayedStep(current: 2, sessionSeconds: 1000, stalls: 0) == 1)
        #expect(AdaptiveBufferPolicyV2.decayedStep(current: 2, sessionSeconds: 1000, stalls: 1) == 2)
        #expect(AdaptiveBufferPolicyV2.decayedStep(current: 2, sessionSeconds: 60, stalls: 0) == 2)
        #expect(AdaptiveBufferPolicyV2.decayedStep(current: 0, sessionSeconds: 9999, stalls: 0) == 0)
    }
    @Test func keyIsHostAndKindOnly() {
        // Credentials live in Xtream paths; they must never
        // reach the store.
        #expect(AdaptiveBufferPolicyV2.key(
            urlString: "http://Panel.Example.com:8080/live/user/pass/1.ts?token=x",
            live: true) == "live|panel.example.com")
        #expect(AdaptiveBufferPolicyV2.key(urlString: "not a url", live: true) == nil)
    }
    @Test func stallMeansThePlayheadFrozeAfterReallyPlaying() {
        var d = StallDetectorV2()
        let start = Date(timeIntervalSince1970: 0)
        // Startup: frozen at zero is not a stall.
        #expect(!d.sample(playhead: 0, intendedPlaying: true, now: start))
        #expect(!d.sample(playhead: 0, intendedPlaying: true, now: start.addingTimeInterval(10)))
        #expect(!d.sample(playhead: 5, intendedPlaying: true, now: start.addingTimeInterval(11)))
        #expect(!d.sample(playhead: 6, intendedPlaying: true, now: start.addingTimeInterval(12)))
        // Frozen: reported once, after 2.5s, not every poll.
        #expect(!d.sample(playhead: 6, intendedPlaying: true, now: start.addingTimeInterval(13)))
        #expect(d.sample(playhead: 6, intendedPlaying: true, now: start.addingTimeInterval(16)))
        #expect(!d.sample(playhead: 6, intendedPlaying: true, now: start.addingTimeInterval(20)))
        #expect(d.stalls == 1)
        // A pause is never a stall; a seek is movement.
        #expect(!d.sample(playhead: 6, intendedPlaying: false, now: start.addingTimeInterval(60)))
        #expect(!d.sample(playhead: 600, intendedPlaying: true, now: start.addingTimeInterval(61)))
    }
    @Test func vlcCacheMovesTheRightWayWithoutTheStartDelay() {
        #expect(AdaptiveBufferPolicyV2.vlcMilliseconds(step: 0, live: true) == 6000)
        #expect(AdaptiveBufferPolicyV2.vlcMilliseconds(step: 3, live: true) == 15000)
        #expect(AdaptiveBufferPolicyV2.vlcMilliseconds(step: 0, live: false) == 10000)
    }

    @Test func recoveryLadderIsBoundedAndResets() {
        var r = RecoveryIncidentV2()
        let t = Date(timeIntervalSince1970: 0)
        #expect(r.next(now: t) == .freshSessionSameOrigin)
        #expect(r.next(now: t.addingTimeInterval(30)) == .failOrigin)
        #expect(r.next(now: t.addingTimeInterval(60)) == .failOrigin)
        // Three healthy minutes earn a fresh ladder.
        #expect(r.next(now: t.addingTimeInterval(300)) == .freshSessionSameOrigin)
        #expect(RecoveryPolicyV2.hardStallSeconds(live: true) == 12)
        #expect(RecoveryPolicyV2.hardStallSeconds(live: false) == 15)
        #expect(RecoveryIncidentV2.filmResumePosition(playhead: 603) == 600)
        #expect(RecoveryIncidentV2.filmResumePosition(playhead: 2) == 0)
    }

    @Test func variantCapProtectsWeakHardware() {
        let v = [
            HlsVariantV2(bandwidth: 25_000_000, resolution: "3840x2160", codecs: "hvc1.2.4", uri: "4k", tag: ""),
            HlsVariantV2(bandwidth: 8_000_000, resolution: "1920x1080", codecs: "avc1.640028", uri: "hd", tag: ""),
            HlsVariantV2(bandwidth: 3_000_000, resolution: "1280x720", codecs: "avc1.64001f", uri: "sd", tag: ""),
        ]
        #expect(HlsQualityV2.choose(v, mode: .best)?.uri == "4k")
        #expect(HlsQualityV2.choose(v, mode: .balanced)?.uri == "hd")
        #expect(HlsQualityV2.choose(v, mode: .saver)?.uri == "sd")
        #expect(HlsQualityV2.choose([v[0]], mode: .balanced)?.uri == "4k")
        #expect(HlsQualityV2.resolvedMode(stored: nil, lowMemory: true) == .balanced)
        #expect(HlsQualityV2.resolvedMode(stored: "best", lowMemory: true) == .best)
        #expect(HlsQualityV2.resolution(inTag: "#EXT-X-STREAM-INF:BANDWIDTH=8000000,RESOLUTION=1920x1080") == "1920x1080")
    }

    @Test func tsSanityOnlyRejectsBrokenTs() {
        var good = Data(repeating: 0, count: 188 * 4)
        for i in [0, 188, 376, 564] { good[i] = 0x47 }
        #expect(ProxySegmentSanityV2.looksPlayable(good))
        var bad = good; bad[376] = 0x00
        #expect(!ProxySegmentSanityV2.looksPlayable(bad))
        #expect(ProxySegmentSanityV2.looksPlayable(Data("ftyp".utf8)))
        #expect(ProxySegmentSanityV2.looksPlayable(Data()))
    }

    @Test func skipCapsAndSequenceContinuity() {
        #expect(ProxyTimelineV2.shouldOmit(dead: true, nextInHand: true, consecutiveSoFar: 0, omittedThisSession: 0))
        #expect(!ProxyTimelineV2.shouldOmit(dead: true, nextInHand: false, consecutiveSoFar: 0, omittedThisSession: 0))
        #expect(!ProxyTimelineV2.shouldOmit(dead: true, nextInHand: true, consecutiveSoFar: 2, omittedThisSession: 2))
        #expect(!ProxyTimelineV2.shouldOmit(dead: true, nextInHand: true, consecutiveSoFar: 0, omittedThisSession: 6))
        // Window slides past one omission: served sequence
        // does not jump.
        #expect(ProxyTimelineV2.servedMediaSequence(panel: 100, omittedBefore: 0) == 100)
        #expect(ProxyTimelineV2.servedMediaSequence(panel: 104, omittedBefore: 1) == 103)
    }
}
