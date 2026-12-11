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
        LaunchMarkerV2.noteBulkStarted(job: BulkJobV2.dedupe, defaults: defaults, stamp: "build-a")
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
        LaunchMarkerV2.noteBulkStarted(job: BulkJobV2.dedupe, defaults: defaults, stamp: "build-a")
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

    // Dec 10, 2026, 22:28 EST: the TV crashed a minute
    // after Resume, and the marker could not say which
    // job was running. These pin the named marker, the
    // twice-stopped hold, the build-stamp reset and the
    // small-memory guard. Written, not run.

    @Test func theMarkerNamesTheInterruptedJob() {
        let defaults = freshDefaults()
        _ = LaunchMarkerV2.beginLaunch(defaults: defaults, stamp: "build-a")
        LaunchMarkerV2.noteSurvived(defaults: defaults)
        LaunchMarkerV2.noteBulkStarted(
            job: BulkJobV2.loads, defaults: defaults, stamp: "build-a")
        let next = LaunchMarkerV2.beginLaunch(
            defaults: defaults, stamp: "build-a")
        #expect(next.interruptedJob == BulkJobV2.loads)
        #expect(next.bannerText.contains("playlist and guide loads"))
        // Consumed, like the flag it rides on.
        LaunchMarkerV2.noteSurvived(defaults: defaults)
        #expect(LaunchMarkerV2.beginLaunch(
            defaults: defaults, stamp: "build-a").interruptedJob == nil)
    }

    @Test func onlyTheMarkerOwnerClearsIt() {
        let defaults = freshDefaults()
        LaunchMarkerV2.noteBulkStarted(
            job: BulkJobV2.dedupe, defaults: defaults, stamp: "build-a")
        LaunchMarkerV2.noteBulkFinished(job: BulkJobV2.loads, defaults: defaults)
        #expect(defaults.string(forKey: LaunchMarkerV2.bulkJobKey) == BulkJobV2.dedupe)
        LaunchMarkerV2.noteBulkFinished(job: BulkJobV2.dedupe, defaults: defaults)
        #expect(defaults.string(forKey: LaunchMarkerV2.bulkJobKey) == nil)
    }

    @Test func twoStopsOnOneBuildHoldsTheJob() {
        let defaults = freshDefaults()
        #expect(BulkJobDeathsV2.recordStop(
            job: BulkJobV2.dedupe, diedStamp: "build-a",
            currentStamp: "build-a", defaults: defaults) == 1)
        #expect(BulkJobDeathsV2.count(
            job: BulkJobV2.dedupe, currentStamp: "build-a",
            defaults: defaults) < BulkJobDeathsV2.holdThreshold)
        #expect(BulkJobDeathsV2.recordStop(
            job: BulkJobV2.dedupe, diedStamp: "build-a",
            currentStamp: "build-a", defaults: defaults) == 2)
        // Other jobs are not held for dedupe's stops.
        #expect(BulkJobDeathsV2.count(
            job: BulkJobV2.loads, currentStamp: "build-a",
            defaults: defaults) == 0)
    }

    @Test func aNewBuildIsNotHeldForAnOldBuildsStops() {
        let defaults = freshDefaults()
        _ = BulkJobDeathsV2.recordStop(
            job: BulkJobV2.dedupe, diedStamp: "build-a",
            currentStamp: "build-a", defaults: defaults)
        _ = BulkJobDeathsV2.recordStop(
            job: BulkJobV2.dedupe, diedStamp: "build-a",
            currentStamp: "build-a", defaults: defaults)
        // The fix ships: the death was on build-a, this
        // is build-b, so the count does not carry.
        #expect(BulkJobDeathsV2.recordStop(
            job: BulkJobV2.dedupe, diedStamp: "build-a",
            currentStamp: "build-b", defaults: defaults) == 0)
        #expect(BulkJobDeathsV2.count(
            job: BulkJobV2.dedupe, currentStamp: "build-b",
            defaults: defaults) == 0)
    }

    @Test func finishingClearsTheStopCount() {
        let defaults = freshDefaults()
        _ = BulkJobDeathsV2.recordStop(
            job: BulkJobV2.enrichment, diedStamp: "build-a",
            currentStamp: "build-a", defaults: defaults)
        BulkJobBookkeepingV2.noteCompleted(
            job: BulkJobV2.enrichment, fingerprint: "films=1",
            defaults: defaults)
        #expect(BulkJobDeathsV2.count(
            job: BulkJobV2.enrichment, currentStamp: "build-a",
            defaults: defaults) == 0)
    }

    @Test func theMemoryGuardIsByMemoryNotPlatform() {
        // AppleTV5,3, 1.97 GB; an Apple TV 4K, 4 GB.
        #expect(BulkMemoryGuardV2.isLowMemory(physicalMemory: 2_100_000_000))
        #expect(!BulkMemoryGuardV2.isLowMemory(physicalMemory: 4_000_000_000))
        #expect(BulkMemoryGuardV2.scanPageSize(physicalMemory: 2_100_000_000)
            < BulkMemoryGuardV2.scanPageSize(physicalMemory: 8_000_000_000))
    }

    @Test func dismissingTheNoticeKeepsTheWorkHeld() {
        #expect(SafeModeNoticeV2.isVisible(isSafeMode: true, dismissed: false))
        #expect(!SafeModeNoticeV2.isVisible(isSafeMode: true, dismissed: true))
        #expect(!SafeModeNoticeV2.isVisible(isSafeMode: false, dismissed: false))
        // The words say where the work went.
        #expect(SafeModeNoticeV2.notNowLine.contains("Settings, Data"))
        let held = SafeModeNoticeV2.explanation(
            assessment: LaunchAssessmentV2(
                bulkUnclean: true, interruptedJob: BulkJobV2.dedupe),
            heldJobs: [BulkJobV2.dedupe])
        #expect(held.contains("stopped twice"))
        #expect(held.contains("on hold"))
    }

    @Test func liveFallbackIsRetryThenOtherPlayerThenError() {
        #expect(LiveFallbackV2.step(terminalFailuresThisOpening: 1) == .retrySamePlayer)
        #expect(LiveFallbackV2.step(terminalFailuresThisOpening: 2) == .otherPlayer)
        #expect(LiveFallbackV2.step(terminalFailuresThisOpening: 3) == .showError)
        #expect(LiveFallbackV2.step(terminalFailuresThisOpening: 0) == .showError)
    }
}
