// SetupSyncDiagnosticsTests.swift
//
// The Dec 19, 2026 freeze after the merge stack,
// pinned: SetupSyncEngineV2.synchronize used to persist
// its diagnostics line to UserDefaults on EVERY round,
// and the line carried the current time, so it changed
// every round. ICloudSettingsSync observes
// UserDefaults.didChangeNotification and schedules a
// push for changes it did not make itself — each round
// scheduled the next, forever, a full sync per second
// on the main actor: frozen UI, a Settings spinner that
// never settled, and constant republishing that could
// blow the stack mid-body in Settings.
//
// The defence pinned here: the line is built from facts
// only (no clock), so identical facts give an identical
// line, and synchronize writes it only when it differs
// from the stored one. A steady-state round therefore
// writes nothing to UserDefaults at all.

import Foundation
import Testing
@testable import iptv_ios

@Suite("Setup sync diagnostics line")
struct SetupSyncDiagnosticsTests {

    private func line(
        storeCreatedAt: Date? = Date(timeIntervalSince1970: 1_700_000_000),
        storeRecreated: Bool = false,
        cloudKnown: Bool = true,
        cloudPlaylists: Int = 2,
        cloudSources: Int = 3,
        restoredPlaylists: Int = 0,
        restoredSources: Int = 0,
        suppressedDeletions: Int = 0,
        mayWrite: Bool = true,
        alarm: String? = nil
    ) -> String {
        SetupSyncEngineV2.lastRunLine(
            storeCreatedAt: storeCreatedAt,
            storeRecreated: storeRecreated,
            cloudKnown: cloudKnown,
            cloudPlaylists: cloudPlaylists,
            cloudSources: cloudSources,
            restoredPlaylists: restoredPlaylists,
            restoredSources: restoredSources,
            suppressedDeletions: suppressedDeletions,
            mayWrite: mayWrite,
            alarm: alarm)
    }

    @Test("Same facts, same line — a steady-state round writes nothing")
    func deterministicForSameFacts() {
        #expect(line() == line())
        #expect(line(storeRecreated: true, mayWrite: false)
                == line(storeRecreated: true, mayWrite: false))
    }

    @Test("The line carries no wall-clock round time")
    func noRoundTimestamp() {
        // The store creation date is a fact and stays;
        // what must never appear is a per-round "now"
        // that changes while nothing else does. Two
        // rounds a minute apart are the same call here —
        // the builder takes no now at all — so equality
        // above is the pin; this checks the shape.
        #expect(line().hasPrefix("Setup sync: store created "))
        #expect(!line().contains("Setup sync Dec"))
        #expect(!line().contains("Setup sync Jan"))
    }

    @Test("Changed facts change the line, so real news still lands")
    func factsChangeTheLine() {
        #expect(line(restoredPlaylists: 1) != line())
        #expect(line(cloudKnown: false) != line())
        #expect(line(suppressedDeletions: 4) != line())
        #expect(line(mayWrite: false) != line())
        #expect(line(alarm: "Alarm.") != line())
        #expect(line(cloudPlaylists: 5) != line())
    }

    @Test("Read-only and alarm facts are stated in the line")
    func statesArePlain() {
        #expect(line(mayWrite: false)
            .contains("sync is read-only this round"))
        #expect(line(alarm: "Missing playlists.")
            .contains("Missing playlists."))
        #expect(line(cloudKnown: false)
            .contains("iCloud document not available yet"))
        #expect(line(storeRecreated: true)
            .contains("recreated since the last sync"))
    }
}
