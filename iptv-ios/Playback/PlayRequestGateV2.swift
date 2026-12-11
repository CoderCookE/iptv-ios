// PlayRequestGateV2.swift
//
// One pending play, owned (Dec 11, 2026, Eric: "there
// is a delay when you click into a channel and you can
// navigate away, when you navigate the channel will
// pop in later").
//
// The race, from code: both presenters awaited the
// store BEFORE presenting anything. TVPlaybackPresenter
// resolved channelPlayData (a new ModelContext and four
// indexed fetches on a store that may be mid-ingest on
// a 2-core A8, plus a Keychain read) and only then set
// the cover item; its generation counter dropped a
// play superseded by ANOTHER play, but nothing dropped
// one the user simply walked away from, and because
// nothing was on screen, walking away was easy. The
// iPhone centre had no generation at all: two taps
// raced, and the slower fetch won the sheet.
//
// The fix has two halves and this is the shared one:
// every play request takes a token here; a newer
// request, an explicit cancel, or a tab change retires
// it; a resolution that lands for a retired token
// presents nothing. The other half is presentation:
// each platform puts its opening shell on screen in
// the same beat as the tap (name, spinner, a working
// Cancel / Menu), so the delay is visible loading
// instead of a dead remote, and there is no surface
// left to navigate away on. A shell dismissed by the
// system is caught too - the presenters check the
// shell they opened is still the one standing.
//
// Pure values, so the race is pinned by tests instead
// of by timing on a device.

import Foundation

/// What the opening shell shows while the store
/// answers: which request it is, and the name the
/// row already knew (first frame needs no store).
nonisolated struct PlayOpeningV2: Equatable, Sendable, Identifiable {
    var token: Int
    var title: String
    var id: String { "opening|\(token)" }
}

nonisolated struct PlayRequestGateV2: Equatable, Sendable {
    private(set) var generation = 0
    /// The token still resolving, if any.
    private(set) var pendingToken: Int?

    /// A new play request. Any older pending request
    /// is retired by construction: its token can never
    /// be current again.
    mutating func begin() -> Int {
        generation += 1
        pendingToken = generation
        return generation
    }

    /// The user left - Cancel, Menu, a tab change, a
    /// profile switch. Nothing pending may present.
    mutating func cancelPending() {
        generation += 1
        pendingToken = nil
    }

    /// May this resolution present? Only the newest,
    /// uncancelled request may.
    func isCurrent(_ token: Int) -> Bool {
        pendingToken == token
    }

    /// The current request presented (or refused):
    /// nothing is pending any more, and its token
    /// cannot present twice.
    mutating func finish(_ token: Int) {
        if pendingToken == token { pendingToken = nil }
    }
}
