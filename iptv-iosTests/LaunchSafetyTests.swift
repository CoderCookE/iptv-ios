// LaunchSafetyTests.swift
//
// Dec 10, 2026 launch blocker: the marker, safe-mode
// decisions and store recovery paths, as pure logic.
// Written, not run - no Xcode here. Each test uses its
// own defaults suite so nothing touches real state.

import Foundation
import Testing
@testable import iptv_ios

@Suite(.serialized)
struct LaunchSafetyTests {

    private func freshDefaults() -> UserDefaults {
        let name = "launchSafety.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    @Test func firstLaunchIsCleanAndWritesTheMarker() {
        let defaults = freshDefaults()
        let assessment = LaunchMarkerV2.beginLaunch(
            defaults: defaults, stamp: "build-a")
        #expect(!assessment.safeMode)
        #expect(defaults.string(forKey: LaunchMarkerV2.markerKey) == "build-a")
    }

    @Test func aLaunchThatDiedBeforeSurvivingIsDetectedWithItsStamp() {
        let defaults = freshDefaults()
        _ = LaunchMarkerV2.beginLaunch(defaults: defaults, stamp: "build-a")
        // No noteSurvived: the bouncing icon.
        let next = LaunchMarkerV2.beginLaunch(
            defaults: defaults, stamp: "build-b")
        #expect(next.diedEarly)
        #expect(next.safeMode)
        #expect(next.previousStamp == "build-a")
        // This launch's own marker replaced it.
        #expect(defaults.string(forKey: LaunchMarkerV2.markerKey) == "build-b")
    }

    @Test func survivingClearsTheMarker() {
        let defaults = freshDefaults()
        _ = LaunchMarkerV2.beginLaunch(defaults: defaults, stamp: "build-a")
        LaunchMarkerV2.noteSurvived(defaults: defaults)
        let next = LaunchMarkerV2.beginLaunch(
            defaults: defaults, stamp: "build-b")
        #expect(!next.safeMode)
    }

    @Test func dyingMidBulkPassPausesTheNextLaunchOnce() {
        let defaults = freshDefaults()
        _ = LaunchMarkerV2.beginLaunch(defaults: defaults, stamp: "build-a")
        LaunchMarkerV2.noteSurvived(defaults: defaults)
        LaunchMarkerV2.noteBulkStarted(defaults: defaults)
        // Jetsam mid-dedupe: no noteBulkFinished.
        let next = LaunchMarkerV2.beginLaunch(
            defaults: defaults, stamp: "build-b")
        #expect(!next.diedEarly)
        #expect(next.bulkUnclean)
        #expect(next.safeMode)
        // Consumed: the flag describes the dead launch,
        // not every launch after it.
        LaunchMarkerV2.noteSurvived(defaults: defaults)
        let after = LaunchMarkerV2.beginLaunch(
            defaults: defaults, stamp: "build-c")
        #expect(!after.safeMode)
    }

    @Test func cleanBackgroundClearsBothMarkers() {
        let defaults = freshDefaults()
        _ = LaunchMarkerV2.beginLaunch(defaults: defaults, stamp: "build-a")
        LaunchMarkerV2.noteBulkStarted(defaults: defaults)
        LaunchMarkerV2.noteCleanBackground(defaults: defaults)
        let next = LaunchMarkerV2.beginLaunch(
            defaults: defaults, stamp: "build-b")
        #expect(!next.safeMode)
    }

    @Test func bannerNamesWhatHappened() {
        #expect(LaunchAssessmentV2(diedEarly: true)
            .bannerText.contains("didn't finish opening"))
        #expect(LaunchAssessmentV2(bulkUnclean: true)
            .bannerText.contains("background work"))
    }

    @Test func recoveryMovesTheStoreAndItsSidecarsOnly() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = directory.appendingPathComponent("iptv-v2.store")
        for url in StoreRecoveryV2.sidecarURLs(for: store) {
            try Data("x".utf8).write(to: url)
        }
        let bystander = directory.appendingPathComponent("other.txt")
        try Data("y".utf8).write(to: bystander)

        let backup = try StoreRecoveryV2.moveStoreAside(
            storeURL: store, now: Date(timeIntervalSince1970: 1000))
        #expect(backup == "iptv-v2.store.backup-1000")
        #expect(!FileManager.default.fileExists(atPath: store.path))
        #expect(FileManager.default.fileExists(
            atPath: directory.appendingPathComponent(backup).path))
        #expect(FileManager.default.fileExists(
            atPath: directory.appendingPathComponent(backup + "-wal").path))
        #expect(FileManager.default.fileExists(atPath: bystander.path))
    }

    @Test func recoveryToleratesMissingSidecars() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = directory.appendingPathComponent("iptv-v2.store")
        try Data("x".utf8).write(to: store)
        _ = try StoreRecoveryV2.moveStoreAside(storeURL: store)
        #expect(!FileManager.default.fileExists(atPath: store.path))
    }

    // The centre's defer/Resume wiring is deliberately
    // not driven here: beginIfNeeded reads the real
    // defaults and sets the process-wide bulk pause,
    // which would leak into the grouping suites. The
    // decisions it acts on are the pure tests above.

    @Test func bulkDeferralAndSurviveWindowsAreSane() {
        #expect(AppPreloadV2.bulkLaunchDelaySeconds >= 30)
        #expect(LaunchSafetyCenterV2.surviveSeconds >= 10)
        #expect(SeriesGroupingPaceV2.standard.initialDelaySeconds >= 20)
    }

    @Test func bulkJobsSkipUnchangedInputsAndRunOnChange() {
        let defaults = freshDefaults()
        #expect(BulkJobBookkeepingV2.shouldRun(
            job: "dedupe", fingerprint: "films=10", defaults: defaults))
        BulkJobBookkeepingV2.noteCompleted(
            job: "dedupe", fingerprint: "films=10",
            now: Date(timeIntervalSince1970: 5000), defaults: defaults)
        #expect(!BulkJobBookkeepingV2.shouldRun(
            job: "dedupe", fingerprint: "films=10", defaults: defaults))
        #expect(BulkJobBookkeepingV2.shouldRun(
            job: "dedupe", fingerprint: "films=11", defaults: defaults))
        // Jobs do not stamp each other.
        #expect(BulkJobBookkeepingV2.shouldRun(
            job: "enrichment", fingerprint: "films=10", defaults: defaults))
        #expect(BulkJobBookkeepingV2.lastCompleted(
            job: "dedupe", defaults: defaults)?
            .timeIntervalSince1970 == 5000)
    }

    @Test func bulkScansRestAtLeastTheirPageCostWithinCaps() {
        #expect(BulkJobBookkeepingV2.restSeconds(afterWorkSeconds: 1) >= 1)
        #expect(BulkJobBookkeepingV2.restSeconds(afterWorkSeconds: 60) <= 5)
        #expect(BulkJobBookkeepingV2.restSeconds(afterWorkSeconds: 0) > 0)
    }

    @Test func proxyLogLinesCarryTheirSession() {
        let entry = ProxyLogEntry(
            time: Date(), method: "GET", host: "edge.test",
            path: "/live/1.m3u8", status: 200, bytes: 10,
            note: "", sessionTag: "ABCD1234")
        #expect(entry.line.contains("[ABCD1234]"))
        let untagged = ProxyLogEntry(
            time: Date(), method: "GET", host: "edge.test",
            path: "/live/1.m3u8", status: 200, bytes: 10, note: "")
        #expect(!untagged.line.contains("["))
    }

    @Test func liveFallbackIsRetryThenOtherPlayerThenError() {
        #expect(LiveFallbackV2.step(terminalFailuresThisOpening: 1) == .retrySamePlayer)
        #expect(LiveFallbackV2.step(terminalFailuresThisOpening: 2) == .otherPlayer)
        #expect(LiveFallbackV2.step(terminalFailuresThisOpening: 3) == .showError)
        #expect(LiveFallbackV2.step(terminalFailuresThisOpening: 0) == .showError)
    }
}
