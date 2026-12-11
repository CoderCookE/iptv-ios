// PlayRequestGateTests.swift
//
// Dec 11, 2026 (Eric: click a channel, navigate away
// during the delay, "the channel will pop in later").
// The gate's whole contract: only the newest,
// uncancelled, unfinished request may present.

import Foundation
import Testing
@testable import iptv_ios

struct PlayRequestGateTests {

    @Test func walkAwayRetiresThePendingPlay() {
        var gate = PlayRequestGateV2()
        let token = gate.begin()
        #expect(gate.isCurrent(token))
        gate.cancelPending()
        #expect(!gate.isCurrent(token))
        #expect(gate.pendingToken == nil)
    }

    @Test func newerPlaySupersedesOlderWhateverLandsFirst() {
        var gate = PlayRequestGateV2()
        let slow = gate.begin()
        let newer = gate.begin()
        // The slow fetch landing last was the iPhone bug:
        // it must present nothing.
        #expect(!gate.isCurrent(slow))
        #expect(gate.isCurrent(newer))
    }

    @Test func cancelThenPlayAgainWorks() {
        var gate = PlayRequestGateV2()
        let first = gate.begin()
        gate.cancelPending()
        let second = gate.begin()
        #expect(second != first)
        #expect(gate.isCurrent(second))
        #expect(!gate.isCurrent(first))
    }

    @Test func finishedTokenCannotPresentTwice() {
        var gate = PlayRequestGateV2()
        let token = gate.begin()
        gate.finish(token)
        #expect(!gate.isCurrent(token))
        // Finishing a stale token never clears a newer
        // pending request.
        let newer = gate.begin()
        gate.finish(token)
        #expect(gate.isCurrent(newer))
    }

    @Test func openingShellCarriesTheRowsOwnName() {
        let opening = PlayOpeningV2(token: 7, title: "ABC")
        #expect(opening.id == "opening|7")
        #expect(opening.title == "ABC")
    }
}
