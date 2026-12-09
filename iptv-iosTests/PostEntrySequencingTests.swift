// PostEntrySequencingTests.swift
//
// Tests for the post-entry sequencing discipline (Dec 8):
// the deferred TMDB enrichment pass must not run
// concurrently with the post-entry dedupe pass — at pop-in
// the two store passes plus catalog paging saturated every
// core (Eric's 200% spike). The sequencing rides on
// BackfillCoordinator's single-flight join (PlaylistLoader):
// a caller arriving while a run is in flight awaits THAT
// run instead of starting a second one, so enrichment's
// `await dedupeFilmsShared` returns only when the dedupe
// has actually finished. These tests pin the join.

import Testing
@testable import iptv_ios

@MainActor
struct PostEntrySequencingTests {

    /// A second caller for the same kind, arriving while the
    /// first run is in flight, joins it: its work never runs,
    /// and it returns only after the first run finished.
    @Test func concurrentCallerJoinsTheInFlightRun() async {
        let coordinator = BackfillCoordinator()
        var events: [String] = []
        var firstStarted = false

        let first = Task {
            await coordinator.runOnce(kind: "filmDedupe") {
                firstStarted = true
                events.append("first-start")
                try? await Task.sleep(nanoseconds: 200_000_000)
                events.append("first-end")
            }
        }
        // Wait until the first run is actually in flight
        // (bounded poll; the sleep yields the main actor).
        for _ in 0..<100 where !firstStarted {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        #expect(firstStarted)

        let second = Task {
            await coordinator.runOnce(kind: "filmDedupe") {
                events.append("second-ran")
            }
            events.append("second-returned")
        }
        await first.value
        await second.value

        // The second caller joined: its work never ran, and
        // it returned only after the first run ended.
        #expect(events == ["first-start", "first-end", "second-returned"])
    }

    /// A caller arriving AFTER a run finished starts a fresh
    /// one — the join is single-flight, not a once-ever flag,
    /// so a later refresh's dedupe still runs.
    @Test func callerAfterCompletionStartsAFreshRun() async {
        let coordinator = BackfillCoordinator()
        var runs = 0
        await coordinator.runOnce(kind: "filmDedupe") { runs += 1 }
        await coordinator.runOnce(kind: "filmDedupe") { runs += 1 }
        #expect(runs == 2)
    }

    /// Different kinds do not block each other: the film
    /// backfill and the dedupe are separate flights.
    @Test func differentKindsAreIndependentFlights() async {
        let coordinator = BackfillCoordinator()
        var events: [String] = []
        var dedupeStarted = false
        let dedupe = Task {
            await coordinator.runOnce(kind: "filmDedupe") {
                dedupeStarted = true
                try? await Task.sleep(nanoseconds: 150_000_000)
                events.append("dedupe-end")
            }
        }
        for _ in 0..<100 where !dedupeStarted {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        #expect(dedupeStarted)
        await coordinator.runOnce(kind: "films") {
            events.append("films-ran")
        }
        await dedupe.value
        // The films run completed while dedupe was still in
        // flight — it did not wait for the other kind.
        #expect(events == ["films-ran", "dedupe-end"])
    }
}
