// VlcStartupPolicyTests.swift
//
// Tests for the VLC startup-failure decision (see
// VlcPlayback.swift). The "2 Guns" failure — play() called,
// no .playing, no .error, sheet loading forever — came from
// the gaps the policy closes: .stopped / .ended before the
// first .playing treated as no-ops, and no startup timeout
// (MobileVLCKit's play() returns nothing, so a refused play
// is silent by construction and only the timeout catches
// it). The watchdog plumbing is Task/delegate code (not
// unit-testable without a player); the DECISION is pure,
// and is what these tests pin.

import Foundation
import Testing
@testable import iptv_ios

struct VlcStartupPolicyTests {

    @Test func stoppedBeforePlayingIsAStartupFailure() {
        #expect(VlcStartupPolicy.isStartupFailure(.stopped, hasPlayed: false))
    }

    @Test func endedBeforePlayingIsAStartupFailure() {
        #expect(VlcStartupPolicy.isStartupFailure(.ended, hasPlayed: false))
    }

    @Test func stoppedAfterPlayingIsNotAStartupFailure() {
        // A stop after real playback is the user / the
        // stream ending, not a failed open — falling
        // through to another origin here would replay
        // content the user already watched.
        #expect(!VlcStartupPolicy.isStartupFailure(.stopped, hasPlayed: true))
    }

    @Test func endedAfterPlayingIsNotAStartupFailure() {
        #expect(!VlcStartupPolicy.isStartupFailure(.ended, hasPlayed: true))
    }

    @Test func transientAndErrorStatesAreNotStartupFailures() {
        // .opening / .buffering are the states a slow start
        // legitimately sits in (the watchdog, not the state
        // decision, bounds them); .error has its own
        // fall-through path; .paused is a user action.
        for state in [VlcPlayerStateClass.opening, .buffering, .playing,
                      .paused, .error, .unknown] {
            #expect(!VlcStartupPolicy.isStartupFailure(state, hasPlayed: false))
        }
    }

    @Test func timeoutLeavesRoomForColdPanels() {
        // The watchdog fires through a LOCAL proxy whose
        // upstream (an Xtream panel) can be slow to first
        // byte; the bound must be generous enough not to
        // fail sources that would have started, while still
        // turning "forever" into a recorded failure.
        #expect(VlcStartupPolicy.timeoutSeconds >= 10)
        #expect(VlcStartupPolicy.timeoutSeconds <= 120)
    }
}
