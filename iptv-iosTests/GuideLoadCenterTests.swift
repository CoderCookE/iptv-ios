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
            isVod: false) == "Loading guide… 12 programmes")
        #expect(SourceLoadPresentationV2.label(
            for: SourceLoadSnapshotV2(stage: .loadingGuide, guideCovered: 4),
            isVod: false) == "Loading guide… 4 channels covered")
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
