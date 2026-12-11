// SeriesHistoryProfilesTests.swift
//
// Dec 10, 2026 evening run: series grouping backfill and
// browse, per-profile history, profile PINs. Written, not
// run - no Xcode here. Serialized: grouping readiness and
// the active profile live in UserDefaults.

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

@Suite(.serialized)
struct SeriesHistoryProfilesTests {

    private func resetState() {
        let d = UserDefaults.standard
        for key in ["ready", "processed", "total", "shows", "episodes", "error", "affected",
                 "enabled", "cursorTitle", "cursorKey", "uncleanStops",
                 "passRunning", "skipped"] {
            d.removeObject(forKey: "seriesGrouping.v1." + key)
        }
        d.removeObject(forKey: AppSettingsKey.activeProfileId)
        d.removeObject(forKey: AppSettingsKey.activeProfileKind)
    }

    private func seed(_ context: ModelContext) {
        let rows: [(String, String, String)] = [
            ("vod|great s01 e01|2020", "Great Show S01 E01 - Pilot", "tv"),
            ("vod|great s01 e01 4k|2020", "Great Show S01 E01 - Pilot 4K", "tv"),
            ("vod|great s01 e02|2020", "Great Show S01 E02 - Reckoning", "tv"),
            ("vod|great s02 e01|2020", "Great Show S02E01", "tv"),
            ("vod|special|2020", "Great Show Special", "tv"),
            ("vod|film|2021", "A Film", "movies"),
        ]
        for (key, title, kind) in rows {
            context.insert(FilmV2(
                key: key, title: title, year: 2020, group: "Drama",
                kind: kind, nameSearch: title.lowercased(),
                isPlayable: true, primaryURL: "https://x.test/a.mp4",
                primaryFormat: "mp4"))
            context.insert(FilmSourceV2(
                filmKey: key, url: "https://x.test/\(key).mp4",
                format: "mp4", sourceSlug: "panel", rank: 0,
                engineRaw: "avPlayer"))
        }
        try? context.save()
    }

    private func filter(kids: KidsRestrictionV2 = KidsRestrictionV2()) -> FilmLoadFilterV2 {
        var f = FilmLoadFilterV2(
            sourceIds: ["panel"], mode: "tv", localOnly: false,
            hideWebmOnly: false, hideUnplayable: false, adultVisible: true)
        f.kidsRestriction = kids
        return f
    }

    @Test func backfillGroupsWholeAndResumes() async throws {
        resetState()
        let container = try RebuildSchema.makeContainer(inMemory: true)
        seed(ModelContext(container))
        let service = SeriesGroupingService(container: container)
        // Small pages: the pass must not care where pages fall.
        let status = await service.run(pageSize: 2)
        #expect(status.ready)
        #expect(status.showCount == 1)
        #expect(status.episodeCount == 3) // 4K variant is not an episode
        // Idempotent reconcile.
        #expect(await service.run(pageSize: 2).episodeCount == 3)

        let catalog = FilmCatalogService(container: container)
        let page = await catalog.page(filter: filter(), offset: 0, limit: 50)
        #expect(page.keys.count == 2) // one show card + the markerless special
        // Episode-title search finds the show, once.
        let found = await catalog.search(filter: filter(), query: "Reckoning")
        #expect(found.keys == ["vod|great s01 e02|2020"])
        let showSearch = await catalog.search(filter: filter(), query: "Great Show")
        #expect(showSearch.keys.count == 2) // show once + special
    }

    @Test func kidsPerTitleOnly() async throws {
        resetState()
        let container = try RebuildSchema.makeContainer(inMemory: true)
        seed(ModelContext(container))
        _ = await SeriesGroupingService(container: container).run()
        let kids = KidsRestrictionV2(
            isKids: true, approvedFilmKeys: ["vod|great s01 e02|2020"])
        // A showKey approves nothing (Eric vetoed it).
        #expect(!kids.allowsFilm("vod|great s01 e01|2020",
                                 showKey: "show|great show|2020"))
        let catalog = FilmCatalogService(container: container)
        let page = await catalog.page(filter: filter(kids: kids), offset: 0, limit: 50)
        #expect(page.keys == ["vod|great s01 e02|2020"])
    }

    @Test func seasonsVariantsAndNext() async throws {
        resetState()
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        seed(context)
        _ = await SeriesGroupingService(container: container).run()
        let rows = (try? context.fetch(FetchDescriptor<FilmV2>(
            predicate: #Predicate { $0.showKey != "" }))) ?? []
        let seasons = SeriesGroupingLogicV2.seasons(rows.map(FilmRow.init))
        #expect(seasons.map(\.season) == [1, 2])
        #expect(seasons[0].episodes.count == 2)
        #expect(seasons[0].episodes[0].variants.count == 2)
        #expect(SeriesGroupingLogicV2.nextEpisode(
            afterSeason: 1, episode: 2, in: rows.map(FilmRow.init))?.season == 2)
        #expect(SeriesGroupingLogicV2.nextEpisode(
            afterSeason: 2, episode: 1, in: rows.map(FilmRow.init)) == nil)
    }

    @Test @MainActor func historyMigrationAndIsolation() throws {
        resetState()
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        let adult = ViewingProfileV2(name: "Eric")
        let kids = ViewingProfileV2(name: "Kids")
        var settings = kids.settings; settings.kind = .kids; kids.settings = settings
        context.insert(adult); context.insert(kids)
        // Legacy shared row: bare key, no profile.
        let legacy = ResumePositionV2(key: "vod|film|2021", title: "A Film", profileId: "")
        context.insert(legacy)
        try context.save()
        WatchHistoryV2.migrateSharedHistory(context: context)
        #expect(legacy.profileId == adult.id) // never the kids profile
        #expect(legacy.contentKey == "vod|film|2021")

        let mine = ResumePositionV2(key: "vod|film|2021", profileId: kids.id)
        #expect(mine.key != legacy.key) // same film, two places
        context.insert(mine); try context.save()
        WatchHistoryV2.deleteHistory(profileId: kids.id, context: context)
        try context.save()
        let left = (try? context.fetch(FetchDescriptor<ResumePositionV2>())) ?? []
        #expect(left.map(\.profileId) == [adult.id])
    }

    @Test func syncCapsPerProfile() {
        var items: [String: SyncedResumeV2] = [:]
        for profile in ["a", "b"] {
            for i in 0..<80 {
                let id = "hist|\(profile)|vod|f\(i)|2020"
                items[id] = SyncedResumeV2(
                    syncId: id, updatedAt: Date(timeIntervalSince1970: Double(i)),
                    positionSeconds: 10, durationSeconds: 100, title: "F",
                    year: 2020, posterURL: "", group: "")
            }
        }
        let capped = SetupSyncLogicV2.cappedHistory(items, perProfile: 50, total: 250)
        #expect(capped.count == 100) // neither evicts the other
    }

    @Test func profilePinHierarchy() {
        let record = ProfilePinV2.record(pin: "1234", salt: "s")
        #expect(!record.contains("1234|") && ProfilePinV2.verify(pin: "1234", record: record))
        #expect(!ProfilePinV2.verify(pin: "9999", record: record))
        #expect(ProfilePinV2.record(pin: "123") == "")
        // Leaving kids: parent, even for a locked target.
        #expect(ProfilePinV2.requirement(
            fromKind: .kids, toKind: .standard,
            targetLocked: true, parentPinSet: true,
            requirePinToSwitch: true) == .parent)
        // Off by default (Eric, Dec 11): no exit PIN
        // unless the parent opted in; a locked adult
        // still asks its own.
        #expect(ProfilePinV2.requirement(
            fromKind: .kids, toKind: .standard,
            targetLocked: false, parentPinSet: true) == .none)
        #expect(ProfilePinV2.requirement(
            fromKind: .kids, toKind: .standard,
            targetLocked: true, parentPinSet: true) == .profileOrParent)
        // Locked otherwise: its PIN or the parent master.
        #expect(ProfilePinV2.requirement(
            fromKind: .standard, toKind: .standard,
            targetLocked: true, parentPinSet: true) == .profileOrParent)
        #expect(ProfilePinV2.requirement(
            fromKind: .standard, toKind: .kids,
            targetLocked: false, parentPinSet: true) == .none)
        #expect(ProfilePinV2.addRequirement(
            activeKind: .kids, parentPinSet: true) == .parent)
        #expect(ProfilePinV2.pauseSeconds(wrongAttempts: 3) == 30)
        // Settings round-trip: the hash syncs, approvals do not copy.
        var settings = ProfileSettings()
        settings.accessPinRecord = record
        #expect(settings.isPinLocked)
    }

    @Test func continueWatchingOnePerShow() {
        resetState()
        SeriesGroupingStateV2.save(SeriesGroupingStatusV2(ready: true))
        func snap(_ key: String, _ title: String, _ at: Double, _ pos: Double) -> ResumeSnapshotV2 {
            ResumeSnapshotV2(
                key: key, title: title, year: 2020, posterURL: "", group: "",
                positionSeconds: pos, durationSeconds: 100,
                updatedAt: Date(timeIntervalSince1970: at))
        }
        let entries = ContinueWatchingBuilderV2.entries([
            snap("a", "Great Show S01 E01", 1, 50),
            snap("b", "Great Show S01 E02", 2, 0),
            snap("c", "A Film", 3, 50),
        ])
        #expect(entries.count == 2)
        #expect(entries.contains { $0.title.contains("Up next S01 E02") })
        resetState()
    }

    // Dec 10, 2026 22:00 blocker: pace, switch, crash
    // recovery, gate. Written, not run - no Xcode here.

    @Test func paceRestsAtLeastAsLongAsThePage() {
        let pace = SeriesGroupingPaceV2.standard
        #expect(pace.restSeconds(afterWorkSeconds: 2) >= 2)
        #expect(pace.restSeconds(afterWorkSeconds: 0.01) == pace.minimumRestSeconds)
        #expect(pace.restSeconds(afterWorkSeconds: 600) == pace.maximumRestSeconds)
        #expect(pace.initialDelaySeconds >= 15) // first paint owns the store
        #expect(SeriesGroupingPaceV2.unpaced(pageSize: 2)
            .restSeconds(afterWorkSeconds: 5) == 0)
        let slowed = pace.afterUncleanStops(1)
        #expect(slowed.pageSize < pace.pageSize)
        #expect(slowed.minimumRestSeconds > pace.minimumRestSeconds)
        #expect(SeriesGroupingPaceV2.shouldRun(uncleanStops: 1, enabled: true))
        #expect(!SeriesGroupingPaceV2.shouldRun(uncleanStops: 2, enabled: true))
        #expect(!SeriesGroupingPaceV2.shouldRun(uncleanStops: 0, enabled: false))
    }

    @Test func killSwitchReturnsEpisodesAndKeepsStamps() async throws {
        resetState()
        let container = try RebuildSchema.makeContainer(inMemory: true)
        seed(ModelContext(container))
        _ = await SeriesGroupingService(container: container).run(pageSize: 2)
        #expect(SeriesGroupingStateV2.isReady())
        SeriesGroupingStateV2.setEnabled(false)
        #expect(!SeriesGroupingStateV2.isReady())
        #expect(!SeriesGroupingStateV2.status().isGrouped)
        #expect(SeriesGroupingStateV2.status().ready) // stamps kept
        // A pass while off does nothing at all.
        let off = await SeriesGroupingService(container: container).run(pageSize: 2)
        #expect(!off.enabled)
        let catalog = FilmCatalogService(container: container)
        let page = await catalog.page(filter: filter(), offset: 0, limit: 50)
        #expect(page.keys.count == 5) // episodes again, special included
        SeriesGroupingStateV2.setEnabled(true)
        #expect(SeriesGroupingStateV2.isReady())
        resetState()
    }

    @Test func twoUncleanStopsPauseUntilResume() async throws {
        resetState()
        let container = try RebuildSchema.makeContainer(inMemory: true)
        seed(ModelContext(container))
        // Two deaths mid-pass, as the next launch finds them.
        _ = SeriesGroupingStateV2.notePassStarting()
        _ = SeriesGroupingStateV2.notePassStarting() // first death counted
        let status = await SeriesGroupingService(container: container)
            .run(pageSize: 2)
        #expect(status.pausedAfterCrash)
        #expect(!status.ready) // no page ran
        SeriesGroupingStateV2.clearUncleanStops()
        let resumed = await SeriesGroupingService(container: container)
            .run(pageSize: 2)
        #expect(resumed.ready)
        #expect(resumed.showCount == 1)
        resetState()
    }

    @Test func cursorSweepResumesAndSkipsMalformed() async throws {
        resetState()
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        seed(context)
        let huge = String(repeating: "x", count: 3000) + " S01 E01"
        context.insert(FilmV2(
            key: "vod|huge", title: huge, year: 2020, group: "Drama",
            kind: "tv", nameSearch: "huge", isPlayable: true,
            primaryURL: "https://x.test/h.mp4", primaryFormat: "mp4"))
        try context.save()
        // A cursor left mid-catalog by a killed pass: the
        // sweep finishes from there, then the second sweep
        // catches what was behind it. Nothing half-flips.
        SeriesGroupingStateV2.saveCursor(
            title: "Great Show S01 E02 - Reckoning",
            key: "vod|great s01 e02|2020")
        let status = await SeriesGroupingService(container: container)
            .run(pageSize: 2)
        #expect(status.ready)
        #expect(status.showCount == 1)
        #expect(status.episodeCount == 3)
        #expect(status.skippedRows == 1)
        #expect(SeriesGroupingStateV2.cursor() == nil)
        resetState()
    }

    @Test func bulkGateIsOneAtATime() {
        let gate = BulkWorkGateV2()
        #expect(gate.tryAcquire("dedupe"))
        #expect(!gate.tryAcquire("series grouping"))
        #expect(gate.currentHolder() == "dedupe")
        gate.release("series grouping") // not the holder: no-op
        #expect(gate.currentHolder() == "dedupe")
        gate.release("dedupe")
        #expect(gate.tryAcquire("series grouping"))
        gate.loadFlowStarted()
        #expect(gate.loadsInFlight())
        gate.loadFlowEnded()
        #expect(!gate.loadsInFlight())
    }
}
