// SourceLoadStatusTests.swift
//
// Tests for the per-source load state (see
// SourceLoadStatus.swift): the state machine's transitions
// (including a failure at each stage), the publish throttle
// under a simulated fast counter, the aggregate derivation
// over mixed sources, and the rule that reading state never
// changes it (views observe; they don't own).

import Combine
import Foundation
import Testing
@testable import iptv_ios

struct SourceLoadStatusTests {

    private func facts(hasGuide: Bool = true,
                       channelsLoaded: Bool = false,
                       guideLoaded: Bool = false,
                       channelError: String? = nil,
                       guideError: String? = nil) -> SourceLoadFacts {
        SourceLoadFacts(hasGuide: hasGuide, channelsLoaded: channelsLoaded,
                        guideLoaded: guideLoaded, channelError: channelError,
                        guideError: guideError)
    }

    // MARK: - State machine transitions

    @Test func neverLoadedIsNotLoaded() {
        let snap = SourceLoadState.snapshot(facts: facts(), progress: nil)
        #expect(snap.stage == .notLoaded)
        #expect(snap.needsLoad)
        #expect(!snap.isLoading)
    }

    @Test func channelFailureIsFailedAtChannelsStage() {
        let snap = SourceLoadState.snapshot(
            facts: facts(channelError: "The server answered 403."), progress: nil)
        #expect(snap.stage == .failed)
        #expect(snap.failedStage == .loadingChannels)
        #expect(snap.failureReason == "The server answered 403.")
    }

    @Test func channelsInFlightIsLoadingChannels() {
        let snap = SourceLoadState.snapshot(
            facts: facts(),
            progress: SourceLoadProgress(stage: .loadingChannels,
                                         channelsStored: 500, channelsTotal: 2000))
        #expect(snap.stage == .loadingChannels)
        #expect(snap.channelsStored == 500)
        #expect(snap.channelsTotal == 2000)
        #expect(snap.isLoading)
        #expect(!snap.needsLoad)
    }

    @Test func channelsLoadedGuideNeverLoadedIsGuidePending() {
        let snap = SourceLoadState.snapshot(
            facts: facts(channelsLoaded: true), progress: nil)
        #expect(snap.stage == .guidePending)
        #expect(snap.needsLoad)
    }

    @Test func guideFailureIsFailedAtGuideStage() {
        let snap = SourceLoadState.snapshot(
            facts: facts(channelsLoaded: true, guideError: "The guide host answered 500."),
            progress: nil)
        #expect(snap.stage == .failed)
        #expect(snap.failedStage == .loadingGuide)
        #expect(snap.failureReason == "The guide host answered 500.")
    }

    @Test func guideInFlightIsLoadingGuideWithCounts() {
        let snap = SourceLoadState.snapshot(
            facts: facts(channelsLoaded: true),
            progress: SourceLoadProgress(stage: .loadingGuide,
                                         guideCovered: 900, programmesStored: 3200))
        #expect(snap.stage == .loadingGuide)
        #expect(snap.guideCovered == 900)
        #expect(snap.programmesStored == 3200)
    }

    @Test func fullyLoadedIsUpToDate() {
        let snap = SourceLoadState.snapshot(
            facts: facts(channelsLoaded: true, guideLoaded: true), progress: nil)
        #expect(snap.stage == .upToDate)
        #expect(!snap.needsLoad)
        #expect(snap.failureReason == nil)
    }

    @Test func noGuideSourceIsUpToDateOnceChannelsLoad() {
        let snap = SourceLoadState.snapshot(
            facts: facts(hasGuide: false, channelsLoaded: true), progress: nil)
        #expect(snap.stage == .upToDate)
    }

    @Test func failedRefreshOfLoadedSourceStaysUpToDateButCarriesReason() {
        // A later refresh failing must not pretend the stored
        // data vanished — but the failure is carried, not hidden.
        let snap = SourceLoadState.snapshot(
            facts: facts(channelsLoaded: true, guideLoaded: true,
                         guideError: "The guide host timed out."),
            progress: nil)
        #expect(snap.stage == .upToDate)
        #expect(snap.failureReason == "The guide host timed out.")
        #expect(snap.failedStage == .loadingGuide)
        #expect(!snap.needsLoad)
    }

    @Test func inFlightProgressWinsOverStoredError() {
        // A retry in flight replaces the failed state — the
        // user is watching the new attempt, not the old failure.
        let snap = SourceLoadState.snapshot(
            facts: facts(channelError: "The server answered 403."),
            progress: SourceLoadProgress(stage: .loadingChannels, channelsStored: 10))
        #expect(snap.stage == .loadingChannels)
        #expect(snap.failureReason == nil)
    }

    // MARK: - Publish throttle

    @Test func gatePublishesFirstAndStageChangesImmediately() {
        var gate = LoadProgressPublishGate()
        let t0 = Date(timeIntervalSinceReferenceDate: 1000)
        let first = gate.offer(
            SourceLoadProgress(stage: .loadingChannels, channelsStored: 1), now: t0)
        #expect(first != nil)
        // A stage change inside the interval still publishes.
        let staged = gate.offer(
            SourceLoadProgress(stage: .loadingGuide, programmesStored: 1),
            now: t0.addingTimeInterval(0.05))
        #expect(staged?.stage == .loadingGuide)
    }

    @Test func gateThrottlesFastCounterAndFlushesLatest() {
        var gate = LoadProgressPublishGate()
        let t0 = Date(timeIntervalSinceReferenceDate: 2000)
        var publishes: [SourceLoadProgress] = []
        // 200 counter ticks over 2 simulated seconds (one per
        // 0.01s): publishes must stay at the throttle rate, not
        // the counter rate.
        for i in 0..<200 {
            let now = t0.addingTimeInterval(Double(i) * 0.01)
            if let p = gate.offer(
                SourceLoadProgress(stage: .loadingChannels, channelsStored: i), now: now) {
                publishes.append(p)
            }
            if let p = gate.flush(now: now) { publishes.append(p) }
        }
        // The final flush after the interval releases the last
        // stashed value.
        if let p = gate.flush(now: t0.addingTimeInterval(2.3)) {
            publishes.append(p)
        }
        // ~2s / 0.25s = 8 intervals + the first publish + the
        // final flush.
        #expect(publishes.count >= 5)
        #expect(publishes.count <= 12)
        // The latest value is what ends up published — nothing
        // is lost, just coalesced.
        #expect(publishes.last?.channelsStored == 199)
        #expect(gate.pending == nil)
    }

    @Test func gateDropsUnchangedValues() {
        var gate = LoadProgressPublishGate()
        let t0 = Date(timeIntervalSinceReferenceDate: 3000)
        let value = SourceLoadProgress(stage: .loadingGuide, programmesStored: 42)
        var offered = gate.offer(value, now: t0)
        #expect(offered != nil)
        // Same value later: no publish, nothing pending.
        offered = gate.offer(value, now: t0.addingTimeInterval(10))
        #expect(offered == nil)
        #expect(gate.pending == nil)
        let flushed = gate.flush(now: t0.addingTimeInterval(20))
        #expect(flushed == nil)
    }

    // MARK: - Aggregate over mixed sources

    @Test func aggregateOverMixedStates() {
        let items: [(name: String, snapshot: SourceLoadSnapshot)] = [
            ("Riverman", SourceLoadSnapshot(
                stage: .loadingGuide, hasGuide: true, programmesStored: 3200)),
            ("Broken", SourceLoadSnapshot(
                stage: .failed, hasGuide: true,
                failureReason: "The server answered 403.", failedStage: .loadingChannels)),
            ("Done", SourceLoadSnapshot(stage: .upToDate, hasGuide: true)),
            ("Fresh", SourceLoadSnapshot(stage: .notLoaded, hasGuide: true)),
        ]
        let agg = SourceLoadAggregateBuilder.build(items)
        #expect(agg.anyLoading)
        #expect(agg.loadingText?.contains("Riverman") == true)
        #expect(agg.loadingText?.contains("programmes") == true)
        #expect(agg.failedCount == 1)
        // notLoaded + failed both still need a load.
        #expect(agg.needsLoadCount == 2)
        #expect(!agg.allUpToDate)
    }

    @Test func aggregateAllUpToDateHidesBar() {
        let items: [(name: String, snapshot: SourceLoadSnapshot)] = [
            ("A", SourceLoadSnapshot(stage: .upToDate, hasGuide: true)),
            ("B", SourceLoadSnapshot(stage: .upToDate, hasGuide: false)),
        ]
        let agg = SourceLoadAggregateBuilder.build(items)
        #expect(agg.allUpToDate)
        #expect(!agg.anyLoading)
        #expect(agg.needsLoadCount == 0)
        #expect(agg.failedCount == 0)
        // No sources at all is also "nothing to show".
        #expect(SourceLoadAggregateBuilder.build([]).allUpToDate)
    }

    @Test func aggregateOfferTextNamesFailures() {
        let one: [(name: String, snapshot: SourceLoadSnapshot)] = [
            ("A", SourceLoadSnapshot(stage: .failed, failureReason: "x",
                                      failedStage: .loadingGuide)),
        ]
        #expect(SourceLoadAggregateBuilder.build(one).offerText
                == "A source failed to load.")
        let two = one + [("B", SourceLoadSnapshot(stage: .failed, failureReason: "y",
                                                  failedStage: .loadingChannels))]
        #expect(SourceLoadAggregateBuilder.build(two).offerText
                == "2 sources failed to load.")
        let pending: [(name: String, snapshot: SourceLoadSnapshot)] = [
            ("A", SourceLoadSnapshot(stage: .notLoaded)),
        ]
        #expect(SourceLoadAggregateBuilder.build(pending).offerText
                == "Some sources haven't finished loading yet.")
    }

    // MARK: - Labels

    @Test func presentationLabels() {
        #expect(SourceLoadPresentation.label(
            for: SourceLoadSnapshot(stage: .notLoaded), isVod: false) == "Not loaded")
        #expect(SourceLoadPresentation.label(
            for: SourceLoadSnapshot(stage: .loadingGuide, programmesStored: 3200),
            isVod: false) == "Loading guide… \(3200.formatted()) programmes")
        #expect(SourceLoadPresentation.label(
            for: SourceLoadSnapshot(stage: .loadingChannels,
                                    channelsStored: 10, channelsTotal: 100),
            isVod: true) == "Loading films… \(10.formatted()) of \(100.formatted())")
        #expect(SourceLoadPresentation.label(
            for: SourceLoadSnapshot(stage: .guidePending), isVod: false)
                == "Channels loaded · guide not loaded")
        #expect(SourceLoadPresentation.label(
            for: SourceLoadSnapshot(stage: .upToDate, hasGuide: true), isVod: false)
                == "Guide loaded")
        #expect(SourceLoadPresentation.label(
            for: SourceLoadSnapshot(stage: .failed, failureReason: "boom",
                                    failedStage: .loadingGuide), isVod: false)
                == "Guide load failed — boom")
    }

    // MARK: - Reads never trigger work

    @MainActor
    @Test func centerReadsDoNotChangeState() {
        let center = SourceLoadCenter()
        var emissions = 0
        let cancellable = center.$progressBySlug.sink { _ in emissions += 1 }
        center.report(slug: "p1", progress: SourceLoadProgress(
            stage: .loadingChannels, channelsStored: 5, channelsTotal: 50))
        let afterReport = emissions
        let stored = center.progressBySlug
        // Reads of every flavour the views perform: the raw
        // progress, snapshot derivations, aggregates, labels.
        for _ in 0..<10 {
            _ = center.progress(for: "p1")
            _ = center.progress(for: "missing")
            let snap = SourceLoadState.snapshot(
                facts: SourceLoadFacts(hasGuide: true, channelsLoaded: false,
                                       guideLoaded: false),
                progress: center.progress(for: "p1"))
            _ = SourceLoadAggregateBuilder.build([(name: "P", snapshot: snap)])
            _ = SourceLoadPresentation.label(for: snap, isVod: false)
        }
        #expect(center.progressBySlug == stored)
        #expect(emissions == afterReport)
        cancellable.cancel()
    }

    @MainActor
    @Test func centerFinishClearsProgressAndFailureDerivesFromFacts() {
        let center = SourceLoadCenter()
        center.report(slug: "p1", progress: SourceLoadProgress(stage: .loadingChannels))
        #expect(center.progress(for: "p1") != nil)
        center.finish(slug: "p1")
        #expect(center.progress(for: "p1") == nil)
        // After the finish, the snapshot comes from the facts —
        // a stored channel error reads as the failed state.
        let snap = SourceLoadState.snapshot(
            facts: SourceLoadFacts(hasGuide: true, channelsLoaded: false,
                                   guideLoaded: false, channelError: "nope"),
            progress: center.progress(for: "p1"))
        #expect(snap.stage == .failed)
    }
}
