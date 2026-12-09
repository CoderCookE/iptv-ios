// RailFreezeTests.swift
//
// Tests for RailFreeze (OnDemandView.swift): once a rail is
// on screen, its composition is stable for the tab visit —
// background arrivals (enrichment batches, TMDB lists, later
// catalog pages outside a load) must not reorder or insert
// into it; composition changes apply only at a boundary (a
// filter/signature change, or inside a load sequence: the
// appearance gate's reload, pull-to-refresh, the
// missing-sources load).

import Testing
@testable import iptv_ios

// A note on shape: shouldApplyRails is mutating, and the
// #expect macro evaluates its expression inside a closure
// where a captured var is immutable — so every call is
// hoisted into a binding first (var applies, reassigned
// between expectations). Each call still runs exactly
// once, in the original order; only its result is bound
// before the assertion reads it.

struct RailFreezeTests {

    /// The first build under a visit key applies — there is
    /// nothing on screen to protect yet.
    @Test func firstBuildApplies() {
        var freeze = RailFreeze()
        let applies = freeze.shouldApplyRails(visitKey: "sig1")
        #expect(applies)
        #expect(freeze.appliedKey == "sig1")
    }

    /// The pop-in case: a rebuild under the SAME key, outside
    /// any sequence — an enrichment batch landing, a TMDB
    /// list arriving — may not replace the rails.
    @Test func backgroundArrivalDoesNotApply() {
        var freeze = RailFreeze()
        var applies = freeze.shouldApplyRails(visitKey: "sig1")
        #expect(applies)
        applies = freeze.shouldApplyRails(visitKey: "sig1")
        #expect(!applies)
        applies = freeze.shouldApplyRails(visitKey: "sig1")
        #expect(!applies)
    }

    /// A load sequence is a boundary: rebuilds inside it
    /// apply (the initial load's slices, a pull-to-refresh),
    /// and the freeze re-engages when it ends.
    @Test func sequenceAppliesThenRefreezes() {
        var freeze = RailFreeze()
        var applies = freeze.shouldApplyRails(visitKey: "sig1")
        #expect(applies)
        applies = freeze.shouldApplyRails(visitKey: "sig1")
        #expect(!applies)
        freeze.beginSequence()
        applies = freeze.shouldApplyRails(visitKey: "sig1")
        #expect(applies)
        applies = freeze.shouldApplyRails(visitKey: "sig1")
        #expect(applies)
        freeze.endSequence()
        applies = freeze.shouldApplyRails(visitKey: "sig1")
        #expect(!applies)
    }

    /// A filter/signature change is a boundary by itself —
    /// no sequence needed.
    @Test func signatureChangeApplies() {
        var freeze = RailFreeze()
        var applies = freeze.shouldApplyRails(visitKey: "sig1")
        #expect(applies)
        applies = freeze.shouldApplyRails(visitKey: "sig1")
        #expect(!applies)
        applies = freeze.shouldApplyRails(visitKey: "sig2")
        #expect(applies)
        applies = freeze.shouldApplyRails(visitKey: "sig2")
        #expect(!applies)
    }

    /// A dedupe pass landing mid-visit is a boundary of the
    /// same kind: On Demand wraps its dedupe-completion
    /// re-page in a sequence, so the rails apply the
    /// deduped composition exactly once, then re-freeze —
    /// before this, the pass changed the store under a
    /// frozen, stale catalog and the duplicates it merged
    /// stayed on screen for the whole visit.
    @Test func dedupeCompletionIsABoundary() {
        var freeze = RailFreeze()
        var applies = freeze.shouldApplyRails(visitKey: "sig1")   // first build
        #expect(applies)
        applies = freeze.shouldApplyRails(visitKey: "sig1")       // frozen
        #expect(!applies)
        freeze.beginSequence()                                    // dedupe landed
        applies = freeze.shouldApplyRails(visitKey: "sig1")       // re-page rebuild applies
        #expect(applies)
        freeze.endSequence()
        applies = freeze.shouldApplyRails(visitKey: "sig1")       // stable again
        #expect(!applies)
    }

    /// The full visit story: first build applies; a page
    /// landing outside a sequence does not reshuffle; tab
    /// re-entry (a sequence) applies the accumulated changes
    /// once; then it is stable again.
    @Test func visitStory() {
        var freeze = RailFreeze()
        var applies = freeze.shouldApplyRails(visitKey: "sig1")   // first build
        #expect(applies)
        applies = freeze.shouldApplyRails(visitKey: "sig1")       // enrichment lands
        #expect(!applies)
        applies = freeze.shouldApplyRails(visitKey: "sig1")       // TMDB list lands
        #expect(!applies)
        freeze.beginSequence()                                    // tab re-entry
        applies = freeze.shouldApplyRails(visitKey: "sig1")
        #expect(applies)
        freeze.endSequence()
        applies = freeze.shouldApplyRails(visitKey: "sig1")       // stable again
        #expect(!applies)
    }
}
