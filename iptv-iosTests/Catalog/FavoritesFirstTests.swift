// FavoritesFirstTests.swift
//
// Favourites first everywhere, the resume sidebar, and
// the categories reconciliation (Eric, Dec 10, 2026,
// three reports in one evening: "is it possible to have
// it fetch the favorites first?", "on resume, the
// categories on the side of the guide don't update", "the
// categories list seems to be missing items").
//
// What is pinned here:
//   - the byte scan: tvg-id and name-only stars found at
//     the END of a file, CRLF included, duplicates and
//     all; no stars, no needles; a common-word needle
//     abandoned at its cap; scope and the stable
//     favourites-bearing-first order;
//   - THE equivalence: a favourites-first load lands
//     exactly the catalog the plain load lands — fields,
//     categories, origins, films — because the general
//     chunks still apply every entry;
//   - the stars committed before the first general chunk
//     (proved by dying there), a refresh's new favourite
//     address in while the rest is still old, and no
//     favourites phase at all when nothing is starred;
//   - every death: killed before the favourites
//     checkpoint, after it, and mid-main-pass — each
//     resume lands the uninterrupted catalog, deletions
//     correct, favourites never deleted;
//   - the guide: favourite programmes commit first, the
//     progress says so once, the rest follows whole;
//   - the visibility gate: a resume's starting count is
//     a baseline, the first new commit ticks, the cadence
//     and its floor; and a resumed load ticking the Guide
//     and landing a category its interrupted half never
//     reached;
//   - categories: a category beyond the first page is in
//     the sidebar counts, Settings' live list and the
//     Guide reconcile under no filters, and filters that
//     empty categories are counted, not silent.
//
// Synthetic playlists, invented addresses, temp
// checkpoint directories, in-memory stores. Written, not
// run — no Xcode on the machine that wrote them; Eric's
// run is the proof, and these are the suite to run first.

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

@Suite(.serialized)
@MainActor
struct FavoritesFirstTests {

    // MARK: Fixtures

    /// The stars are the LAST entries in the file, one of
    /// them listed twice, one name-only with a quality tag
    /// inside its raw name — the shape where "favourites
    /// first" has to actually do something.
    static let panelText = """
        #EXTM3U
        #EXTINF:-1 tvg-id="alpha.us" group-title="News",Alpha News
        https://example.com/live/alpha.m3u8
        #EXTINF:-1 tvg-id="beta.us" group-title="Sports",Beta Sports
        https://example.com/live/beta.m3u8
        #EXTINF:-1 group-title="Movies",First Film (2020)
        https://example.com/movie/first.mp4
        #EXTINF:-1 tvg-id="gamma.us" group-title="News",Gamma News
        https://example.com/live/gamma.m3u8
        #EXTINF:-1 group-title="Movies",Second Film (2021)
        https://example.com/movie/second.mp4
        #EXTINF:-1 tvg-id="delta.us" group-title="Kids",Delta Kids
        https://example.com/live/delta.m3u8
        #EXTINF:-1 tvg-id="star.us" group-title="Harbor",Star Harbor
        https://example.com/live/star.m3u8
        #EXTINF:-1 tvg-id="star.us" group-title="Harbor",Star Harbor
        https://example.com/live/star-backup.m3u8
        #EXTINF:-1 group-title="Harbor",Harbor (1080p) Lights
        https://example.com/live/lights.m3u8
        """

    static let stars = [
        FavoriteChannelRefV2(
            key: "panel|star.us", name: "Star Harbor", tvgId: "star.us"),
        FavoriteChannelRefV2(
            key: "panel|harbor lights", name: "Harbor Lights", tvgId: ""),
    ]

    @MainActor
    private final class StubFetcher {
        var text = ""
        private(set) var fetchedSlugs: [String] = []
        func fetch(_ playlist: PlaylistV2) async throws -> String {
            fetchedSlugs.append(playlist.slug)
            return text
        }
    }

    private nonisolated final class ProgressBox<T>: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var values: [T] = []
        func append(_ value: T) {
            lock.lock(); values.append(value); lock.unlock()
        }
    }

    private func tempStore() -> IngestCheckpointStoreV2 {
        IngestCheckpointStoreV2(
            directory: FileManager.default.temporaryDirectory
                .appendingPathComponent(
                    "FavoritesFirstTests-" + UUID().uuidString,
                    isDirectory: true))
    }

    private func makeContainer() throws -> ModelContainer {
        try RebuildSchema.makeContainer(inMemory: true)
    }

    @discardableResult
    private func insertPlaylist(
        _ container: ModelContainer, slug: String = "panel",
        fetchedAt: Date? = nil, epgURL: String = ""
    ) throws -> PlaylistV2 {
        let context = ModelContext(container)
        let playlist = PlaylistV2(
            slug: slug, name: "Panel",
            url: "https://example.com/\(slug).m3u", kind: .both,
            epgURL: epgURL)
        playlist.lastFetchedAt = fetchedAt
        context.insert(playlist)
        try context.save()
        return playlist
    }

    private func insertStars(_ container: ModelContainer) throws {
        let context = ModelContext(container)
        for star in Self.stars {
            context.insert(FavoriteV2(
                key: star.key, name: star.name, tvgId: star.tvgId))
        }
        // Another playlist's star: scope must leave it out.
        context.insert(FavoriteV2(
            key: "other|star.us", name: "Star Harbor", tvgId: "star.us"))
        try context.save()
    }

    private func identity() -> String {
        IngestCheckpointStoreV2.identityHash(
            address: "https://example.com/panel.m3u",
            kindRaw: PlaylistKind.both.rawValue, authUsername: "")
    }

    /// Die where the seam says, no cleanup of any kind.
    private func interrupt(
        container: ModelContainer, store: IngestCheckpointStoreV2,
        text: String = panelText,
        favorites: FavoritesInterruptionV2? = nil,
        afterEntries: Int? = nil
    ) async {
        let marker = IngestCheckpointV2(
            slug: "panel", work: .playlist, phase: "downloading",
            identityHash: identity(), startedAt: Date())
        store.save(marker)
        var plan = IngestCheckpointPlanV2(store: store, marker: marker)
        plan.favoritesInterruption = favorites
        plan.interruptionAfterEntries = afterEntries
        _ = try? await IngestService(container: container, entriesPerChunk: 2)
            .refresh(
                input: IngestPlaylistInput(slug: "panel", kind: .both),
                text: text, checkpoint: plan)
    }

    private func makeRunner(
        _ container: ModelContainer, store: IngestCheckpointStoreV2,
        fetcher: StubFetcher
    ) -> GuideLoadRunner {
        GuideLoadRunner(
            container: container, center: GuideLoadCenter(),
            fetchText: fetcher.fetch, checkpoints: store,
            entriesPerChunk: 2)
    }

    /// The catalog as comparable values, fields included:
    /// a favourites-first row whose category or name
    /// differed from the plain load's must fail here, not
    /// just a missing origin.
    private func catalogShape(_ container: ModelContainer) throws
        -> (channels: [String: String], films: [String: [String]]) {
        let context = ModelContext(container)
        var origins: [String: [String]] = [:]
        for origin in try context.fetch(FetchDescriptor<ChannelOriginV2>()) {
            origins[origin.channelKey, default: []].append(origin.url)
        }
        var channels: [String: String] = [:]
        for channel in try context.fetch(FetchDescriptor<ChannelV2>()) {
            channels[channel.key] = [
                channel.name, channel.tvgId, channel.categoryKeys,
                channel.country, channel.primaryStreamURL,
                (origins[channel.key] ?? []).sorted().joined(separator: ","),
            ].joined(separator: "|")
        }
        var films: [String: [String]] = [:]
        for film in try context.fetch(FetchDescriptor<FilmV2>()) {
            films[film.key] = []
        }
        for source in try context.fetch(FetchDescriptor<FilmSourceV2>()) {
            films[source.filmKey, default: []].append(source.url)
        }
        return (channels, films.mapValues { $0.sorted() })
    }

    private func channelKeys(_ container: ModelContainer) throws -> Set<String> {
        Set(try ModelContext(container)
            .fetch(FetchDescriptor<ChannelV2>()).map(\.key))
    }

    private func referenceCatalog() async throws
        -> (channels: [String: String], films: [String: [String]]) {
        let reference = try makeContainer()
        _ = try await IngestService(container: reference, entriesPerChunk: 2)
            .refresh(input: IngestPlaylistInput(slug: "panel", kind: .both),
                     text: Self.panelText)
        return try catalogShape(reference)
    }

    // MARK: The scan

    @Test func scanFindsTheStarsAtTheEndOfTheFile() throws {
        let result = try FavoritesFirstScanV2.scan(
            text: Self.panelText, slug: "panel", favorites: Self.stars)
        #expect(result.matchedKeys == ["panel|star.us", "panel|harbor lights"])
        // Three listings: the star twice, the name-only
        // star once, in file order.
        #expect(result.entries == 3)
        #expect(result.text.contains("star-backup"))
        #expect(!result.text.contains("alpha"))
        let parsed = ChannelParserV2.parse(
            text: result.text,
            input: IngestPlaylistInput(slug: "panel", kind: .both),
            liveOnly: true)
        #expect(parsed.map(\.key) == ["panel|star.us", "panel|harbor lights"])
        #expect(parsed.first?.origins.count == 2)
    }

    @Test func scanSurvivesCRLF() throws {
        // The Dec 10 grapheme lesson, at this layer too:
        // a CRLF panel is the panel Eric has.
        let crlf = Self.panelText.replacingOccurrences(of: "\n", with: "\r\n")
        let result = try FavoritesFirstScanV2.scan(
            text: crlf, slug: "panel", favorites: Self.stars)
        #expect(result.matchedKeys == ["panel|star.us", "panel|harbor lights"])
        #expect(result.entries == 3)
    }

    @Test func noStarsNoScanAndACommonNeedleIsAbandoned() throws {
        let none = try FavoritesFirstScanV2.scan(
            text: Self.panelText, slug: "panel", favorites: [])
        #expect(none.needlesScanned == 0)
        #expect(none.text.isEmpty)

        // A word the file says nine thousand times is not
        // identifying anything; the star lands in its
        // general chunk instead of the scan verifying
        // every hit.
        let noisy = "#EXTM3U\n" + String(repeating: "Zebrafish\n", count: 9_000)
        let result = try FavoritesFirstScanV2.scan(
            text: noisy, slug: "panel",
            favorites: [FavoriteChannelRefV2(
                key: "panel|zebrafish tv", name: "Zebrafish TV", tvgId: "")])
        #expect(result.needlesAbandoned >= 1)
        #expect(result.matchedKeys.isEmpty)
    }

    @Test func scopeAndStableSourceOrder() {
        let refs = Self.stars + [
            FavoriteChannelRefV2(key: "other|x", name: "X", tvgId: "x"),
            FavoriteChannelRefV2(key: "broken", name: "B", tvgId: ""),
        ]
        #expect(FavoritesScopeV2.favorites(refs, forSlug: "panel").count == 2)
        #expect(FavoritesScopeV2.slugsWithFavorites(refs) == ["panel", "other"])
        let ordered = FavoritesScopeV2.favoritesFirst(
            ["a", "panel", "b", "other", "c"],
            favoriteSlugs: ["panel", "other"], slug: { $0 })
        #expect(ordered == ["panel", "other", "a", "b", "c"])
        // No stars anywhere: the order it always was.
        #expect(FavoritesScopeV2.favoritesFirst(
            ["a", "b"], favoriteSlugs: [], slug: { $0 }) == ["a", "b"])
    }

    // MARK: The load

    @Test func starsCommitBeforeTheFirstGeneralChunk() async throws {
        let container = try makeContainer()
        try insertPlaylist(container)
        try insertStars(container)
        let store = tempStore()
        await interrupt(
            container: container, store: store, favorites: .afterCheckpoint)
        // Death right after the favourites checkpoint: the
        // stars are whole in the store, and not one general
        // entry has landed.
        #expect(try channelKeys(container)
            == ["panel|star.us", "panel|harbor lights"])
        let marker = try #require(store.marker(slug: "panel"))
        #expect(marker.favoritesFirstDone == true)
        #expect(marker.entriesDone == 0)
        #expect(marker.byteOffset == 0)
        let inputs = try #require(store.resumeInputs(for: marker))
        #expect(inputs.channelKeys
            == ["panel|star.us", "panel|harbor lights"])
    }

    @Test func favouritesFirstLandsExactlyThePlainCatalog() async throws {
        let container = try makeContainer()
        try insertStars(container)
        let box = ProgressBox<IngestProgressV2>()
        let report = try await IngestService(
            container: container, entriesPerChunk: 2
        ).refresh(
            input: IngestPlaylistInput(slug: "panel", kind: .both),
            text: Self.panelText, progress: { box.append($0) })
        let whole = try await referenceCatalog()
        let mine = try catalogShape(container)
        #expect(mine.channels == whole.channels)
        #expect(mine.films == whole.films)
        #expect(report.ranOnMainThread == false)
        // The phase was named, the commit counted, and the
        // count rode the reading reports after it.
        let phases = box.values.map(\.phase)
        #expect(phases.contains(.favoritesFirst))
        #expect(box.values.first { $0.favoritesStored > 0 }?.favoritesStored == 2)
        #expect(box.values.last?.favoritesStored == 2)
        let firstReading = try #require(phases.firstIndex(of: .reading))
        let favoritesAt = try #require(phases.firstIndex(of: .favoritesFirst))
        #expect(favoritesAt < firstReading)
    }

    @Test func noStarsNoFavouritesPhase() async throws {
        let container = try makeContainer()
        let box = ProgressBox<IngestProgressV2>()
        _ = try await IngestService(container: container, entriesPerChunk: 2)
            .refresh(
                input: IngestPlaylistInput(slug: "panel", kind: .both),
                text: Self.panelText, progress: { box.append($0) })
        #expect(!box.values.contains { $0.phase == .favoritesFirst })
    }

    @Test func aRefreshsNewFavouriteAddressLandsFirst() async throws {
        let container = try makeContainer()
        try insertPlaylist(container, fetchedAt: Date().addingTimeInterval(-7200))
        try insertStars(container)
        _ = try await IngestService(container: container, entriesPerChunk: 2)
            .refresh(input: IngestPlaylistInput(slug: "panel", kind: .both),
                     text: Self.panelText)
        // The panel rotated every address; die right after
        // the favourites pass of the refresh.
        let rotated = Self.panelText
            .replacingOccurrences(of: "example.com", with: "rotated.example.com")
        await interrupt(
            container: container, store: tempStore(), text: rotated,
            favorites: .afterCheckpoint)
        let context = ModelContext(container)
        let channels = try context.fetch(FetchDescriptor<ChannelV2>())
        let star = try #require(channels.first { $0.key == "panel|star.us" })
        let alpha = try #require(channels.first { $0.key == "panel|alpha.us" })
        #expect(star.primaryStreamURL.contains("rotated.example.com"))
        #expect(!alpha.primaryStreamURL.contains("rotated"))
    }

    // MARK: Every death resumes whole

    private func resumeAndExpectWhole(
        _ container: ModelContainer, _ store: IngestCheckpointStoreV2
    ) async throws {
        let fetcher = StubFetcher()
        fetcher.text = "#EXTM3U\n"
        await makeRunner(container, store: store, fetcher: fetcher)
            .resumeInterruptedLoads()
        #expect(fetcher.fetchedSlugs.isEmpty)
        #expect(store.marker(slug: "panel") == nil)
        let whole = try await referenceCatalog()
        let mine = try catalogShape(container)
        #expect(mine.channels == whole.channels)
        #expect(mine.films == whole.films)
    }

    @Test func killedBeforeTheFavouritesCheckpoint() async throws {
        let container = try makeContainer()
        try insertPlaylist(container)
        try insertStars(container)
        let store = tempStore()
        await interrupt(
            container: container, store: store, favorites: .beforeCheckpoint)
        // Rows in, checkpoint not: the resume re-runs the
        // pass over rows already there.
        #expect(store.marker(slug: "panel")?.favoritesFirstDone != true)
        try await resumeAndExpectWhole(container, store)
    }

    @Test func killedAfterTheFavouritesCheckpoint() async throws {
        let container = try makeContainer()
        try insertPlaylist(container)
        try insertStars(container)
        let store = tempStore()
        await interrupt(
            container: container, store: store, favorites: .afterCheckpoint)
        try await resumeAndExpectWhole(container, store)
    }

    @Test func killedMidMainPassAndDeletionsStayCorrect() async throws {
        let container = try makeContainer()
        try insertPlaylist(container, fetchedAt: Date().addingTimeInterval(-7200))
        try insertStars(container)
        // Yesterday's catalog holds a channel the new file
        // dropped. finish() must delete it — and must not
        // delete the favourites the first pass wrote, whose
        // keys are in the seen file.
        let context = ModelContext(container)
        context.insert(ChannelV2(
            key: "panel|stale.us", playlistSlug: "panel", name: "Stale",
            tvgId: "stale.us",
            primaryStreamURL: "https://example.com/live/stale.m3u8",
            isPlayable: true, categoryKeys: ";News;",
            nameSearch: "stale", tvgKey: "stale.us"))
        try context.save()
        let store = tempStore()
        await interrupt(container: container, store: store, afterEntries: 4)
        #expect(store.marker(slug: "panel")?.favoritesFirstDone == true)
        try await resumeAndExpectWhole(container, store)
        #expect(!(try channelKeys(container)).contains("panel|stale.us"))
    }

    // MARK: The guide

    private actor StubGuideFetcher {
        var data = Data()
        func serve(_ data: Data) { self.data = data }
        func fetch(_ urlString: String, authorization: String?,
                   overrides: PlaylistHeaderOverrides) async throws -> Data {
            data
        }
    }

    @Test func favouriteProgrammesCommitFirst() async throws {
        let container = try makeContainer()
        let seed = ModelContext(container)
        seed.insert(PlaylistV2(
            slug: "panel", name: "Panel",
            url: "https://example.com/panel.m3u", kind: .live,
            epgURL: "https://guides.example/guide.xml"))
        for (key, tvg) in [("panel|alpha.us", "alpha.us"),
                           ("panel|beta.us", "beta.us"),
                           ("panel|star.us", "star.us")] {
            seed.insert(ChannelV2(
                key: key, playlistSlug: "panel", name: key, tvgId: tvg,
                primaryStreamURL: "https://example.com/live/x.m3u8",
                isPlayable: true, tvgKey: tvg))
        }
        seed.insert(FavoriteV2(
            key: "panel|star.us", name: "Star Harbor", tvgId: "star.us"))
        // Yesterday's programme for a channel the guide no
        // longer lists: the rest's delete must still take it.
        seed.insert(ProgrammeV2(
            channelId: "beta.us", title: "Yesterday",
            start: Date().addingTimeInterval(-1800),
            end: Date().addingTimeInterval(1800)))
        try seed.save()

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMddHHmmss Z"
        let now = Date()
        func programme(_ channel: String, _ title: String, _ hours: Double) -> String {
            let start = formatter.string(from: now.addingTimeInterval(hours * 3600))
            let stop = formatter.string(from: now.addingTimeInterval((hours + 1) * 3600))
            return "<programme start=\"\(start)\" stop=\"\(stop)\" channel=\"\(channel)\"><title>\(title)</title></programme>\n"
        }
        // The star's programmes are LAST in the file.
        var xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<tv>\n"
        for id in ["alpha.us", "beta.us", "star.us"] {
            xml += "<channel id=\"\(id)\"><display-name>\(id)</display-name></channel>\n"
        }
        xml += programme("alpha.us", "Alpha One", 0)
        xml += programme("alpha.us", "Alpha Two", 1)
        xml += programme("alpha.us", "Alpha Three", 2)
        xml += programme("star.us", "Star One", 0)
        xml += programme("star.us", "Star Two", 1)
        xml += "</tv>\n"

        let stub = StubGuideFetcher()
        await stub.serve(Data(xml.utf8))
        let box = ProgressBox<EpgIngestProgress>()
        let report = try await EpgIngestService(
            container: container, fetchData: stub.fetch
        ).ingest(
            input: EpgIngestInput(
                slug: "panel", epgURL: "https://guides.example/guide.xml"),
            force: true, progress: { box.append($0) })

        #expect(report.programmesStored == 5)
        #expect(box.values.first?.coverageJustMarked == true)
        // Tiered commits (Dec 10, 2026), one rebuild cue
        // per non-empty tier. No profile is seeded here,
        // so nobody is current: the star is tier 3 (a
        // favourite, not the current profile's visible
        // one) and alpha/beta tier 4. The claim this test
        // exists for is the ORDER — the first cue carries
        // exactly the star's two programmes even though
        // they were last in the file, and says the
        // favourite is in (the old tier-1-only count said
        // zero here) — then the rest lands behind it.
        let tiers = box.values.filter(\.tierJustStored)
        #expect(tiers.count == 2)
        #expect(tiers.first?.programmesStored == 2)
        #expect(tiers.first?.favoritesStored == 1)
        #expect(tiers.last?.programmesStored == 5)
        #expect(tiers.last?.favoritesStored == 1)
        #expect(box.values.last?.programmesStored == 5)
        #expect(box.values.last?.favoritesStored == 1)
        let titles = try ModelContext(container)
            .fetch(FetchDescriptor<ProgrammeV2>()).map(\.title)
        #expect(Set(titles)
            == ["Alpha One", "Alpha Two", "Alpha Three", "Star One", "Star Two"])
    }

    // MARK: The sidebar on resume

    @Test func visibilityGateBaselineFirstCommitAndCadence() {
        let start = Date()
        var gate = LoadVisibilityGateV2.guide
        // A resume at 640,000: the starting count is a
        // baseline, never a boundary consumed.
        // observe is mutating, so every reading is
        // hoisted out of #expect (CI, Dec 11, 2026).
        var ticked = gate.observe(entriesDone: 640_000, now: start)
        #expect(!ticked)
        ticked = gate.observe(entriesDone: 640_000, now: start.addingTimeInterval(30))
        #expect(!ticked)
        // The first new chunk ticks at once.
        ticked = gate.observe(entriesDone: 645_000, now: start.addingTimeInterval(31))
        #expect(ticked)
        // The floor: ticks closer than the Guide's rebuild
        // debounce would cancel each other.
        ticked = gate.observe(entriesDone: 700_000, now: start.addingTimeInterval(32))
        #expect(!ticked)
        // Entries enough, floor passed.
        ticked = gate.observe(entriesDone: 700_000, now: start.addingTimeInterval(35))
        #expect(ticked)
        // Or seconds with commits waiting, entries short.
        ticked = gate.observe(entriesDone: 705_000, now: start.addingTimeInterval(40))
        #expect(!ticked)
        ticked = gate.observe(entriesDone: 705_000, now: start.addingTimeInterval(46))
        #expect(ticked)
        // The catalog gate keeps its 100,000, baseline-fixed.
        var catalog = LoadVisibilityGateV2.catalog
        ticked = catalog.observe(entriesDone: 640_000, now: start)
        #expect(!ticked)
        ticked = catalog.observe(entriesDone: 645_000, now: start.addingTimeInterval(5))
        #expect(ticked)
        ticked = catalog.observe(entriesDone: 700_000, now: start.addingTimeInterval(600))
        #expect(!ticked)
        ticked = catalog.observe(entriesDone: 750_000, now: start.addingTimeInterval(700))
        #expect(ticked)
    }

    @Test func aResumedLoadTicksTheGuideAndLandsItsLateCategory() async throws {
        let container = try makeContainer()
        try insertPlaylist(container)
        let store = tempStore()
        await interrupt(container: container, store: store, afterEntries: 2)
        let before = await GuideCatalogService(container: container)
            .scan(GuideFilterV2(slugs: ["panel"], hideUnplayable: false))
        #expect(before.categoryCounts["Harbor"] == nil)

        let fetcher = StubFetcher()
        let runner = makeRunner(container, store: store, fetcher: fetcher)
        var guideTicks = 0
        runner.onGuideCatalogChanged = { _ in guideTicks += 1 }
        await runner.resumeInterruptedLoads()
        // The resume told the Guide its catalog changed —
        // the signal the frozen sidebar never got — and the
        // category only the tail carries is in the counts,
        // no relaunch, no tab revisit.
        #expect(guideTicks > 0)
        let after = await GuideCatalogService(container: container)
            .scan(GuideFilterV2(slugs: ["panel"], hideUnplayable: false))
        #expect(after.categoryCounts["Harbor"] == 2)
    }

    // MARK: Categories, reconciled

    @Test func sidebarCategoriesBeyondThePageAndSettingsAgree() async throws {
        let container = try makeContainer()
        let seed = ModelContext(container)
        seed.insert(PlaylistV2(
            slug: "panel", name: "Panel",
            url: "https://example.com/panel.m3u", kind: .both))
        // Well past one Guide page, with the odd category
        // on the last channel by name.
        for index in 0..<400 {
            seed.insert(ChannelV2(
                key: "panel|c\(index)", playlistSlug: "panel",
                name: "Channel \(index)", tvgId: "c\(index)",
                primaryStreamURL: "https://example.com/live/x.m3u8",
                isPlayable: true, categoryKeys: ";Common;",
                nameSearch: "channel \(index)", tvgKey: "c\(index)"))
        }
        seed.insert(ChannelV2(
            key: "panel|zzz", playlistSlug: "panel", name: "Zzz Last",
            tvgId: "zzz", country: "ca",
            primaryStreamURL: "https://example.com/live/z.m3u8",
            isPlayable: true, categoryKeys: ";Zebra;",
            nameSearch: "zzz last", tvgKey: "zzz"))
        try seed.save()

        let service = GuideCatalogService(container: container)
        let open = await service.scan(
            GuideFilterV2(slugs: ["panel"], hideUnplayable: false))
        #expect(open.categoryCounts == ["Common": 400, "Zebra": 1])
        #expect(open.liveCategoryCount == 2)
        #expect(open.categoriesHiddenByFilters == 0)

        // Settings' live section, same store, no filters:
        // the same list, the same counts.
        let settings = await PlaylistCategoryServiceV2(container: container)
            .categories(slug: "panel", includeLive: true,
                        includeVod: false, stamp: 0)
        #expect(Dictionary(uniqueKeysWithValues: settings.map { ($0.name, $0.count) })
            == open.categoryCounts)

        // A country filter empties Zebra: gone from the
        // counts, counted as hidden, never silent.
        var filtered = GuideFilterV2(slugs: ["panel"], hideUnplayable: false)
        filtered.country = "us"
        // The common channels carry no country either, so
        // use the honest version of the same test: only
        // guide data, which none of them has.
        filtered.country = nil
        filtered.onlyGuideData = true
        let hidden = await service.scan(filtered)
        #expect(hidden.categoryCounts.isEmpty)
        #expect(hidden.liveCategoryCount == 2)
        #expect(hidden.categoriesHiddenByFilters == 2)
    }

    @Test func theNowLineIsOneToTwoHoursIntoItsWindow() {
        // The Dec 10 screenshot read as a 10 PM line at
        // 6:22 PM. The window is the previous hour and the
        // line is `now` in the labels' coordinates, so in
        // any timezone it sits one to two hours in — if a
        // device draws it elsewhere, its clock is the
        // suspect, and the ruler's corner now states it.
        for offset in [0.0, 900.0, 1800.0, 3599.0] {
            let now = Date().addingTimeInterval(offset)
            let start = GuideWindowMath.windowStart(for: now)
            let hours = now.timeIntervalSince(start) / 3600
            #expect(hours >= 1 && hours < 2)
        }
    }
}
