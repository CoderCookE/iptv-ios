// OnDemandResumeSignatureTests.swift
//
// Tests for the modal-dismiss fix (see
// OnDemandResumeSignature in OnDemandView.swift).
//
// The trace, from the code: closing a film detail mutates
// only `selectedFilm` in OnDemandView — not a derivedKey
// input, and FilmDetailView has no onDisappear and calls
// neither the catalog load nor the backfill on the way out.
// Its TMDB task writes only detail-local @State and the
// TMDB cache store (a background context the tab does not
// query). What DID reach the tab was the resume timestamp:
// derivedKey carried `resumes.first?.updatedAt`, and
// VodPlayerViewModel.saveResume stamps that field about
// once a second while a film plays and once more at stop().
// So after any playback — from the detail, or in the
// mini-player while another film's detail was open — the
// key had always moved: `.task(id: derivedKey)` restarted
// (a full rebuildDerived) and, a sheet dismissal being an
// appearance (see AppearanceLoadGate.swift), the
// appearance gate let the whole appearance load through
// again, TMDB rail loads and their spinners included.
//
// The fix keys the derived catalog on a stable signature
// of the resume SET instead. These tests drive the two
// real mechanisms the view composes — the signature and
// the AppearanceLoadGate, plus a faithful miniature of
// rebuildDerived's key guard (`lastDerivedKey`) — through
// the open / close event sequences:
//
//  - open + close, nothing watched: zero signature
//    changes, zero appearance loads, zero rebuilds.
//  - playback position ticks (updatedAt advancing on the
//    same rows): still zero of each.
//  - open + watch + close: the signature moves exactly
//    once (the watch's row appears / becomes newest / is
//    deleted at the finish), so exactly one gated reload
//    and one rebuild follow — and then it is stable again.

import Foundation
import Testing
@testable import iptv_ios

struct OnDemandResumeSignatureTests {

    /// One stored resume row, as the tab sees it: the
    /// @Query is sorted newest first, so a snapshot is the
    /// rows' keys in that order plus their stamps.
    private struct Snapshot {
        var rows: [(key: String, updatedAt: Date)]

        var keys: [String] { rows.map(\.key) }
        var signature: String { OnDemandResumeSignature.value(newestFirstKeys: keys) }
        /// The pre-fix derivedKey element, for contrast.
        var oldElement: String {
            "\(rows.first?.updatedAt.timeIntervalSinceReferenceDate ?? 0)"
        }
    }

    private let t0 = Date(timeIntervalSinceReferenceDate: 1_000)

    private func snapshot(_ rows: [(String, TimeInterval)]) -> Snapshot {
        Snapshot(rows: rows.map { (key: $0.0, updatedAt: t0.addingTimeInterval($0.1)) })
    }

    /// rebuildDerived's guard, miniaturised: a rebuild runs
    /// only when the key differs from the last built key.
    private struct RebuildGuard {
        private(set) var rebuilds = 0
        private var lastKey = ""
        mutating func rebuildIfNeeded(key: String) {
            guard key != lastKey else { return }
            lastKey = key
            rebuilds += 1
        }
    }

    // MARK: - The signature itself

    @Test func signatureIgnoresPositionTicks() {
        // The same two resume rows, before and after a
        // minute of playback ticks on the newest one: the
        // stamps moved, the set and its newest member did
        // not.
        let before = snapshot([("film-a", 100), ("film-b", 50)])
        let after = snapshot([("film-a", 160), ("film-b", 50)])
        #expect(before.signature == after.signature)
        // The old element moved on exactly this event —
        // that was the bug.
        #expect(before.oldElement != after.oldElement)
    }

    @Test func signatureChangesWhenTheSetChanges() {
        let base = snapshot([("film-a", 100)])
        // A first play adds a row (and a new newest).
        #expect(snapshot([("film-b", 200), ("film-a", 100)]).signature != base.signature)
        // Finishing a film deletes its row.
        #expect(snapshot([]).signature != base.signature)
        // Removing from Continue Watching deletes a row.
        #expect(snapshot([("film-a", 100), ("film-b", 50)]).signature
            != snapshot([("film-a", 100)]).signature)
    }

    @Test func signatureChangesWhenADifferentFilmBecomesNewest() {
        let before = snapshot([("film-a", 100), ("film-b", 50)])
        let after = snapshot([("film-b", 200), ("film-a", 100)])
        #expect(before.signature != after.signature)
        // And once film-b is newest, its own further ticks
        // change nothing.
        let later = snapshot([("film-b", 260), ("film-a", 100)])
        #expect(after.signature == later.signature)
    }

    @Test func emptySetHasAStableSignature() {
        #expect(OnDemandResumeSignature.value(newestFirstKeys: [])
            == OnDemandResumeSignature.value(newestFirstKeys: []))
    }

    // MARK: - Open + close (nothing watched)

    @Test func noOpCloseRunsNothing() {
        // The catalog state when the detail was opened…
        let state = snapshot([("film-a", 100), ("film-b", 50)])
        var gate = AppearanceLoadGate()
        var guardRail = RebuildGuard()
        gate.markLoaded(state.signature)
        guardRail.rebuildIfNeeded(key: state.signature)
        #expect(guardRail.rebuilds == 1)

        // …is the state when it closes: dismissal mutates
        // no resume row, so the appearance the dismissal
        // triggers is gated off and the derived task's key
        // is unchanged.
        let afterClose = snapshot([("film-a", 100), ("film-b", 50)])
        #expect(!gate.shouldLoad(forKey: afterClose.signature))
        guardRail.rebuildIfNeeded(key: afterClose.signature)
        #expect(guardRail.rebuilds == 1)
    }

    @Test func closeWhileAnotherFilmPlaysRunsNothing() {
        // A film is playing in the mini-player while the
        // user opens and closes a DIFFERENT film's detail:
        // its resume ticks the whole time.
        var gate = AppearanceLoadGate()
        var guardRail = RebuildGuard()
        let atOpen = snapshot([("playing-film", 100), ("older-film", 40)])
        gate.markLoaded(atOpen.signature)
        guardRail.rebuildIfNeeded(key: atOpen.signature)

        let atClose = snapshot([("playing-film", 145), ("older-film", 40)])
        #expect(!gate.shouldLoad(forKey: atClose.signature))
        guardRail.rebuildIfNeeded(key: atClose.signature)
        #expect(guardRail.rebuilds == 1)
    }

    // MARK: - Open + watch + close

    @Test func watchCloseRebuildsExactlyOnce() {
        var gate = AppearanceLoadGate()
        var guardRail = RebuildGuard()

        // Tab built with one resume row; the detail opens.
        let atOpen = snapshot([("film-a", 100)])
        gate.markLoaded(atOpen.signature)
        guardRail.rebuildIfNeeded(key: atOpen.signature)
        #expect(guardRail.rebuilds == 1)

        // The user watches film-b from the detail: its row
        // is created, then ticks about once a second, then
        // stop() stamps it once more. Across ALL of those
        // writes the signature moves exactly once — at the
        // row's creation — so the close that follows runs
        // exactly one gated reload and one rebuild, not one
        // per tick.
        var changes = 0
        var previous = atOpen.signature
        for tick in stride(from: 0, through: 60, by: 10) {
            let state = snapshot([("film-b", 200 + TimeInterval(tick)), ("film-a", 100)])
            if state.signature != previous {
                changes += 1
                previous = state.signature
            }
            guardRail.rebuildIfNeeded(key: state.signature)
        }
        #expect(changes == 1)
        #expect(guardRail.rebuilds == 2)
        #expect(gate.shouldLoad(forKey: previous))

        // After that one reload is marked, the state is
        // stable: closing anything else runs nothing.
        gate.markLoaded(previous)
        let settled = snapshot([("film-b", 300), ("film-a", 100)])
        #expect(!gate.shouldLoad(forKey: settled.signature))
        guardRail.rebuildIfNeeded(key: settled.signature)
        #expect(guardRail.rebuilds == 2)
    }

    @Test func finishingAFilmRebuildsExactlyOnce() {
        var guardRail = RebuildGuard()
        let watching = snapshot([("film-a", 100), ("film-b", 50)])
        guardRail.rebuildIfNeeded(key: watching.signature)
        // Watched to within the last 10 seconds: the row is
        // deleted (the film is finished). One change, one
        // rebuild — the catalog's Continue Watching loses
        // the entry, and nothing else moves.
        let finished = snapshot([("film-b", 50)])
        guardRail.rebuildIfNeeded(key: finished.signature)
        #expect(guardRail.rebuilds == 2)
        guardRail.rebuildIfNeeded(key: finished.signature)
        #expect(guardRail.rebuilds == 2)
    }
}
