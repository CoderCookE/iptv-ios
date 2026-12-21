// WeakStreamTests.swift
//
// The weak-stream experiment (Eric, Dec 11, 2026
// 17:24 EST: "Let's starts a branch we can try it if
// it doesn't work we can throw it away"). These pin
// the pure parts: the ladder's escalation rules and
// exact option spelling (AVDiscard numbers, read from
// libavcodec the way VlcDecodeTests pin the
// videotoolbox spelling), the facts parsing and
// badge, the store's merge, and the two free
// preventions - the weak-device variant pick and the
// known-facts origin ranking. Written, not run: no
// Xcode on the machine that wrote them.

import Foundation
import Testing
@testable import iptv_ios

struct WeakStreamTests {

    // MARK: Ladder

    private func struggling() -> WeakStreamSampleV2 {
        // 30 lost of 600 handed over = 5%, the threshold.
        WeakStreamSampleV2(displayedDelta: 570, lostDelta: 30, seconds: 5)
    }

    private func clean() -> WeakStreamSampleV2 {
        WeakStreamSampleV2(displayedDelta: 600, lostDelta: 0, seconds: 5)
    }

    @Test func autoNeedsTwoStrugglingSamplesInARow() {
        var ladder = WeakStreamLadderV2(mode: "auto")
        #expect(ladder.level == 0)
        #expect(ladder.note(struggling()) == nil)
        #expect(ladder.note(struggling()) == 1)
        #expect(ladder.level == 1)
    }

    @Test func aCleanSampleResetsTheCountNotTheLevel() {
        var ladder = WeakStreamLadderV2(mode: "auto")
        _ = ladder.note(struggling())
        _ = ladder.note(clean())
        #expect(ladder.note(struggling()) == nil)
        #expect(ladder.note(struggling()) == 1)
        // Earned levels hold for the session.
        _ = ladder.note(clean())
        _ = ladder.note(clean())
        #expect(ladder.level == 1)
    }

    @Test func smallSamplesSayNothing() {
        var ladder = WeakStreamLadderV2(mode: "auto")
        // 10 lost of 20 is 50% - and far too small to act on.
        let tiny = WeakStreamSampleV2(displayedDelta: 10, lostDelta: 10, seconds: 5)
        #expect(ladder.note(tiny) == nil)
        #expect(ladder.note(tiny) == nil)
        #expect(ladder.level == 0)
    }

    @Test func ladderTopsOutAtThree() {
        var ladder = WeakStreamLadderV2(mode: "auto")
        for _ in 0..<10 { _ = ladder.note(struggling()) }
        #expect(ladder.level == 3)
        #expect(ladder.note(struggling()) == nil)
    }

    @Test func onStartsOneLevelUp() {
        #expect(WeakStreamLadderV2(mode: "on").level == 1)
        #expect(WeakStreamLadderV2(mode: "auto").level == 0)
        #expect(WeakStreamLadderV2(mode: "banana").level == 0)
    }

    @Test func optionsPerLevelAreExact() {
        #expect(WeakStreamLadderV2.options(forLevel: 0) == [])
        #expect(WeakStreamLadderV2.options(forLevel: 1) == [":framedrop"])
        #expect(WeakStreamLadderV2.options(forLevel: 2)
            == [":framedrop", ":avcodec-skiploopfilter=8"])
        #expect(WeakStreamLadderV2.options(forLevel: 3)
            == [":framedrop", ":avcodec-skiploopfilter=32",
                ":avcodec-skip-frame=16"])
        #expect(WeakStreamLadderV2.options(forLevel: 9) == [])
    }

    // MARK: Facts

    @Test func engagedOpeningsTakeThePreRoll() {
        // The pre-roll is 45 seconds of wall clock
        // (Eric, Dec 21, 2026) — the gate is time,
        // not a measured amount of buffered content.
        #expect(WeakStreamLadderV2.preRollSeconds == 45)
        // Exactly the engaged openings take it.
        #expect(!WeakStreamLadderV2.preRollApplies(forLevel: 0))
        #expect(WeakStreamLadderV2.preRollApplies(forLevel: 1))
        #expect(WeakStreamLadderV2.preRollApplies(forLevel: 2))
        #expect(WeakStreamLadderV2.preRollApplies(forLevel: 3))
        // Level 0 — help not engaged: the learned cache
        // is used exactly. Direct streams are untouched.
        #expect(WeakStreamLadderV2.cachingMilliseconds(
            base: 5000, forLevel: 0) == 5000)
        #expect(WeakStreamLadderV2.cachingMilliseconds(
            base: 0, forLevel: 0) == 0)
        // Engaged: the cache opens to at least the
        // pre-roll window, so it cannot fill early and
        // throttle the download during the wait.
        #expect(WeakStreamLadderV2.cachingMilliseconds(
            base: 5000, forLevel: 1) == 45_000)
        #expect(WeakStreamLadderV2.cachingMilliseconds(
            base: 10_000, forLevel: 3) == 45_000)
        #expect(WeakStreamLadderV2.cachingMilliseconds(
            base: 0, forLevel: 1) == 45_000)
        // A learned base already wider than the
        // window stays as it is.
        #expect(WeakStreamLadderV2.cachingMilliseconds(
            base: 60_000, forLevel: 2) == 60_000)
    }

    @Test func codecKindsParse() {
        #expect(StreamFactsV2.codecKind(fromCodecs: "hvc1.1.6.L120,mp4a.40.2") == "HEVC")
        #expect(StreamFactsV2.codecKind(fromCodecs: "avc1.64001f,mp4a.40.2") == "H.264")
        #expect(StreamFactsV2.codecKind(fromCodecs: nil) == "")
        #expect(StreamFactsV2.codecKind(fromCodecs: "mp4a.40.2") == "")
        #expect(StreamFactsV2.codecKind(fromFourcc: "hvc1") == "HEVC")
        #expect(StreamFactsV2.codecKind(fromFourcc: "avc1") == "H.264")
        #expect(StreamFactsV2.codecKind(fromFourcc: "mp4a") == "")
    }

    @Test func badgeShowsOnlyWhatIsKnown() {
        var facts = StreamFactsV2()
        #expect(facts.badge == "")
        #expect(!facts.isKnown)
        facts.codec = "HEVC"
        facts.height = 1080
        facts.bitrateBps = 9_400_000
        #expect(facts.badge == "HEVC · 1080p · ~9 Mbps")
        facts.fps = 59.94
        facts.hdr = true
        #expect(facts.badge == "HEVC · 1080p · 60fps · ~9 Mbps · HDR")
    }

    @Test func mergeFillsBlanksAndNeverErases() {
        let known = StreamFactsV2(codec: "HEVC", height: 1080)
        let blank = StreamFactsV2()
        #expect(known.merged(with: blank) == known)
        let filled = blank.merged(with: known)
        #expect(filled.codec == "HEVC" && filled.height == 1080)
        let wider = known.merged(with: StreamFactsV2(height: 720, fps: 30))
        #expect(wider.height == 720 && wider.fps == 30 && wider.codec == "HEVC")
    }

    @Test func storeRoundTripsByHashNeverByURL() {
        let suite = "WeakStreamTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let url = "http://panel.example/movie/user/pass/123.ts"
        #expect(WeakStreamStoreV2.facts(forOrigin: url, defaults: defaults) == nil)
        WeakStreamStoreV2.remember(
            StreamFactsV2(codec: "HEVC", height: 1080),
            forOrigin: url, defaults: defaults)
        #expect(WeakStreamStoreV2.facts(forOrigin: url, defaults: defaults)?.codec == "HEVC")
        // The raw stored value must never contain the URL.
        let raw = defaults.string(forKey: WeakStreamStoreV2.factsKey) ?? ""
        #expect(!raw.contains("panel.example"))
        #expect(!raw.contains("pass"))
        WeakStreamStoreV2.setPendingLevel(2, forOrigin: url, defaults: defaults)
        #expect(WeakStreamStoreV2.pendingLevel(forOrigin: url, defaults: defaults) == 2)
        // A level never lowers.
        WeakStreamStoreV2.setPendingLevel(1, forOrigin: url, defaults: defaults)
        #expect(WeakStreamStoreV2.pendingLevel(forOrigin: url, defaults: defaults) == 2)
    }

    @Test func settingDefaultsToAutoAndOffDisables() {
        let suite = "WeakStreamTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(WeakStreamSettingsV2.currentMode(defaults: defaults) == "auto")
        #expect(WeakStreamSettingsV2.isEnabled(defaults: defaults))
        defaults.set("off", forKey: AppSettingsKey.weakStreamMode)
        #expect(!WeakStreamSettingsV2.isEnabled(defaults: defaults))
        defaults.set("banana", forKey: AppSettingsKey.weakStreamMode)
        #expect(WeakStreamSettingsV2.currentMode(defaults: defaults) == "auto")
    }

    // MARK: Origin ranking

    @Test func rankingPutsKnownH264FirstAndKnownHevcLast() {
        let facts: [String: StreamFactsV2] = [
            "a": StreamFactsV2(codec: "HEVC"),
            "b": StreamFactsV2(),
            "c": StreamFactsV2(codec: "H.264"),
            "d": StreamFactsV2(codec: "HEVC"),
        ]
        let ranked = WeakStreamOriginRankV2.ranked(
            ["a", "b", "c", "d"]) { facts[$0] }
        #expect(ranked == ["c", "b", "a", "d"])
    }

    @Test func rankingNeedsBothKindsKnown() {
        let hevcOnly: [String: StreamFactsV2] = [
            "a": StreamFactsV2(codec: "HEVC"), "b": StreamFactsV2(),
        ]
        #expect(WeakStreamOriginRankV2.ranked(["a", "b"]) { hevcOnly[$0] } == ["a", "b"])
        #expect(WeakStreamOriginRankV2.ranked(["a", "b"]) { _ in nil } == ["a", "b"])
    }

    // MARK: Weak-device variant pick

    private func variant(
        _ uri: String, _ bandwidth: Int, _ resolution: String?, _ codecs: String?
    ) -> HlsVariantV2 {
        HlsVariantV2(bandwidth: bandwidth, resolution: resolution,
                     codecs: codecs, uri: uri, tag: "")
    }

    @Test func weakPickPrefersH264UnderTheCeiling() {
        let variants = [
            variant("4k-hevc", 25_000_000, "3840x2160", "hvc1.1.6"),
            variant("hd-hevc", 9_000_000, "1920x1080", "hvc1.1.6"),
            variant("hd-h264", 8_000_000, "1920x1080", "avc1.64001f"),
            variant("sd-h264", 3_000_000, "1280x720", "avc1.64001f"),
        ]
        #expect(HlsQualityV2.chooseWeakDevice(variants)?.uri == "hd-h264")
    }

    @Test func weakPickTakesSmallestHevcWhenThatIsAllThereIs() {
        let variants = [
            variant("hd-hevc", 9_000_000, "1920x1080", "hvc1.1.6"),
            variant("sd-hevc", 4_000_000, "1280x720", "hev1.1.6"),
        ]
        #expect(HlsQualityV2.chooseWeakDevice(variants)?.uri == "sd-hevc")
        // One rung, over every cap: still chosen, never nothing.
        #expect(HlsQualityV2.chooseWeakDevice([variants[0]])?.uri == "hd-hevc")
    }

    @Test func weakPickFallsBackToBalancedWhenCodecsUndeclared() {
        let variants = [
            variant("big", 20_000_000, "3840x2160", nil),
            variant("hd", 8_000_000, "1920x1080", nil),
        ]
        #expect(HlsQualityV2.chooseWeakDevice(variants)?.uri
            == HlsQualityV2.choose(variants, mode: .balanced)?.uri)
        #expect(HlsQualityV2.chooseWeakDevice([]) == nil)
    }
}
