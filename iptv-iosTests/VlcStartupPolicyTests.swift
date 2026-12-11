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

    // Dec 11, 2026 (Bear): the connection sentence and
    // the routing line, pure. The dead-listener restart
    // itself is NWListener plumbing, not unit-testable
    // here; what each count combination means is.
    @Test func zeroAcceptedMeansThePlayerNeverConnected() {
        let line = ProxyConnectionReportV2.sentence(
            acceptedSinceSession: 0, sessionRequests: 0, listenerPort: 49152)
        #expect(line.contains("accepted 0 connections"))
        #expect(line.contains("never connected"))
        #expect(line.contains("49152"))
    }

    @Test func acceptedWithoutRequestIsItsOwnAnswer() {
        let line = ProxyConnectionReportV2.sentence(
            acceptedSinceSession: 2, sessionRequests: 0, listenerPort: 49152)
        #expect(line.contains("no request for this session was parsed"))
    }

    @Test func requestsPresentClearsTheProxyDoor() {
        let line = ProxyConnectionReportV2.sentence(
            acceptedSinceSession: 3, sessionRequests: 3, listenerPort: nil)
        #expect(line.contains("reached the proxy"))
        #expect(line.contains("no listener"))
    }

    @Test func routingLineNamesRawTsAndLeaksNothing() {
        let line = VlcDiagnosticsV2.routingLine(
            originURLs: ["http://host.example/live/u/p/1.ts"])
        #expect(line.contains("raw .ts"))
        #expect(!line.contains("host.example"))
        let mixed = VlcDiagnosticsV2.routingLine(
            originURLs: ["http://h/a.m3u8", "http://h/b.ts"])
        #expect(mixed.contains("fallback or a manual"))
    }
}
