// TmdbRailsScrollHistoryTests.swift
//
// Dec 10, 2026 evening, Eric's run of reports: TMDB
// rails missing and On Demand jumping to All titles,
// delete recently watched, slow Settings categories,
// XXX Adult missing from the Guide (his diagnosis: the
// country filter), the samples' Adult renamed, and a
// build stamp that moves. Written, not run - no Xcode
// on the build machine. RUN THIS SUITE FIRST.

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

@Suite(.serialized)
@MainActor
struct TmdbRailsScrollHistoryTests {

    // MARK: - TMDB rails: the missing caller

    private final class FetchLog: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var paths: [String] = []
        func note(_ path: String) {
            lock.lock(); paths.append(path); lock.unlock()
        }
    }

    private nonisolated static func tmdbJSON(_ title: String) -> Data {
        Data("""
        {"results":[{"id":7,"title":"\(title)","release_date":"2026-01-01","vote_average":8.0}]}
        """.utf8)
    }

    @Test func railListsFetchAndCacheWhatTheWarmNeverCould() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let log = FetchLog()
        let service = TmdbServiceV2(
            container: container,
            fetcher: { request in
                log.note(request.path)
                return Self.tmdbJSON("Dune")
            },
            keyProvider: { "test-key" })
        // The old path, pinned as the bug: cache-only reads
        // over a cache nothing populated are empty.
        let coldWarm = await service.cachedTrending(mode: "movies")
        #expect(coldWarm.isEmpty)

        let lists = await service.railLists(mode: "movies")
        #expect(lists.trending.map(\.displayTitle) == ["Dune"])
        #expect(lists.curated.count == 4)
        #expect(log.paths.count == 5)
        // Cache-first: the second read is free, and the
        // warm can see it now.
        let again = await service.railLists(mode: "movies")
        #expect(again.trending.count == 1)
        #expect(log.paths.count == 5)
        let warm = await service.cachedTrending(mode: "movies")
        #expect(warm.map(\.displayTitle) == ["Dune"])

        let rails = OnDemandTmdbRailsV2.finished(
            mode: "movies", trending: lists.trending, curated: lists.curated)
        #expect(rails.status == .loaded)
        #expect(rails.featured?.displayTitle == "Dune")
        #expect(rails.statusMessage == nil)
    }

    @Test func tmdbRailsStatesAreHonest() {
        let noKey = OnDemandTmdbRailsV2(mode: "movies", status: .noKey)
        #expect(noKey.statusMessage?.contains("Settings") == true)
        let loading = OnDemandTmdbRailsV2(mode: "movies", status: .loading)
        #expect(loading.statusMessage != nil)
        // A key, no answer, nothing cached: named, not dropped.
        let empty = OnDemandTmdbRailsV2.finished(
            mode: "tv", trending: [], curated: [])
        #expect(empty.status == .unavailable)
        #expect(empty.statusMessage != nil)
    }

    @Test func libraryMatchIsOneIndexedFilterCheckedFetch() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        for (key, title, slug) in [("a", "Dune", "river"), ("b", "Hidden Film", "off")] {
            context.insert(FilmV2(
                key: key, title: title, year: 2026, group: "Movies",
                kind: "movies", nameSearch: title.lowercased(),
                isPlayable: true, primaryURL: "https://x.example/\(key).mp4",
                primaryFormat: "mp4"))
            context.insert(FilmSourceV2(
                filmKey: key, url: "https://x.example/\(slug)/\(key).mp4",
                format: "mp4", sourceSlug: slug, rank: 0, engineRaw: "avPlayer"))
        }
        try context.save()
        let filter = FilmLoadFilterV2(
            sourceIds: ["river"], mode: "movies", localOnly: false,
            hideWebmOnly: false, hideUnplayable: true, adultVisible: false)
        let matched = await FilmCatalogService(container: container)
            .libraryRows(titled: ["Dune", "Hidden Film", "Not There"], filter: filter)
        // The switched-off source's film is not "in your library".
        #expect(matched.rows.map(\.key) == ["a"])
        #expect(!matched.ranOnMainThread)
    }

    // MARK: - Scroll: ticks coalesce, nothing shrinks

    @Test func ticksCoalesceAndOnlyAFilterChangeCancels() {
        var coordinator = OnDemandRebuildCoordinatorV2()
        let first = coordinator.request(key: "movies|tick1", filter: "movies")
        #expect(first == .start(generation: 1, cancelCurrent: false))
        // Load ticks under the same filter: remembered, not acted on.
        let tick = coordinator.request(key: "movies|tick2", filter: "movies")
        #expect(tick == .coalesced)
        let tick2 = coordinator.request(key: "movies|tick3", filter: "movies")
        #expect(tick2 == .coalesced)
        let pending = coordinator.finished(generation: 1)
        #expect(pending == "movies|tick3")
        // The swap is the one cancellation.
        let again = coordinator.request(key: "movies|tick3", filter: "movies")
        #expect(again == .start(generation: 2, cancelCurrent: false))
        let swap = coordinator.request(key: "tv|tick3", filter: "tv")
        #expect(swap == .start(generation: 3, cancelCurrent: true))
        // The cancelled generation finishing late schedules nothing.
        let stale = coordinator.finished(generation: 2)
        #expect(stale == nil)
        #expect(coordinator.isInFlight)
    }

    @Test func aReReadNeverShrinksTheScreen() {
        // The jump itself: 1,200 fresh rows must not replace
        // a held catalog of hundreds of thousands.
        #expect(!OnDemandCatalogPublishV2.shouldPublish(
            heldCount: 400_000, incomingCount: 1_200,
            sameFilter: true, isComplete: false))
        #expect(OnDemandCatalogPublishV2.shouldPublish(
            heldCount: 400_000, incomingCount: 400_000,
            sameFilter: true, isComplete: false))
        // A complete read always publishes (a source can shrink);
        // a different filter always does (the deliberate reset).
        #expect(OnDemandCatalogPublishV2.shouldPublish(
            heldCount: 400_000, incomingCount: 12,
            sameFilter: true, isComplete: true))
        #expect(OnDemandCatalogPublishV2.shouldPublish(
            heldCount: 400_000, incomingCount: 1_200,
            sameFilter: false, isComplete: false))
        #expect(!OnDemandCatalogPublishV2.shouldInvalidateRails(sameFilter: true))
        #expect(OnDemandCatalogPublishV2.shouldInvalidateRails(sameFilter: false))
    }

    // MARK: - Watch history deletion

    @Test func removeAndClearKeepTheTwoHalvesApart() throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        // A named profile throughout, never the active id
        // in shared UserDefaults: suites run in parallel
        // and a profile suite holding an id there mid-test
        // re-keyed these rows under it (Dec 11, 2026 CI).
        context.insert(ResumePositionV2(
            key: "film|1", positionSeconds: 600, durationSeconds: 3600,
            title: "One", profileId: "p1"))
        context.insert(ResumePositionV2(
            key: "film|2", positionSeconds: 60, durationSeconds: 3600,
            title: "Two", profileId: "p1"))
        context.insert(RecentlyWatchedV2(
            key: "chan|1", name: "News", profileId: "p1"))
        context.insert(FavoriteV2(
            key: "chan|1", name: "News", profileId: "p1"))
        try context.save()

        WatchHistoryV2.removeFilm(
            key: "film|1", context: context, profileId: "p1")
        var resumes = try context.fetch(FetchDescriptor<ResumePositionV2>())
        #expect(resumes.map(\.key) == ["hist|p1|film|2"])
        // Clearing films leaves channels and favourites.
        WatchHistoryV2.clearFilms(context: context, profileId: "p1")
        resumes = try context.fetch(FetchDescriptor<ResumePositionV2>())
        #expect(resumes.isEmpty)
        #expect(try context.fetch(FetchDescriptor<RecentlyWatchedV2>()).count == 1)
        #expect(try context.fetch(FetchDescriptor<FavoriteV2>()).count == 1)
        WatchHistoryV2.clearChannels(context: context, profileId: "p1")
        #expect(try context.fetch(FetchDescriptor<RecentlyWatchedV2>()).isEmpty)
        #expect(try context.fetch(FetchDescriptor<FavoriteV2>()).count == 1)
    }

    @Test func aDeletedResumeTombstonesAndDoesNotResurrect() {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        func day(_ n: Double) -> Date { t0.addingTimeInterval(n * 86_400) }
        let item = SyncedResumeV2(
            syncId: "film|1", updatedAt: day(2), positionSeconds: 600,
            durationSeconds: 3600, title: "One", year: 2026,
            posterURL: "", group: "")
        // The row gone from a device that had synced it stamps
        // a tombstone; merged against the other device's copy,
        // the deletion wins.
        let stamped = SetupSyncLogicV2.stamp(
            current: [String: SyncedResumeV2](),
            previous: ["film|1": item],
            kind: "resume", now: day(5), trustRowTimestamps: true)
        #expect(stamped.tombstones["resume|film|1"] == day(5))
        var phone = SetupSyncDocumentV2()
        phone.tombstones = stamped.tombstones
        var tv = SetupSyncDocumentV2()
        tv.resumes["film|1"] = item
        let merged = SetupSyncLogicV2.merged(local: phone, cloud: tv, now: day(6))
        #expect(merged.resumes["film|1"] == nil)
        // Watching it again after the deletion re-adds it.
        var rewatched = item
        rewatched.updatedAt = day(7)
        tv.resumes["film|1"] = rewatched
        let back = SetupSyncLogicV2.merged(local: phone, cloud: tv, now: day(8))
        #expect(back.resumes["film|1"] != nil)
    }

    // MARK: - Category bookkeeping

    @Test func bookkeepingIsStoredStampValidatedAndRepairable() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        context.insert(ChannelV2(
            key: "x1", playlistSlug: "river", name: "X One", country: "",
            primaryStreamURL: "http://panel.example/x1.ts",
            isPlayable: true, categoryKeys: ";XXX Adult;",
            nameSearch: "x one"))
        context.insert(FilmV2(
            key: "a", title: "Action Film", year: 2024,
            group: "Movies | Action", kind: "movies",
            nameSearch: "action film", isPlayable: true,
            primaryURL: "https://x.example/a.mp4", primaryFormat: "mp4"))
        context.insert(FilmSourceV2(
            filmKey: "a", url: "https://x.example/river/a.mp4",
            format: "mp4", sourceSlug: "river", rank: 0, engineRaw: "avPlayer"))
        try context.save()
        let store = CategoryCountsStoreV2(
            directory: FileManager.default.temporaryDirectory
                .appendingPathComponent("CatCounts-" + UUID().uuidString))
        let service = PlaylistCategoryServiceV2(container: container, store: store)
        let counted = await service.categories(
            slug: "river", includeLive: true, includeVod: true, stamp: 10)
        // Adult is in the bookkeeping like any other category,
        // filtered at read time, never excluded at write time.
        #expect(counted.contains { $0.kind == .live && $0.name == "XXX Adult" })

        // The catalog grows underneath: the same stamp still
        // answers from the file (the instant open), a moved
        // stamp is not a hit, and Recount repairs.
        context.insert(FilmV2(
            key: "d", title: "Drama Film", year: 2024,
            group: "Movies | Drama", kind: "movies",
            nameSearch: "drama film", isPlayable: true,
            primaryURL: "https://x.example/d.mp4", primaryFormat: "mp4"))
        context.insert(FilmSourceV2(
            filmKey: "d", url: "https://x.example/river/d.mp4",
            format: "mp4", sourceSlug: "river", rank: 0, engineRaw: "avPlayer"))
        try context.save()
        // A FRESH service, as the screen builds: the bookkeeping
        // survives it, which the old in-memory cache never did.
        let reopened = PlaylistCategoryServiceV2(container: container, store: store)
        let stored = await reopened.storedCategories(
            slug: "river", includeLive: true, includeVod: true, stamp: 10)
        #expect(stored == counted)
        let stale = await reopened.storedCategories(
            slug: "river", includeLive: true, includeVod: true, stamp: 11)
        #expect(stale == nil)
        let recounted = await reopened.categories(
            slug: "river", includeLive: true, includeVod: true, stamp: 10,
            forceRecount: true)
        #expect(recounted.contains { $0.name == "Movies | Drama" })
    }

    // MARK: - XXX Adult, the country filter, the reasons

    private func guideStore() throws -> ModelContainer {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        func channel(
            _ key: String, _ cats: String, country: String,
            guide: Bool = false
        ) {
            context.insert(ChannelV2(
                key: key, playlistSlug: "river", name: key, country: country,
                primaryStreamURL: "http://panel.example/\(key).ts",
                hasGuideData: guide, isPlayable: true,
                categoryKeys: cats, nameSearch: key))
        }
        channel("news", ";News;", country: "us", guide: true)
        channel("adult1", ";Adult;", country: "us", guide: true)
        // Eric's exact shape: no country, no EPG.
        channel("xxx1", ";XXX Adult;", country: "")
        try context.save()
        return container
    }

    @Test func xxxAdultToggleCountryAndGuideData() async throws {
        let container = try guideStore()
        let service = GuideCatalogService(container: container)

        // Toggle on, nothing else in the way: both list.
        var filter = GuideFilterV2(slugs: ["river"], adultVisible: true)
        var scan = await service.scan(filter)
        #expect(scan.categoryCounts["Adult"] == 1)
        #expect(scan.categoryCounts["XXX Adult"] == 1)
        #expect(scan.adultCategoryBlockers.isEmpty)

        // Toggle off: both gone, both named.
        filter.adultVisible = false
        scan = await service.scan(filter)
        #expect(scan.categoryCounts["XXX Adult"] == nil)
        #expect(Set(scan.adultCategoryNames) == ["Adult", "XXX Adult"])
        #expect(scan.adultCategoryBlockers["XXX Adult"] != nil)

        // Eric's diagnosis: toggle on, country US. Adult
        // lists, XXX Adult is zeroed by the country - and
        // the scan says exactly that, unknown included.
        filter.adultVisible = true
        filter.country = "us"
        scan = await service.scan(filter)
        #expect(scan.categoryCounts["Adult"] == 1)
        #expect(scan.categoryCounts["XXX Adult"] == nil)
        let blockers = scan.adultCategoryBlockers["XXX Adult"] ?? []
        #expect(blockers.contains { $0.contains("country: US") })
        #expect(blockers.contains { $0.contains("no country") })
        // Silent in the Guide accounting (Dec 11, 2026):
        // the internal blockers know, the surface count
        // and reasons never mention an adult category.
        #expect(!scan.categoriesHiddenByReason.keys.contains {
            $0.contains("country: US")
        })

        // Only guide data, no country: named too.
        filter.country = nil
        filter.onlyGuideData = true
        scan = await service.scan(filter)
        #expect(scan.categoryCounts["XXX Adult"] == nil)
        #expect((scan.adultCategoryBlockers["XXX Adult"] ?? [])
            .contains { $0.contains("Only guide data") })
    }

    // MARK: - The samples' rename

    @Test func sampleAdultIsXXXAdultAndUsersAreUntouched() {
        let text = """
        #EXTM3U
        #EXTINF:-1 group-title="XXX",Channel One
        http://x.example/one.ts
        #EXTINF:-1 group-title="News",Channel Two
        http://x.example/two.ts
        """
        // The sample's own category wins over normalisation:
        // one name, not Adult plus XXX Adult.
        let sample = ChannelParserV2.parse(
            text: text,
            input: IngestPlaylistInput(
                slug: "sample-adult", kind: .live, country: "us",
                category: SampleCatalogueV2.adultCategoryName))
        #expect(sample.first?.categories == ["XXX Adult"])
        // A user playlist with no adult category of its own
        // normalises exactly as before.
        let user = ChannelParserV2.parse(
            text: text,
            input: IngestPlaylistInput(slug: "river", kind: .live))
        #expect(user.first?.categories == ["Adult"])
        // The heal touches samples still on the old name only.
        #expect(SampleCatalogueV2.healedCategory(
            slug: "sample-adult", stored: "Adult") == "XXX Adult")
        #expect(SampleCatalogueV2.healedCategory(
            slug: "river", stored: "Adult") == "Adult")
        #expect(SampleCatalogueV2.healedCategory(
            slug: "sample-adult", stored: "Mine") == "Mine")
        #expect(AdultCategoryV2.isAdult("XXX Adult"))
    }

    // MARK: - The build stamp

    @Test func buildStampIsATimestampAndMilestoneIsHonest() {
        // YYYY.MM.DD.HH.MM.SS, Eric's shape.
        let parts = RebuildInfo.buildStamp.split(separator: ".")
        #expect(parts.count == 6)
        #expect(parts.allSatisfy { $0.allSatisfy(\.isNumber) })
        #expect(parts.first?.count == 4)
        #expect(RebuildInfo.milestone.contains("M11"))
        #expect(RebuildInfo.versionLabel.contains(RebuildInfo.buildStamp))
    }

    // MARK: - The EPG that never fetched

    @Test func xtreamGuideAddressIsDerivedAndRowsLoadHonestly() {
        // Invented panel, invented sign-in.
        let derived = XtreamURL.derivedGuideURL(
            playlistURL: "http://panel.example:8080/get.php?username=invented&type=m3u_plus&output=m3u8")
        #expect(derived == "http://panel.example:8080/xmltv.php?username=invented")
        let bare = XtreamURL.derivedGuideURL(
            playlistURL: "https://panel.example", authUsername: "invented")
        #expect(bare == "https://panel.example/xmltv.php?username=invented")
        // A plain M3U implies no guide; no username, no guess.
        #expect(XtreamURL.derivedGuideURL(
            playlistURL: "https://x.example/list.m3u") == nil)
        #expect(XtreamURL.derivedGuideURL(
            playlistURL: "http://panel.example/get.php?type=m3u_plus") == nil)

        // Owed a first guide: Loading. Failed or guide-less:
        // Unknown on the row, named in the verdict.
        let states = [
            GuideEpgStateV2(slug: "river", hasGuide: true, loaded: false, failed: false),
            GuideEpgStateV2(slug: "bad", hasGuide: true, loaded: false, failed: true),
            GuideEpgStateV2(slug: "none", hasGuide: false, loaded: false, failed: false),
            GuideEpgStateV2(slug: "done", hasGuide: true, loaded: true, failed: false),
        ]
        #expect(GuideEpgLoadingV2.loadingSlugs(states: states, downloading: [])
            == ["river"])
        let verdict = GuideEpgLoadingV2.verdict(
            matched: 900, total: 1000, loading: ["Riverman"],
            failed: ["Bad"], guideLess: ["Loose"])
        #expect(verdict?.contains("900") == true)
        #expect(verdict?.contains("Riverman") == true)
        #expect(verdict?.contains("failed") == true)
    }
}
