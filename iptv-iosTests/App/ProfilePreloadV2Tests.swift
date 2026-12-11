// ProfilePreloadV2Tests.swift
//
// The profile window, actually used (Eric, Dec 10, 2026
// 23:02-23:04 EST). Written, not run - no Xcode here.
// What these pin: the budget split, the owed-core
// wording, the window handoff (covered channels only,
// once), bounded image wants, the TV models adopting
// the preload instead of rescanning, and the hard cap
// with the core's leash and Start now.

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

@Suite(.serialized)
@MainActor
struct ProfilePreloadV2Tests {

    @Test func budgetSplitIsEricsWindow() {
        #expect(PreloadBudgetV2.windowSeconds == 10)
        #expect(PreloadBudgetV2.coreSeconds == 15)
        #expect(PreloadBudgetV2.extraCutoffSeconds < PreloadBudgetV2.windowSeconds)
        #expect(ProfilePreloadCoreV2.mayStartExtra(elapsed: 2))
        #expect(!ProfilePreloadCoreV2.mayStartExtra(elapsed: 9.5))
    }

    @Test func owedNamesExactlyWhatIsMissing() {
        #expect(ProfilePreloadCoreV2.owed(
            scanDone: true, rowsDone: true, windowDone: true).isEmpty)
        #expect(ProfilePreloadCoreV2.owed(
            scanDone: true, rowsDone: true, windowDone: false)
            == ["guide data"])
        #expect(ProfilePreloadCoreV2.owed(
            scanDone: false, rowsDone: false, windowDone: false).count == 3)
    }

    @Test func imageWantsAreBoundedAndDeduped() {
        #expect(ProfilePreloadImagesV2.wanted(
            ["a", "", "b", "a", "c", "d"], cap: 3) == ["a", "b", "c"])
        #expect(ProfilePreloadImagesV2.wanted([], cap: 24).isEmpty)
    }

    @Test func windowCacheCoversOnceAndOnlyWhatItFetched() {
        let cache = ProfilePreloadWindowCacheV2()
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let row = ProgrammeRow(
            channelId: "a", title: "News",
            start: start, end: start.addingTimeInterval(3600))
        cache.store(channelIds: ["a", "b", "fav"], windowStart: start,
                    hours: 12, programmes: ["a": [row]])
        func signature(_ ids: [String], hours: Int = 12) -> GuideWindowSignatureV2 {
            GuideWindowSignatureV2(
                channelIds: ids, windowStart: start, hoursShown: hours,
                epgLoadingSlugs: ["x"], channelsVersion: 7)
        }
        // A channel nobody fetched is a miss, and a miss
        // consumes nothing.
        #expect(cache.take(matching: signature(["a", "zzz"])) == nil)
        #expect(cache.take(matching: signature(["a"], hours: 6)) == nil)
        // The first page is a subset (favorites rode
        // along); version and loading slugs do not matter.
        #expect(cache.take(matching: signature(["a", "b"]))?["a"] == [row])
        // Once: a later grid refetches for real.
        #expect(cache.take(matching: signature(["a", "b"])) == nil)
    }

    @Test func coreLeashAndStartNowBothEndTheWait() async {
        // Fake clock, exact slices (Dec 11, 2026): the
        // wall-clock version of this test took 2.33s for a
        // 0.35s leash on CI and its sibling 17.18s for
        // 0.3s - allowances measure the scheduler. Here a
        // broken leash fails by hundreds of slices.
        //
        // Core owed, work finishing only at 60 fake
        // seconds: the window alone does not land it, the
        // 0.35s core cap does - 4 x 100ms slices, the
        // first reading past the cap.
        let owed = PreloadCompletionV2()
        let owedClock = FakePreloadClock()
        owedClock.onSleep = { slices in
            if slices >= 600 { owed.isDone = true }
        }
        await PreloadBudgetV2.landWithin(
            seconds: 0.1, completion: owed, coreSeconds: 0.35,
            clock: owedClock.clock)
        #expect(owedClock.slices == 4)
        #expect(!owed.isDone && !owed.coreDone)
        // Core ready: lands at the 0.1s window, extras be
        // damned - 1 slice, never the 300 a wait that
        // ignored coreDone would sit out.
        let ready = PreloadCompletionV2()
        ready.coreDone = true
        let readyClock = FakePreloadClock()
        await PreloadBudgetV2.landWithin(
            seconds: 0.1, completion: ready, coreSeconds: 30,
            clock: readyClock.clock)
        #expect(readyClock.slices == 1)
        // Core landing mid-wait: held past the window
        // while owed, released the slice it arrives.
        let arriving = PreloadCompletionV2()
        let arrivingClock = FakePreloadClock()
        arrivingClock.onSleep = { slices in
            if slices == 7 { arriving.coreDone = true }
        }
        await PreloadBudgetV2.landWithin(
            seconds: 0.1, completion: arriving, coreSeconds: 30,
            clock: arrivingClock.clock)
        #expect(arrivingClock.slices == 7)
        // Start now, already pressed: zero slices.
        let skipped = PreloadCompletionV2()
        skipped.skipped = true
        let skippedClock = FakePreloadClock()
        await PreloadBudgetV2.landWithin(
            seconds: 30, completion: skipped, coreSeconds: 30,
            clock: skippedClock.clock)
        #expect(skippedClock.slices == 0)
        // Start now pressed mid-wait ends it there, core
        // still owed and all.
        let pressed = PreloadCompletionV2()
        let pressedClock = FakePreloadClock()
        pressedClock.onSleep = { slices in
            if slices == 2 { pressed.skipped = true }
        }
        await PreloadBudgetV2.landWithin(
            seconds: 30, completion: pressed, coreSeconds: 30,
            clock: pressedClock.clock)
        #expect(pressedClock.slices == 2)
    }

    @Test func tvGuideModelAdoptsThePreloadWithoutRescanning() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        context.insert(ChannelV2(
            key: "live1|a", playlistSlug: "live1", name: "Alpha",
            primaryStreamURL: "https://example.com/a.m3u8", isPlayable: true))
        try context.save()
        let model = TVChannelListModel(container: container)
        var filter = GuideFilterV2(slugs: ["live1"])
        filter.favoriteKeys = ["live1|a"]
        await model.preload(filter: filter)
        #expect(model.hasLoadedOnce)
        let version = model.channelsVersion
        // The tab's own key, favorite keys in the other
        // order a set would give: adopted, no new scan
        // (the version is the tell).
        await model.rebuild(
            key: "tab|0|0", filter: filter,
            refreshEpoch: 0, loadProgressTick: 0)
        #expect(model.channelsVersion == version)
        // A later data change rebuilds for real.
        await model.rebuild(
            key: "tab|1|0", filter: filter,
            refreshEpoch: 1, loadProgressTick: 0)
        #expect(model.channelsVersion > version)
    }

    @Test func logTimesStepsAndNamesTheOwedCore() {
        let defaults = UserDefaults(
            suiteName: "ProfilePreloadV2Tests-\(UUID().uuidString)")!
        let log = ProfilePreloadLogV2(defaults: defaults)
        log.beginRun(profileName: "Eric")
        let started = log.beginStep("Loading guide data…")
        #expect(log.currentLine == "Loading guide data…")
        log.finishStep("Guide data", since: started, detail: "3 channels")
        log.noteLanding(owed: ["guide data"])
        #expect(log.lines.contains { $0.contains("Guide data:") && $0.contains("ms") })
        #expect(log.lines.contains { $0.contains("still owed: guide data") })
        log.noteFirstPaint(rows: 300, surface: "Guide")
        log.noteFirstPaint(rows: 300, surface: "Guide")
        #expect(log.lines.filter { $0.contains("First Guide paint") }.count == 1)
    }
}

@Suite struct PlayerStateCoalescerTests {
    @Test func floodCoalescesAndChangesLogAtOnce() {
        var coalescer = PlayerStateCoalescerV2()
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        // Hoisted out of #expect: note is mutating and the
        // macro captures immutably (CI, Dec 11, 2026).
        let first = coalescer.note("playing", now: start)
        #expect(first.process)
        let second = coalescer.note("buffering", now: start)
        #expect(second.lines == ["buffering"])
        // Dozens a second: nothing logs, nothing processes.
        for index in 0..<200 {
            let noted = coalescer.note(
                "buffering", now: start.addingTimeInterval(Double(index) / 50),
                playhead: 42)
            #expect(noted.lines.isEmpty && !noted.process)
        }
        // The state moves: the summary lands first, with
        // the playhead that says time was advancing.
        let moved = coalescer.note(
            "playing", now: start.addingTimeInterval(5), playhead: 47)
        #expect(moved.process)
        #expect(moved.lines.count == 2)
        #expect(moved.lines[0].contains("repeated 200"))
        #expect(moved.lines[0].contains("47"))
        #expect(moved.lines[1] == "playing")
    }

    @Test func longStallSummarizesEveryTenSeconds() {
        var coalescer = PlayerStateCoalescerV2()
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        _ = coalescer.note("buffering", now: start)
        _ = coalescer.note("buffering", now: start.addingTimeInterval(1))
        let summary = coalescer.note(
            "buffering", now: start.addingTimeInterval(12), playhead: 10)
        #expect(summary.lines.count == 1)
        #expect(!summary.process)
    }
}

@Suite struct BoundedStartTests {
    @Test func stagesReadOffTheLog() {
        #expect(BoundedStartV2.stage(entries: [(method: String, bytes: Int, status: Int?)]()) == .playerNeverAsked)
        #expect(BoundedStartV2.stage(entries: [
            (method: "SESSION", bytes: 0, status: nil)]) == .playerNeverAsked)
        #expect(BoundedStartV2.stage(entries: [
            (method: "GET", bytes: 0, status: 502)]) == .noBytesArrived)
        #expect(BoundedStartV2.stage(entries: [
            (method: "GET", bytes: 4096, status: 200)]) == .bytesButNotReady)
    }

    @Test func checkpointsFailOnlyTheirStageUntilTheLast() {
        let live = BoundedStartV2.deadlines(live: true)
        #expect(live.count == 3)
        #expect(BoundedStartV2.shouldFail(
            stage: .playerNeverAsked, checkpoint: live[0], isLast: false))
        #expect(!BoundedStartV2.shouldFail(
            stage: .bytesButNotReady, checkpoint: live[0], isLast: false))
        #expect(!BoundedStartV2.shouldFail(
            stage: .bytesButNotReady, checkpoint: live[1], isLast: false))
        #expect(BoundedStartV2.shouldFail(
            stage: .bytesButNotReady, checkpoint: live[2], isLast: true))
        #expect(BoundedStartV2.deadlines(live: false).last!.at
            > live.last!.at)
    }
}

@Suite(.serialized)
@MainActor
struct TmdbRailsCenterTests {
    @Test func keysSeparateProfilesAndModesAndEntriesAreBounded() {
        var movies = FilmLoadFilterV2(
            sourceIds: ["v"], mode: "movies", localOnly: false,
            hideWebmOnly: false, hideUnplayable: true, adultVisible: false)
        var tv = movies; tv.mode = "tv"
        #expect(TmdbRailsCenterV2.key(profileId: "a", filter: movies)
            != TmdbRailsCenterV2.key(profileId: "b", filter: movies))
        #expect(TmdbRailsCenterV2.key(profileId: "a", filter: movies)
            != TmdbRailsCenterV2.key(profileId: "a", filter: tv))
        movies.hideUnplayable = false
        let center = TmdbRailsCenterV2()
        for index in 0..<12 {
            center.store(
                .init(rails: OnDemandTmdbRailsV2(mode: "movies", status: .loaded)),
                forKey: "k\(index)")
        }
        #expect(center.entries.count == TmdbRailsCenterV2.maxEntries)
        #expect(center.entry(forKey: "k11") != nil)
        #expect(center.entry(forKey: "k0") == nil)
    }
}
