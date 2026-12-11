// GuideLoadCenterTests.swift
//
// Milestone 4 of the rebuild (docs/REBUILD.md B.7): the
// load-status centre's guarantees, ported from v1's
// SourceLoadStatus tests. Three layers, each pinned
// separately:
//   - the snapshot state machine is PURE — every
//     transition is decided by facts + optional in-flight
//     progress, and every clause is exercised directly;
//   - the publish gate is the A.5 leash — change-only, at
//     most one publish per 0.25s per source, stage changes
//     immediate, pending values flushed once due — driven
//     with an injected clock, never a sleep;
//   - the aggregate + labels are the exact wording the
//     Guide bar and the per-source list render.

import Foundation
import Testing
@testable import iptv_ios

@Suite(.serialized)
struct GuideLoadCenterTests {

    // MARK: - Snapshot state machine

    private func facts(hasGuide: Bool = false,
                       channelsLoaded: Bool = false,
                       guideLoaded: Bool = false,
                       channelError: String? = nil,
                       guideError: String? = nil) -> SourceLoadFactsV2 {
        SourceLoadFactsV2(hasGuide: hasGuide,
                          channelsLoaded: channelsLoaded,
                          guideLoaded: guideLoaded,
                          channelError: channelError,
                          guideError: guideError)
    }

    @Test func neverLoadedIsNotLoaded() {
        let snap = SourceLoadStateV2.snapshot(facts: facts(), progress: nil)
        #expect(snap.stage == .notLoaded)
        #expect(snap.needsLoad)
        #expect(!snap.isLoading)
        #expect(snap.failureReason == nil)
    }

    @Test func neverLoadedWithChannelErrorIsFailedChannels() {
        let snap = SourceLoadStateV2.snapshot(
            facts: facts(channelError: "offline"), progress: nil)
        #expect(snap.stage == .failed)
        #expect(snap.failedStage == .loadingChannels)
        #expect(snap.failureReason == "offline")
        #expect(snap.needsLoad)
    }

    @Test func channelsInGuideNeverAttemptedIsGuidePending() {
        let snap = SourceLoadStateV2.snapshot(
            facts: facts(hasGuide: true, channelsLoaded: true), progress: nil)
        #expect(snap.stage == .guidePending)
        #expect(snap.needsLoad)
    }

    @Test func channelsInGuideFailedIsFailedGuide() {
        let snap = SourceLoadStateV2.snapshot(
            facts: facts(hasGuide: true, channelsLoaded: true,
                         guideError: "bad xml"),
            progress: nil)
        #expect(snap.stage == .failed)
        #expect(snap.failedStage == .loadingGuide)
        #expect(snap.failureReason == "bad xml")
    }

    @Test func channelsInNoGuideIsUpToDate() {
        let snap = SourceLoadStateV2.snapshot(
            facts: facts(channelsLoaded: true), progress: nil)
        #expect(snap.stage == .upToDate)
        #expect(!snap.needsLoad)
        #expect(snap.failureReason == nil)
    }

    @Test func channelsAndGuideInIsUpToDate() {
        let snap = SourceLoadStateV2.snapshot(
            facts: facts(hasGuide: true, channelsLoaded: true, guideLoaded: true),
            progress: nil)
        #expect(snap.stage == .upToDate)
        #expect(!snap.needsLoad)
    }

    @Test func laterGuideFailureIsCarriedNotDemoted() {
        // Loaded, then a refresh of the guide stage failed:
        // the stage stays upToDate and the failure rides
        // along — the state must not lie in either
        // direction.
        let snap = SourceLoadStateV2.snapshot(
            facts: facts(hasGuide: true, channelsLoaded: true, guideLoaded: true,
                         guideError: "timeout"),
            progress: nil)
        #expect(snap.stage == .upToDate)
        #expect(!snap.needsLoad)
        #expect(snap.failureReason == "timeout")
        #expect(snap.failedStage == .loadingGuide)
    }

    @Test func laterChannelFailureIsCarriedAndGuideErrorWins() {
        let channelOnly = SourceLoadStateV2.snapshot(
            facts: facts(channelsLoaded: true, channelError: "500"),
            progress: nil)
        #expect(channelOnly.stage == .upToDate)
        #expect(channelOnly.failureReason == "500")
        #expect(channelOnly.failedStage == .loadingChannels)

        let both = SourceLoadStateV2.snapshot(
            facts: facts(hasGuide: true, channelsLoaded: true, guideLoaded: true,
                         channelError: "500", guideError: "timeout"),
            progress: nil)
        #expect(both.failureReason == "timeout")
        #expect(both.failedStage == .loadingGuide)
    }

    @Test func inFlightProgressOverridesFacts() {
        // Facts say nothing is loaded; a load is in flight:
        // the progress is the state, counts included.
        let progress = SourceLoadProgressV2(
            stage: .loadingChannels, channelsStored: 40, channelsTotal: 90)
        let snap = SourceLoadStateV2.snapshot(
            facts: facts(hasGuide: true), progress: progress)
        #expect(snap.stage == .loadingChannels)
        #expect(snap.isLoading)
        #expect(snap.channelsStored == 40)
        #expect(snap.channelsTotal == 90)
        #expect(snap.hasGuide)
    }

    // MARK: - Publish gate (the A.5 leash)

    private let t0 = Date(timeIntervalSince1970: 1_000_000)

    @Test func gatePublishesFirstOfferImmediately() {
        var gate = LoadProgressPublishGateV2()
        let value = SourceLoadProgressV2(stage: .loadingChannels, channelsStored: 1)
        let offered = gate.offer(value, now: t0)
        #expect(offered == value)
        #expect(gate.lastPublished == value)
        #expect(gate.pending == nil)
    }

    @Test func gateDropsDuplicates() {
        var gate = LoadProgressPublishGateV2()
        let value = SourceLoadProgressV2(stage: .loadingChannels, channelsStored: 1)
        _ = gate.offer(value, now: t0)
        let offered = gate.offer(value, now: t0.addingTimeInterval(10))
        #expect(offered == nil)
        #expect(gate.pending == nil)
    }

    @Test func gateThrottlesWithinIntervalAndFlushReleases() {
        var gate = LoadProgressPublishGateV2()
        let first = SourceLoadProgressV2(stage: .loadingChannels, channelsStored: 1)
        let second = SourceLoadProgressV2(stage: .loadingChannels, channelsStored: 2)
        _ = gate.offer(first, now: t0)
        // Same stage, changed count, inside the interval:
        // stashed, not published.
        let offered = gate.offer(second, now: t0.addingTimeInterval(0.1))
        #expect(offered == nil)
        #expect(gate.pending == second)
        // Flush too early releases nothing…
        var flushed = gate.flush(now: t0.addingTimeInterval(0.2))
        #expect(flushed == nil)
        #expect(gate.pending == second)
        // …flush once due releases exactly the pending value.
        flushed = gate.flush(now: t0.addingTimeInterval(0.25))
        #expect(flushed == second)
        #expect(gate.lastPublished == second)
        #expect(gate.pending == nil)
    }

    @Test func gatePublishesStageChangesImmediately() {
        var gate = LoadProgressPublishGateV2()
        let channels = SourceLoadProgressV2(stage: .loadingChannels, channelsStored: 9)
        let guide = SourceLoadProgressV2(stage: .loadingGuide, programmesStored: 3)
        _ = gate.offer(channels, now: t0)
        // A stage change inside the interval still publishes
        // at once — it's what the user is looking at.
        let offered = gate.offer(guide, now: t0.addingTimeInterval(0.05))
        #expect(offered == guide)
        #expect(gate.pending == nil)
    }

    @Test func gateResetForgetsEverything() {
        var gate = LoadProgressPublishGateV2()
        let value = SourceLoadProgressV2(stage: .loadingChannels, channelsStored: 1)
        _ = gate.offer(value, now: t0)
        gate.reset()
        #expect(gate.lastPublished == nil)
        #expect(gate.pending == nil)
        // After a reset the same value publishes again —
        // a new load of the same source starts clean.
        let offered = gate.offer(value, now: t0.addingTimeInterval(0.01))
        #expect(offered == value)
    }

    // MARK: - Aggregate + labels

    @Test func aggregateOfNothingIsUpToDate() {
        let aggregate = SourceLoadAggregateBuilderV2.build([])
        #expect(aggregate.allUpToDate)
        #expect(!aggregate.anyLoading)
        #expect(aggregate.needsLoadCount == 0)
        #expect(aggregate.failedCount == 0)
    }

    @Test func aggregateCountsAndNamesFirstLoading() {
        let items: [(name: String, snapshot: SourceLoadSnapshotV2)] = [
            ("Alpha", SourceLoadSnapshotV2(stage: .upToDate)),
            ("Beta", SourceLoadSnapshotV2(stage: .notLoaded)),
            ("Gamma", SourceLoadSnapshotV2(stage: .failed)),
            ("Delta", SourceLoadSnapshotV2(
                stage: .loadingChannels, channelsStored: 5, channelsTotal: 9)),
        ]
        let aggregate = SourceLoadAggregateBuilderV2.build(items)
        #expect(!aggregate.allUpToDate)
        #expect(aggregate.needsLoadCount == 2)
        #expect(aggregate.failedCount == 1)
        #expect(aggregate.anyLoading)
        #expect(aggregate.loadingText == "Delta — Loading channels… 5 of 9")
        #expect(aggregate.offerText == "A source failed to load.")
    }

    @Test func aggregateOfferTextPluralisesFailures() {
        let items: [(name: String, snapshot: SourceLoadSnapshotV2)] = [
            ("Alpha", SourceLoadSnapshotV2(stage: .failed)),
            ("Beta", SourceLoadSnapshotV2(stage: .failed)),
        ]
        let aggregate = SourceLoadAggregateBuilderV2.build(items)
        #expect(aggregate.failedCount == 2)
        #expect(aggregate.offerText == "2 sources failed to load.")
    }

    @Test func presentationLabels() {
        #expect(SourceLoadPresentationV2.label(
            for: SourceLoadSnapshotV2(stage: .notLoaded), isVod: false) == "Not loaded")
        #expect(SourceLoadPresentationV2.label(
            for: SourceLoadSnapshotV2(stage: .loadingChannels), isVod: false)
            == "Loading channels…")
        #expect(SourceLoadPresentationV2.label(
            for: SourceLoadSnapshotV2(stage: .loadingChannels,
                                      channelsStored: 3, channelsTotal: 7),
            isVod: true) == "Loading films… 3 of 7")
        #expect(SourceLoadPresentationV2.label(
            for: SourceLoadSnapshotV2(stage: .loadingGuide, programmesStored: 12),
            isVod: false) == "Loading guide… 12 programs stored")
        #expect(SourceLoadPresentationV2.label(
            for: SourceLoadSnapshotV2(stage: .loadingGuide, guideCovered: 4),
            isVod: false) == "Loading guide… 4 channels covered, reading programs")
        #expect(SourceLoadPresentationV2.label(
            for: SourceLoadSnapshotV2(stage: .guidePending), isVod: false)
            == "Channels loaded · guide not loaded")
        #expect(SourceLoadPresentationV2.label(
            for: SourceLoadSnapshotV2(stage: .upToDate, hasGuide: true),
            isVod: false) == "Guide loaded")
        #expect(SourceLoadPresentationV2.label(
            for: SourceLoadSnapshotV2(stage: .upToDate), isVod: false) == "Loaded")
        #expect(SourceLoadPresentationV2.label(
            for: SourceLoadSnapshotV2(stage: .upToDate, hasGuide: true,
                                      failureReason: "500"),
            isVod: false) == "Guide loaded · last load failed")
        #expect(SourceLoadPresentationV2.label(
            for: SourceLoadSnapshotV2(stage: .failed, failureReason: "offline",
                                      failedStage: .loadingChannels),
            isVod: false) == "Load failed — offline")
        #expect(SourceLoadPresentationV2.label(
            for: SourceLoadSnapshotV2(stage: .failed, failureReason: "bad xml",
                                      failedStage: .loadingGuide),
            isVod: false) == "Guide load failed — bad xml")
    }

    // MARK: - The centre itself

    @Test @MainActor func centerPublishesAndFinishClears() {
        let center = GuideLoadCenter()
        let progress = SourceLoadProgressV2(stage: .loadingChannels, channelsStored: 1)
        center.report(slug: "p1", progress: progress)
        #expect(center.progress(for: "p1") == progress)
        #expect(center.progressBySlug["p1"] == progress)
        center.finish(slug: "p1")
        #expect(center.progress(for: "p1") == nil)
        #expect(center.progressBySlug.isEmpty)
    }

    @Test func factsReadOffThePlaylistRow() {
        let playlist = PlaylistV2(
            slug: "p1", name: "P1", url: "https://example.com/x.m3u",
            kind: .live, epgURL: "https://example.com/epg.xml")
        let fresh = SourceLoadFactsV2(playlist)
        #expect(fresh.hasGuide)
        #expect(!fresh.channelsLoaded)
        #expect(!fresh.guideLoaded)

        playlist.lastFetchedAt = Date()
        playlist.lastFetchError = "500"
        let loaded = SourceLoadFactsV2(playlist)
        #expect(loaded.channelsLoaded)
        #expect(loaded.channelError == "500")
    }
}

// MARK: - Chunk progress (M11d, the static Xtream load)

@Suite("Ingest chunk progress")
struct IngestChunkProgressTests {
    @Test("Entry count is the chunker's marker, exact")
    func entryCount() {
        let text = """
        #EXTM3U
        #EXTINF:-1,One
        http://h/1.ts
        #EXTINF:-1 tvg-id="x",Two #EXTINF: in a name counts as text
        http://h/2.ts
        """
        // Three markers in the bytes — the count is the
        // file's markers, and the chunk counts use the
        // same function, so done and total can never
        // disagree about what an entry is.
        #expect(IngestProgressLogicV2.entryCount(in: text) == 3)
        #expect(IngestProgressLogicV2.entryCount(in: "#EXTM3U\n") == 0)
        #expect(IngestProgressLogicV2.entryCount(in: "") == 0)
    }

    @Test("Phases read plainly, counts only when real")
    func phaseLabels() {
        func snap(_ phase: SourceLoadPhaseV2?, done: Int = 0,
                  total: Int = 0) -> SourceLoadSnapshotV2 {
            SourceLoadSnapshotV2(stage: .loadingChannels, phase: phase,
                                 channelsStored: done, channelsTotal: total)
        }
        #expect(SourceLoadPresentationV2.label(for: snap(.downloading), isVod: false)
                == "Downloading the playlist…")
        #expect(SourceLoadPresentationV2.label(
                    for: snap(.preparing, total: 103_000), isVod: false)
                .contains("103"))
        #expect(SourceLoadPresentationV2.label(
                    for: snap(.reading, done: 40_000, total: 103_000), isVod: false)
                .hasSuffix("entries"))
        #expect(SourceLoadPresentationV2.label(for: snap(.finishing), isVod: false)
                == "Finishing up…")
        // No fake percentages: only the reading phase
        // (and finishing, at the end) has a fraction.
        #expect(SourceLoadPresentationV2.fraction(for: snap(.downloading)) == nil)
        #expect(SourceLoadPresentationV2.fraction(
                    for: snap(.preparing, total: 10)) == nil)
        #expect(SourceLoadPresentationV2.fraction(
                    for: snap(.reading, done: 5, total: 10)) == 0.5)
        #expect(SourceLoadPresentationV2.fraction(
                    for: snap(.reading, done: 12, total: 10)) == 1)
        var guide = SourceLoadSnapshotV2(stage: .loadingGuide)
        guide.programmesStored = 50_000
        #expect(SourceLoadPresentationV2.fraction(for: guide) == nil)
    }

    @Test("A phase change publishes at once; counts stay leashed")
    func phaseGate() {
        var gate = LoadProgressPublishGateV2()
        let start = Date()
        let downloading = SourceLoadProgressV2(
            stage: .loadingChannels, phase: .downloading)
        // offer/flush/observe are mutating, so readings
        // are hoisted out of #expect (CI, Dec 11, 2026).
        var offered = gate.offer(downloading, now: start)
        #expect(offered == downloading)
        // Same phase, inside the interval: pending, not published.
        var reading = SourceLoadProgressV2(
            stage: .loadingChannels, phase: .reading,
            channelsStored: 0, channelsTotal: 100)
        // The phase change itself is immediate…
        offered = gate.offer(reading, now: start.addingTimeInterval(0.01))
        #expect(offered == reading)
        reading.channelsStored = 10
        offered = gate.offer(reading, now: start.addingTimeInterval(0.02))
        #expect(offered == nil)
        let flushed = gate.flush(now: start.addingTimeInterval(0.30))
        #expect(flushed == reading)
    }

    @Test("The aggregate carries the loading name and snapshot")
    func aggregateStructured() {
        let aggregate = SourceLoadAggregateBuilderV2.build([
            (name: "Panel", snapshot: SourceLoadSnapshotV2(
                stage: .loadingChannels, phase: .reading,
                channelsStored: 40_000, channelsTotal: 103_000))])
        #expect(aggregate.loadingName == "Panel")
        #expect(aggregate.loadingSnapshot?.channelsStored == 40_000)
        #expect(aggregate.loadingText?.hasPrefix("Panel — ") == true)
    }
}

@Suite struct LoadRateTrackerTests {
    @Test func nothingShownUntilRealWorkIsSeen() {
        var t = LoadRateTrackerV2()
        let start = Date(timeIntervalSince1970: 0)
        var observed = t.observe(key: "reading", count: 0, total: 100000, now: start)
        #expect(observed.rate == nil)
        observed = t.observe(key: "reading", count: 5000, total: 100000, now: start.addingTimeInterval(1))
        #expect(observed.rate == nil)
        let seen = t.observe(key: "reading", count: 20000, total: 100000, now: start.addingTimeInterval(4))
        #expect(seen.rate != nil)
        #expect(seen.eta != nil)
    }
    @Test func unknownTotalGetsARateAndNoETA() {
        var t = LoadRateTrackerV2()
        let start = Date(timeIntervalSince1970: 0)
        _ = t.observe(key: "guide", count: 0, total: 0, now: start)
        let seen = t.observe(key: "guide", count: 40000, total: 0, now: start.addingTimeInterval(5))
        #expect(seen.rate == 8000)
        #expect(seen.eta == nil)
    }
    @Test func phaseChangeAndBackwardCountsStartOver() {
        var t = LoadRateTrackerV2()
        let start = Date(timeIntervalSince1970: 0)
        _ = t.observe(key: "reading", count: 0, total: 100, now: start)
        var observed = t.observe(key: "guide", count: 50, total: 0, now: start.addingTimeInterval(9))
        #expect(observed.rate == nil)
        observed = t.observe(key: "guide", count: 10, total: 0, now: start.addingTimeInterval(12))
        #expect(observed.rate == nil)
    }
    @Test func etaIsARangeNeverFakePrecision() {
        #expect(LoadRateTrackerV2.etaText(seconds: 20) == "under a minute left")
        #expect(LoadRateTrackerV2.etaText(seconds: 600) == "about 8-14 min left")
        #expect(LoadRateTrackerV2.rateText(perSecond: 1234, noun: "entries").hasPrefix("~1"))
    }
}
