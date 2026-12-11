// InterruptedLoadTests.swift
//
// Quit mid-load (Eric, Dec 10, 2026: "if we quit midload
// it can't pick back up when come back later?" — then,
// thirteen minutes later, "I just hit it, I quit and came
// back, then we stopped loading channels").
//
// What is pinned here:
//   - the checkpoint decision table (resume / stale / no
//     payload / identity changed) and the marker, payload
//     and seen-keys files, hashed names included;
//   - THE test: a load killed between chunks, resumed by
//     a fresh runner with a fetcher that must never be
//     called, lands exactly the catalog the uninterrupted
//     load lands — cross-chunk duplicates merged, not
//     replaced;
//   - deletions after a resume: the stale row goes, the
//     rows the interrupted load committed stay (the seen
//     keys' whole reason to exist);
//   - a stale payload re-downloads; an explicit Cancel
//     clears the checkpoint; a guide marker re-runs the
//     guide whole;
//   - the pre-checkpoint heal: a partial store with no
//     marker (never stamped + rows; stamped + channel
//     rows newer than the stamp) continues on first
//     launch, once, and a cancelled load is never
//     resurrected by the heuristic;
//   - the interrupted stage beats "up to date" and says
//     its counts.
//
// Synthetic playlists, invented addresses, temp checkpoint
// directories, in-memory stores. Written, not run — no
// Xcode on the machine that wrote them; Eric's run is the
// proof, and these are the suite to run first.

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

@Suite(.serialized)
@MainActor
struct InterruptedLoadTests {

    // MARK: Fixtures

    /// Six entries, both kinds, with a channel and a film
    /// each listed twice ACROSS chunk boundaries at two
    /// entries per chunk (Alpha again in the last chunk
    /// with a second origin; the film again with a second
    /// source) — the duplicate handling a resume must not
    /// turn into a replace.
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
        #EXTINF:-1 tvg-id="alpha.us" group-title="News",Alpha News
        https://example.com/live/alpha-backup.m3u8
        #EXTINF:-1 group-title="Movies",First Film (2020)
        https://example.com/movie/first-alt.mkv
        """

    @MainActor
    private final class StubFetcher {
        var text = ""
        var delayNanoseconds: UInt64 = 0
        private(set) var fetchedSlugs: [String] = []

        func fetch(_ playlist: PlaylistV2) async throws -> String {
            fetchedSlugs.append(playlist.slug)
            if delayNanoseconds > 0 {
                try await Task.sleep(nanoseconds: delayNanoseconds)
            }
            return text
        }
    }

    private func tempStore() -> IngestCheckpointStoreV2 {
        IngestCheckpointStoreV2(
            directory: FileManager.default.temporaryDirectory
                .appendingPathComponent(
                    "InterruptedLoadTests-" + UUID().uuidString,
                    isDirectory: true))
    }

    private func makeContainer() throws -> ModelContainer {
        try RebuildSchema.makeContainer(inMemory: true)
    }

    @discardableResult
    private func insertPlaylist(
        _ container: ModelContainer, slug: String = "panel",
        kind: PlaylistKind = .both, fetchedAt: Date? = nil,
        epgURL: String = ""
    ) throws -> PlaylistV2 {
        let context = ModelContext(container)
        let playlist = PlaylistV2(
            slug: slug, name: "Panel",
            url: "https://example.com/\(slug).m3u", kind: kind,
            epgURL: epgURL)
        playlist.lastFetchedAt = fetchedAt
        context.insert(playlist)
        try context.save()
        return playlist
    }

    private func identity(slug: String = "panel", kind: PlaylistKind = .both) -> String {
        IngestCheckpointStoreV2.identityHash(
            address: "https://example.com/\(slug).m3u",
            kindRaw: kind.rawValue, authUsername: "")
    }

    /// Kill a load between chunks, the way the app dying
    /// does: the ingest seam stops right after a checkpoint,
    /// no cleanup of any kind.
    private func interruptLoad(
        container: ModelContainer, store: IngestCheckpointStoreV2,
        text: String, afterEntries: Int, slug: String = "panel"
    ) async {
        let marker = IngestCheckpointV2(
            slug: slug, work: .playlist, phase: "downloading",
            identityHash: identity(slug: slug), startedAt: Date())
        store.save(marker)
        var plan = IngestCheckpointPlanV2(store: store, marker: marker)
        plan.interruptionAfterEntries = afterEntries
        _ = try? await IngestService(container: container, entriesPerChunk: 2)
            .refresh(
                input: IngestPlaylistInput(slug: slug, kind: .both),
                text: text, checkpoint: plan)
    }

    /// The catalog as comparable values: channel keys with
    /// their origin addresses, film keys with their source
    /// addresses. Fetched-at stamps are deliberately not
    /// in it — a resumed load writes its tail later, and
    /// that is not a difference in the catalog.
    private func catalogShape(_ container: ModelContainer) throws
        -> (channels: [String: [String]], films: [String: [String]]) {
        let context = ModelContext(container)
        var channels: [String: [String]] = [:]
        for channel in try context.fetch(FetchDescriptor<ChannelV2>()) {
            channels[channel.key] = []
        }
        for origin in try context.fetch(FetchDescriptor<ChannelOriginV2>()) {
            channels[origin.channelKey, default: []].append(origin.url)
        }
        var films: [String: [String]] = [:]
        for film in try context.fetch(FetchDescriptor<FilmV2>()) {
            films[film.key] = []
        }
        for source in try context.fetch(FetchDescriptor<FilmSourceV2>()) {
            films[source.filmKey, default: []].append(source.url)
        }
        return (channels.mapValues { $0.sorted() },
                films.mapValues { $0.sorted() })
    }

    private func storedPlaylist(
        _ container: ModelContainer, slug: String = "panel"
    ) throws -> PlaylistV2? {
        try ModelContext(container).fetch(FetchDescriptor<PlaylistV2>(
            predicate: #Predicate { $0.slug == slug })).first
    }

    private func makeRunner(
        _ container: ModelContainer, store: IngestCheckpointStoreV2,
        fetcher: StubFetcher, center: GuideLoadCenter? = nil
    ) -> GuideLoadRunner {
        // The default center is built here, not in the
        // parameter list: default-argument expressions are
        // nonisolated even on a @MainActor function, and
        // GuideLoadCenter's initializer is main actor-isolated
        // (first CI run, Dec 11, 2026: this line was the one
        // compile error in the whole suite).
        GuideLoadRunner(
            container: container, center: center ?? GuideLoadCenter(),
            fetchText: fetcher.fetch, checkpoints: store,
            entriesPerChunk: 2)
    }

    // MARK: The decision table and the files

    @Test func resumeDecisionTable() {
        let now = Date()
        var marker = IngestCheckpointV2(
            slug: "panel", work: .playlist, phase: "reading",
            identityHash: "abc", startedAt: now)
        marker.fetchedAt = now.addingTimeInterval(-3600)
        marker.hasPayload = true
        // A marker a real load could have written (Dec 10,
        // 2026: the decision now refuses inconsistent
        // numbers, so the fixture carries whole ones).
        marker.payloadBytes = 10_000
        marker.entriesTotal = 1_000
        marker.entriesDone = 400
        marker.byteOffset = 4_000
        marker.seenBytes = 90
        #expect(IngestResumeDecisionV2.decide(
            marker: marker, identityHash: "abc",
            payloadUsable: true, now: now) == .resume)
        #expect(IngestResumeDecisionV2.decide(
            marker: marker, identityHash: "other",
            payloadUsable: true, now: now) == .discardIdentityChanged)
        #expect(IngestResumeDecisionV2.decide(
            marker: marker, identityHash: "abc",
            payloadUsable: false, now: now) == .restartNoPayload)
        marker.fetchedAt = now.addingTimeInterval(-25 * 3600)
        #expect(IngestResumeDecisionV2.decide(
            marker: marker, identityHash: "abc",
            payloadUsable: true, now: now) == .restartStale)
        marker.hasPayload = false
        marker.fetchedAt = now
        #expect(IngestResumeDecisionV2.decide(
            marker: marker, identityHash: "abc",
            payloadUsable: true, now: now) == .restartNoPayload)
    }

    @Test func checkpointFilesAreHashedWholeAndClearedTogether() throws {
        let store = tempStore()
        var marker = IngestCheckpointV2(
            slug: "panel", work: .playlist, phase: "reading",
            identityHash: identity(), startedAt: Date())
        marker.entriesTotal = 7
        marker.entriesDone = 4
        marker.payloadBytes = Self.panelText.utf8.count
        marker.hasPayload = store.writePayload(slug: "panel", text: Self.panelText)
        marker.seenBytes = try #require(store.appendSeen(
            slug: "panel", channelKeys: ["panel|alpha.us", "panel|beta.us"],
            filmKeys: ["vod|first film|2020"]))
        store.save(marker)

        // A directory listing names no source, no host.
        let names = try FileManager.default.contentsOfDirectory(
            atPath: store.directory.path)
        #expect(!names.isEmpty)
        #expect(names.allSatisfy { !$0.contains("panel") && !$0.contains("example") })

        let read = try #require(store.marker(slug: "panel"))
        #expect(read.entriesDone == 4)
        let inputs = try #require(store.resumeInputs(for: read))
        #expect(inputs.text == Self.panelText)
        #expect(inputs.channelKeys == ["panel|alpha.us", "panel|beta.us"])
        #expect(inputs.filmKeys == ["vod|first film|2020"])

        // A payload that is not the byte count the marker
        // recorded is corrupt, never improvised.
        var wrong = read
        wrong.payloadBytes += 1
        #expect(store.resumeInputs(for: wrong) == nil)

        store.clear(slug: "panel")
        #expect(store.marker(slug: "panel") == nil)
        #expect(store.allMarkers().isEmpty)
    }

    @Test func interruptedStageBeatsUpToDateAndSaysItsCounts() {
        var marker = IngestCheckpointV2(
            slug: "panel", work: .playlist, phase: "reading",
            identityHash: "abc", startedAt: Date())
        marker.entriesDone = 640_000
        marker.entriesTotal = 1_215_512
        marker.hasPayload = true
        // Channels and guide both stamped: before the fix
        // this exact store read "Guide loaded".
        let facts = SourceLoadFactsV2(
            hasGuide: true, channelsLoaded: true, guideLoaded: true)
        let snap = SourceLoadStateV2.snapshot(
            facts: facts, progress: nil, interrupted: marker)
        #expect(snap.stage == .interrupted)
        #expect(snap.needsLoad)
        let label = SourceLoadPresentationV2.label(for: snap, isVod: false)
        #expect(label.contains("640,000"))
        #expect(label.contains("1,215,512"))
        #expect(label.contains("no re-download"))
        let aggregate = SourceLoadAggregateBuilderV2.build(
            [(name: "Panel", snapshot: snap)])
        #expect(aggregate.interruptedCount == 1)
        #expect(!aggregate.allUpToDate)
        #expect(aggregate.offerText.contains("interrupted"))
    }

    // MARK: Kill, relaunch, same catalog

    @Test func killedLoadResumesWithNoNetworkToTheSameCatalog() async throws {
        // The uninterrupted reference.
        let reference = try makeContainer()
        _ = try await IngestService(container: reference, entriesPerChunk: 2)
            .refresh(input: IngestPlaylistInput(slug: "panel", kind: .both),
                     text: Self.panelText)

        // The killed one: two chunks in, then death.
        let container = try makeContainer()
        try insertPlaylist(container)
        let store = tempStore()
        await interruptLoad(
            container: container, store: store,
            text: Self.panelText, afterEntries: 4)
        let marker = try #require(store.marker(slug: "panel"))
        #expect(marker.entriesDone == 4)
        #expect(marker.entriesTotal == 7)
        #expect(marker.hasPayload)
        #expect(marker.byteOffset > 0)
        #expect(try storedPlaylist(container)?.lastFetchedAt == nil)

        // Relaunch: a fresh centre and runner see the
        // interruption before anything runs, and the launch
        // resume finishes it without touching the network.
        let center = GuideLoadCenter()
        let fetcher = StubFetcher()
        fetcher.text = "#EXTM3U\n"
        let runner = makeRunner(
            container, store: store, fetcher: fetcher, center: center)
        #expect(center.interrupted(for: "panel")?.entriesDone == 4)
        await runner.resumeInterruptedLoads()

        #expect(fetcher.fetchedSlugs.isEmpty)
        #expect(store.marker(slug: "panel") == nil)
        #expect(center.interrupted(for: "panel") == nil)
        #expect(try storedPlaylist(container)?.lastFetchedAt != nil)
        let resumed = try catalogShape(container)
        let whole = try catalogShape(reference)
        #expect(resumed.channels == whole.channels)
        #expect(resumed.films == whole.films)
        // The cross-chunk duplicates merged across the
        // death: Alpha kept both origins, the film both
        // sources.
        #expect(resumed.channels["panel|alpha.us"]?.count == 2)
        #expect(resumed.films.values.contains { $0.count == 2 })
    }

    @Test func deletionsAreCorrectAfterAResume() async throws {
        let container = try makeContainer()
        try insertPlaylist(container, fetchedAt: Date().addingTimeInterval(-7200))
        // Yesterday's catalog: a stale channel and film the
        // new file no longer carries, beside Alpha.
        let oldText = """
            #EXTM3U
            #EXTINF:-1 tvg-id="alpha.us" group-title="News",Alpha News
            https://example.com/live/alpha.m3u8
            #EXTINF:-1 tvg-id="stale.us" group-title="News",Stale News
            https://example.com/live/stale.m3u8
            #EXTINF:-1 group-title="Movies",Stale Film (1999)
            https://example.com/movie/stale.mp4
            """
        _ = try await IngestService(container: container, entriesPerChunk: 2)
            .refresh(input: IngestPlaylistInput(slug: "panel", kind: .both),
                     text: oldText)

        // Today's refresh, killed two chunks in: the stale
        // rows are still there (deletions run only at the
        // end), and the stamp still says yesterday.
        let store = tempStore()
        await interruptLoad(
            container: container, store: store,
            text: Self.panelText, afterEntries: 4)
        #expect(try catalogShape(container).channels["panel|stale.us"] != nil)

        let fetcher = StubFetcher()
        await makeRunner(container, store: store, fetcher: fetcher)
            .resumeInterruptedLoads()

        let shape = try catalogShape(container)
        // The stale rows went; the rows the interrupted
        // load committed before dying did NOT — without
        // the seen keys, finish() would have deleted
        // exactly those.
        #expect(shape.channels["panel|stale.us"] == nil)
        #expect(!shape.films.keys.contains { $0.contains("stale") })
        #expect(shape.channels["panel|alpha.us"]?.count == 2)
        #expect(shape.channels["panel|beta.us"] != nil)
        #expect(shape.channels["panel|gamma.us"] != nil)
        #expect(fetcher.fetchedSlugs.isEmpty)
    }

    @Test func stalePayloadReDownloadsAndSaysSo() async throws {
        let container = try makeContainer()
        try insertPlaylist(container)
        let store = tempStore()
        await interruptLoad(
            container: container, store: store,
            text: Self.panelText, afterEntries: 4)
        var marker = try #require(store.marker(slug: "panel"))
        marker.fetchedAt = Date().addingTimeInterval(-48 * 3600)
        store.save(marker)

        // The panel moved on: only Gamma now.
        let fetcher = StubFetcher()
        fetcher.text = """
            #EXTM3U
            #EXTINF:-1 tvg-id="gamma.us" group-title="News",Gamma News
            https://example.com/live/gamma.m3u8
            """
        await makeRunner(container, store: store, fetcher: fetcher)
            .resumeInterruptedLoads()
        #expect(fetcher.fetchedSlugs == ["panel"])
        let shape = try catalogShape(container)
        #expect(Array(shape.channels.keys) == ["panel|gamma.us"])
        #expect(store.marker(slug: "panel") == nil)
    }

    @Test func explicitCancelClearsTheCheckpoint() async throws {
        let container = try makeContainer()
        let playlist = try insertPlaylist(container)
        let store = tempStore()
        let fetcher = StubFetcher()
        fetcher.text = Self.panelText
        fetcher.delayNanoseconds = 5_000_000_000
        let runner = makeRunner(container, store: store, fetcher: fetcher)
        runner.startLoad(for: [playlist], guideIsEmpty: true)
        // Let the download (and its marker) get going.
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(store.marker(slug: "panel") != nil)
        runner.cancel()
        await runner.waitForCurrentJob()
        #expect(store.marker(slug: "panel") == nil)
        #expect(try storedPlaylist(container)?.lastFetchedAt == nil)
        #expect(try storedPlaylist(container)?.lastFetchError == nil)
    }

    // MARK: The pre-checkpoint heal (Eric's device)

    @Test func unmarkedPartialStoreHealsOnFirstLaunchOnce() async throws {
        let container = try makeContainer()
        try insertPlaylist(container)
        // What the old build left: committed chunks, no
        // stamp, no error, no marker anywhere.
        let partial = """
            #EXTM3U
            #EXTINF:-1 tvg-id="alpha.us" group-title="News",Alpha News
            https://example.com/live/alpha.m3u8
            #EXTINF:-1 tvg-id="beta.us" group-title="Sports",Beta Sports
            https://example.com/live/beta.m3u8
            """
        _ = try await IngestService(container: container, entriesPerChunk: 2)
            .refresh(input: IngestPlaylistInput(slug: "panel", kind: .both),
                     text: partial)

        let store = tempStore()
        let fetcher = StubFetcher()
        fetcher.text = Self.panelText
        await makeRunner(container, store: store, fetcher: fetcher)
            .resumeInterruptedLoads()

        // It continued by itself: one download (there was
        // no kept file), diffed against the stored rows,
        // stamped, checkpoint gone.
        #expect(fetcher.fetchedSlugs == ["panel"])
        #expect(try storedPlaylist(container)?.lastFetchedAt != nil)
        #expect(try catalogShape(container).channels["panel|gamma.us"] != nil)
        #expect(store.unmarkedHealDone)

        // Once only: a second launch finds nothing to do,
        // and the heuristic never runs again — a load
        // cancelled from here on stays cancelled.
        await makeRunner(container, store: store, fetcher: fetcher)
            .resumeInterruptedLoads()
        #expect(fetcher.fetchedSlugs == ["panel"])
    }

    @Test func unmarkedStampedRefreshIsDetectedByChannelRows() async throws {
        let container = try makeContainer()
        let stamp = Date().addingTimeInterval(-7200)
        try insertPlaylist(container, fetchedAt: stamp)
        // A refresh wrote a channel an hour after the last
        // success stamp, then the app died. Channel
        // fetchedAt is ingest-only, so this is proof.
        let context = ModelContext(container)
        context.insert(ChannelV2(
            key: "panel|alpha.us", playlistSlug: "panel",
            name: "Alpha News", tvgId: "alpha.us",
            primaryStreamURL: "https://example.com/live/alpha.m3u8",
            fetchedAt: stamp.addingTimeInterval(3600)))
        try context.save()

        let store = tempStore()
        let fetcher = StubFetcher()
        fetcher.text = Self.panelText
        await makeRunner(container, store: store, fetcher: fetcher)
            .resumeInterruptedLoads()
        #expect(fetcher.fetchedSlugs == ["panel"])
        #expect(try catalogShape(container).channels["panel|gamma.us"] != nil)
    }

    @Test func aRecordedFailureIsNotAutoRetriedByTheHeal() async throws {
        let container = try makeContainer()
        try insertPlaylist(container)
        let context = ModelContext(container)
        context.insert(ChannelV2(
            key: "panel|alpha.us", playlistSlug: "panel",
            name: "Alpha News", tvgId: "alpha.us",
            primaryStreamURL: "https://example.com/live/alpha.m3u8"))
        // The load ENDED, badly: retrying a refusing panel
        // at every launch is the user's call, not the heal's.
        let row = try #require(try context.fetch(FetchDescriptor<PlaylistV2>(
            predicate: #Predicate { $0.slug == "panel" })).first)
        row.lastFetchError = "The panel answered 403."
        try context.save()

        let fetcher = StubFetcher()
        fetcher.text = Self.panelText
        await makeRunner(container, store: tempStore(), fetcher: fetcher)
            .resumeInterruptedLoads()
        #expect(fetcher.fetchedSlugs.isEmpty)
    }

    // MARK: Guide interruption

    @Test func interruptedGuideReRunsWholeAndForced() async throws {
        let container = try makeContainer()
        let now = Date()
        try insertPlaylist(
            container, kind: .live, fetchedAt: now.addingTimeInterval(-3600),
            epgURL: "https://example.com/guide.xml")
        let context = ModelContext(container)
        context.insert(ChannelV2(
            key: "panel|alpha.us", playlistSlug: "panel",
            name: "Alpha News", tvgId: "alpha.us",
            primaryStreamURL: "https://example.com/live/alpha.m3u8",
            tvgKey: IngestProjection.tvgKey(tvgId: "alpha.us"),
            fetchedAt: now.addingTimeInterval(-3600)))
        try context.save()

        let store = tempStore()
        store.save(IngestCheckpointV2(
            slug: "panel", work: .guide, phase: "guide",
            identityHash: "guide", startedAt: now))
        store.markUnmarkedHealDone()

        func stamp(_ date: Date) -> String {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = "yyyyMMddHHmmss ' +0000'"
            return formatter.string(from: date)
        }
        let xml = """
            <?xml version="1.0" encoding="UTF-8"?>
            <tv>
            <channel id="alpha.us"><display-name>Alpha News</display-name></channel>
            <programme start="\(stamp(now.addingTimeInterval(-600)))" stop="\(stamp(now.addingTimeInterval(3600)))" channel="alpha.us"><title>Alpha Live</title><desc>Live.</desc></programme>
            </tv>
            """
        let fetcher = StubFetcher()
        let runner = GuideLoadRunner(
            container: container, center: GuideLoadCenter(),
            fetchText: fetcher.fetch,
            epgFetchData: { _, _, _ in Data(xml.utf8) },
            checkpoints: store, entriesPerChunk: 2)
        await runner.resumeInterruptedLoads()

        #expect(fetcher.fetchedSlugs.isEmpty)
        #expect(store.marker(slug: "panel") == nil)
        #expect(try ModelContext(container)
            .fetchCount(FetchDescriptor<ProgrammeV2>()) == 1)
        #expect(try storedPlaylist(container)?.epgLastFetchedAt != nil)
    }

    @Test func clearCatalogPurgeTakesTheCheckpointWithIt() async throws {
        let container = try makeContainer()
        try insertPlaylist(container)
        let store = tempStore()
        await interruptLoad(
            container: container, store: store,
            text: Self.panelText, afterEntries: 4)
        #expect(store.marker(slug: "panel") != nil)
        _ = await SourceAdminService(container: container, checkpoints: store)
            .purgePlaylist(slug: "panel")
        #expect(store.marker(slug: "panel") == nil)
        #expect(store.allMarkers().isEmpty)
    }
}
