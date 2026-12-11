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
        // Mutating calls are hoisted out of #expect
        // throughout: the macro captures its argument
        // immutably, so a mutating member inside it does
        // not compile (CI, Dec 11, 2026 - the suite's
        // first real compiler).
        var stalled = d.sample(playhead: 0, intendedPlaying: true, now: start)
        #expect(!stalled)
        stalled = d.sample(playhead: 0, intendedPlaying: true, now: start.addingTimeInterval(10))
        #expect(!stalled)
        stalled = d.sample(playhead: 5, intendedPlaying: true, now: start.addingTimeInterval(11))
        #expect(!stalled)
        stalled = d.sample(playhead: 6, intendedPlaying: true, now: start.addingTimeInterval(12))
        #expect(!stalled)
        // Frozen: reported once, after 2.5s, not every poll.
        stalled = d.sample(playhead: 6, intendedPlaying: true, now: start.addingTimeInterval(13))
        #expect(!stalled)
        stalled = d.sample(playhead: 6, intendedPlaying: true, now: start.addingTimeInterval(16))
        #expect(stalled)
        stalled = d.sample(playhead: 6, intendedPlaying: true, now: start.addingTimeInterval(20))
        #expect(!stalled)
        #expect(d.stalls == 1)
        // A pause is never a stall; a seek is movement.
        stalled = d.sample(playhead: 6, intendedPlaying: false, now: start.addingTimeInterval(60))
        #expect(!stalled)
        stalled = d.sample(playhead: 600, intendedPlaying: true, now: start.addingTimeInterval(61))
        #expect(!stalled)
    }
    @Test func vlcCacheMovesTheRightWayWithoutTheStartDelay() {
        #expect(AdaptiveBufferPolicyV2.vlcMilliseconds(step: 0, live: true) == 6000)
        #expect(AdaptiveBufferPolicyV2.vlcMilliseconds(step: 3, live: true) == 15000)
        #expect(AdaptiveBufferPolicyV2.vlcMilliseconds(step: 0, live: false) == 10000)
    }

    @Test func recoveryLadderIsBoundedAndResets() {
        var r = RecoveryIncidentV2()
        let t = Date(timeIntervalSince1970: 0)
        var step = r.next(now: t)
        #expect(step == .freshSessionSameOrigin)
        step = r.next(now: t.addingTimeInterval(30))
        #expect(step == .failOrigin)
        step = r.next(now: t.addingTimeInterval(60))
        #expect(step == .failOrigin)
        // Three healthy minutes earn a fresh ladder.
        step = r.next(now: t.addingTimeInterval(300))
        #expect(step == .freshSessionSameOrigin)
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

    @Test func runwayIsTheTargetInsideTheWindow() {
        // ABC shape: 6 x 6s. Target 25 fits; 45 clamps to
        // the window minus the expiring segment.
        #expect(ProxyRunwayV2.startOffsetSeconds(
            target: 25, durations: [6, 6, 6, 6, 6, 6]) == 25)
        #expect(ProxyRunwayV2.startOffsetSeconds(
            target: 45, durations: [6, 6, 6, 6, 6, 6]) == 30)
        #expect(ProxyRunwayV2.startOffsetSeconds(
            target: 25, durations: [6, 6, 6]) == nil)
        #expect(ProxyRunwayV2.tag(offsetSeconds: 25)
            == "#EXT-X-START:TIME-OFFSET=-25.0,PRECISE=NO")
    }

    @Test func streamNumbersNameASlowPipe() {
        var numbers = ProxyStreamNumbersV2()
        // 5.28 MB 6s segments taking 7.5s each: slower
        // than they play, whatever the buffer target.
        for _ in 0..<4 {
            numbers.noteFetch(bytes: 5_280_000, seconds: 7.5, duration: 6,
                              redirected: true, headSeconds: 0.4)
        }
        #expect(numbers.arrivingSlowerThanPlaying)
        #expect(numbers.summary.contains("avg fetch 7.5s for 6.0s segments"))
        #expect(numbers.summary.contains("4/4 redirected"))
        #expect(numbers.summary.contains("head avg 400ms"))
        #expect(numbers.summary.contains("no buffer size can fix this pipe"))
        // No declared variant: the stream rate is inferred,
        // and there is nothing to step down to.
        #expect(numbers.streamBps > 7_000_000)
        #expect(numbers.stepDownCeiling == nil)
        numbers.variantBitrate = 8_000_000
        numbers.variantsOffered = 3
        #expect(numbers.stepDownCeiling != nil)
        #expect((numbers.stepDownCeiling ?? 0) < 8_000_000)
    }

    @Test func fastPipeEarnsNoStepDownOrVerdict() {
        var numbers = ProxyStreamNumbersV2()
        for _ in 0..<4 {
            numbers.noteFetch(bytes: 5_280_000, seconds: 1.5, duration: 6,
                              redirected: false, headSeconds: 0.08)
        }
        numbers.variantBitrate = 8_000_000
        numbers.variantsOffered = 3
        #expect(!numbers.arrivingSlowerThanPlaying)
        #expect(numbers.stepDownCeiling == nil)
        #expect(!numbers.summary.contains("no buffer size"))
    }

    @Test func recoveryWaitsOnceForADeliveringPipe() {
        #expect(RecoveryPolicyV2.shouldDefer(
            secondsSinceUpstreamByte: 1, alreadyDeferred: false))
        #expect(!RecoveryPolicyV2.shouldDefer(
            secondsSinceUpstreamByte: 1, alreadyDeferred: true))
        #expect(!RecoveryPolicyV2.shouldDefer(
            secondsSinceUpstreamByte: 30, alreadyDeferred: false))
        #expect(!RecoveryPolicyV2.shouldDefer(
            secondsSinceUpstreamByte: nil, alreadyDeferred: false))
    }

    @Test func playbackPausesOnlySmallHardware() {
        #expect(BulkWorkPauseV2.playbackPauses(sessions: 1, lowMemory: true))
        #expect(!BulkWorkPauseV2.playbackPauses(sessions: 1, lowMemory: false))
        #expect(!BulkWorkPauseV2.playbackPauses(sessions: 0, lowMemory: true))
    }
}
