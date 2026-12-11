// EpgIngestServiceTests.swift
//
// Milestone 8 of the rebuild (docs/REBUILD.md B.7): the
// EPG ingest's semantics, driven end-to-end with a stub
// fetcher (no network in the test target) over an
// in-memory v2 store. The rules pinned are v1's EpgLoader
// semantics (Part A.6), now on ProgrammeV2 / ChannelV2:
//   - coverage is marked from the guide's own channel
//     index, scoped to the playlist's channels — stale
//     marks cleared, other playlists untouched, a channel
//     with no tvg-id never covered;
//   - programmes are stored only for the playlist's own
//     channel ids (unknown ids skipped), and only that
//     id set loses its old programmes on a re-ingest;
//   - a failed fetch leaves the stored programmes
//     untouched and stamps the error on the playlist row;
//   - the 30-minute throttle skips a recent fetch unless
//     forced; a playlist with no guide URL never runs;
//   - the ".gz" retry fires only when both passes of the
//     first download found nothing;
//   - the stale prune removes only programmes that ended
//     over an hour ago.

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

@Suite(.serialized)
struct EpgIngestServiceTests {

    // MARK: - Fixtures

    /// The fetcher stub: serves bytes per URL, or throws,
    /// and records every URL it was asked for. An actor,
    /// so the @Sendable fetcher closure can call it from
    /// the service's executor.
    private actor StubGuideFetcher {
        private(set) var requestedURLs: [String] = []
        private var dataByURL: [String: Data] = [:]
        private var error: Error?

        func serve(_ data: Data, for url: String) { dataByURL[url] = data }
        func fail(with error: Error) { self.error = error }
        func unfail() { error = nil }

        func fetch(_ urlString: String, authorization: String?, overrides: PlaylistHeaderOverrides) async throws -> Data {
            requestedURLs.append(urlString)
            if let error { throw error }
            return dataByURL[urlString] ?? Data()
        }
    }

    /// Progress reports collected under a lock (the
    /// progress callback is @Sendable) — v1's EpgIngestTests
    /// collector shape.
    private final class ProgressLog: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var values: [EpgIngestProgress] = []
        func append(_ value: EpgIngestProgress) {
            lock.lock(); values.append(value); lock.unlock()
        }
    }

    private static let timestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMddHHmmss Z"
        return formatter
    }()

    private func xmltv(
        channels: [String],
        programmes: [(channel: String, title: String, start: Date, end: Date)]
    ) -> String {
        var xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<tv>\n"
        for channel in channels {
            xml += "<channel id=\"\(channel)\"><display-name>\(channel)</display-name></channel>\n"
        }
        for programme in programmes {
            let start = Self.timestampFormatter.string(from: programme.start)
            let stop = Self.timestampFormatter.string(from: programme.end)
            xml += "<programme start=\"\(start)\" stop=\"\(stop)\" channel=\"\(programme.channel)\"><title>\(programme.title)</title></programme>\n"
        }
        return xml + "</tv>\n"
    }

    private func makeStore() throws -> ModelContainer {
        try RebuildSchema.makeContainer(inMemory: true)
    }

    private func insertPlaylist(
        _ context: ModelContext, slug: String,
        epgURL: String = "https://guides.example/guide.xml"
    ) -> PlaylistV2 {
        let playlist = PlaylistV2(
            slug: slug, name: slug,
            url: "https://example.com/\(slug).m3u", kind: .live,
            epgURL: epgURL)
        context.insert(playlist)
        return playlist
    }

    private func insertChannel(
        _ context: ModelContext, key: String, slug: String,
        tvgId: String, hasGuideData: Bool = false
    ) {
        context.insert(ChannelV2(
            key: key, playlistSlug: slug, name: key, tvgId: tvgId,
            primaryStreamURL: "https://example.com/\(key).m3u8",
            hasGuideData: hasGuideData,
            tvgKey: IngestProjection.tvgKey(tvgId: tvgId)))
    }

    private func storedPlaylist(
        _ container: ModelContainer, slug: String
    ) throws -> PlaylistV2? {
        let context = ModelContext(container)
        return try context.fetch(FetchDescriptor<PlaylistV2>(
            predicate: #Predicate { $0.slug == slug })).first
    }

    private func coverageByKey(_ container: ModelContainer) throws -> [String: Bool] {
        let context = ModelContext(container)
        let channels = try context.fetch(FetchDescriptor<ChannelV2>())
        return Dictionary(uniqueKeysWithValues: channels.map { ($0.key, $0.hasGuideData) })
    }

    private func storedProgrammes(_ container: ModelContainer) throws -> [ProgrammeV2] {
        let context = ModelContext(container)
        return try context.fetch(FetchDescriptor<ProgrammeV2>(
            sortBy: [SortDescriptor(\.start)]))
    }

    // MARK: - The ingest

    @Test func ingestMarksCoverageAndStoresOnlyKnownProgrammes() async throws {
        let container = try makeStore()
        let seed = ModelContext(container)
        insertPlaylist(seed, slug: "p1")
        insertChannel(seed, key: "c1", slug: "p1", tvgId: "ABC.us@SD")
        insertChannel(seed, key: "c2", slug: "p1", tvgId: "XYZ.us")
        insertChannel(seed, key: "c3", slug: "p1", tvgId: "")
        insertChannel(seed, key: "c4", slug: "p1", tvgId: "Dropped.us", hasGuideData: true)
        insertPlaylist(seed, slug: "p2")
        insertChannel(seed, key: "c9", slug: "p2", tvgId: "ABC.us")
        try seed.save()

        let now = Date()
        let guide = xmltv(
            channels: ["ABC.us@SD", "XYZ.us"],
            programmes: [
                (channel: "ABC.us@SD", title: "Now Show",
                 start: now.addingTimeInterval(-1800), end: now.addingTimeInterval(1800)),
                (channel: "XYZ.us", title: "Evening Show",
                 start: now.addingTimeInterval(3 * 3600), end: now.addingTimeInterval(4 * 3600)),
                (channel: "unknown.tv", title: "Stranger",
                 start: now.addingTimeInterval(-900), end: now.addingTimeInterval(900)),
                (channel: "ABC.us@SD", title: "Ancient Show",
                 start: now.addingTimeInterval(-3 * 3600), end: now.addingTimeInterval(-2 * 3600)),
            ])
        let stub = StubGuideFetcher()
        await stub.serve(Data(guide.utf8), for: "https://guides.example/guide.xml")
        let service = EpgIngestService(container: container, fetchData: stub.fetch)
        let progress = ProgressLog()

        let input = EpgIngestInput(slug: "p1", epgURL: "https://guides.example/guide.xml")
        let report = try await service.ingest(input: input) { progress.append($0) }

        #expect(report.didRun)
        #expect(report.channelsCovered == 2)
        #expect(report.programmesStored == 2)
        #expect(report.ranOnMainThread == false)

        // Coverage: the guide's channels marked, the
        // no-tvg-id channel never, the stale mark cleared,
        // the other playlist's channel untouched.
        let coverage = try coverageByKey(container)
        #expect(coverage["c1"] == true)
        #expect(coverage["c2"] == true)
        #expect(coverage["c3"] == false)
        #expect(coverage["c4"] == false)
        #expect(coverage["c9"] == false)

        // Stored: only this playlist's channels, only in
        // the window — the unknown id and the stale
        // programme never landed.
        let programmes = try storedProgrammes(container)
        #expect(programmes.map(\.title) == ["Now Show", "Evening Show"])
        #expect(Set(programmes.map(\.channelId)) == ["ABC.us", "XYZ.us"])

        // The row's guide facts are stamped.
        let row = try storedPlaylist(container, slug: "p1")
        #expect(row?.epgLastFetchedAt != nil)
        #expect(row?.epgLastFetchError == nil)

        // Progress: coverage first, then the stored count.
        // Coverage carries its one-shot Guide-rebuild cue
        // (Dec 10 favourites-first: Guide Only and the
        // counts move when the marks land).
        #expect(progress.values.first == EpgIngestProgress(
            coveredChannels: 2, programmesStored: 0, coverageJustMarked: true))
        // The last report is the one committed tier's
        // rebuild cue (tiered commits, Dec 10, 2026) -
        // this test predated it and expected a plain
        // count report. Nothing here is starred, and
        // favoritesStored says so: 0, on every report.
        #expect(progress.values.last == EpgIngestProgress(
            coveredChannels: 2, programmesStored: 2, tierJustStored: true,
            programmesKept: 2, tier: 4))
        #expect(progress.values.allSatisfy { $0.favoritesStored == 0 })
        #expect(progress.values.filter(\.tierJustStored).count == 1)
    }

    @Test func reingestReplacesProgrammesWithoutDuplicating() async throws {
        let container = try makeStore()
        let seed = ModelContext(container)
        insertPlaylist(seed, slug: "p1")
        insertChannel(seed, key: "c1", slug: "p1", tvgId: "ABC.us")
        try seed.save()

        let stub = StubGuideFetcher()
        let service = EpgIngestService(container: container, fetchData: stub.fetch)
        let input = EpgIngestInput(slug: "p1", epgURL: "https://guides.example/guide.xml")
        let now = Date()

        let first = xmltv(channels: ["ABC.us"], programmes: [
            (channel: "ABC.us", title: "First Title",
             start: now.addingTimeInterval(-1800), end: now.addingTimeInterval(1800)),
        ])
        await stub.serve(Data(first.utf8), for: "https://guides.example/guide.xml")
        _ = try await service.ingest(input: input, force: true)

        let second = xmltv(channels: ["ABC.us"], programmes: [
            (channel: "ABC.us", title: "Second Title",
             start: now.addingTimeInterval(-1800), end: now.addingTimeInterval(1800)),
        ])
        await stub.serve(Data(second.utf8), for: "https://guides.example/guide.xml")
        let report = try await service.ingest(input: input, force: true)

        #expect(report.programmesStored == 1)
        let programmes = try storedProgrammes(container)
        #expect(programmes.map(\.title) == ["Second Title"])
    }

    @Test func failedFetchLeavesStoredProgrammesAndStampsError() async throws {
        let container = try makeStore()
        let seed = ModelContext(container)
        insertPlaylist(seed, slug: "p1")
        insertChannel(seed, key: "c1", slug: "p1", tvgId: "ABC.us")
        try seed.save()

        let stub = StubGuideFetcher()
        let service = EpgIngestService(container: container, fetchData: stub.fetch)
        let input = EpgIngestInput(slug: "p1", epgURL: "https://guides.example/guide.xml")
        let now = Date()
        let guide = xmltv(channels: ["ABC.us"], programmes: [
            (channel: "ABC.us", title: "Kept Show",
             start: now.addingTimeInterval(-1800), end: now.addingTimeInterval(1800)),
        ])
        await stub.serve(Data(guide.utf8), for: "https://guides.example/guide.xml")
        _ = try await service.ingest(input: input, force: true)
        let firstStamp = try storedPlaylist(container, slug: "p1")?.epgLastFetchedAt
        #expect(firstStamp != nil)

        await stub.fail(with: EpgErrorV2.badStatus(500))
        await #expect(throws: EpgErrorV2.self) {
            _ = try await service.ingest(input: input, force: true)
        }

        // Yesterday's data survives a failed refresh, and
        // the failure lives on the row.
        let programmes = try storedProgrammes(container)
        #expect(programmes.map(\.title) == ["Kept Show"])
        let row = try storedPlaylist(container, slug: "p1")
        #expect(row?.epgLastFetchError == "The guide host answered 500.")
        #expect(row?.epgLastFetchedAt == firstStamp)
    }

    @Test func throttleSkipsRecentFetchUnlessForced() async throws {
        let container = try makeStore()
        let seed = ModelContext(container)
        insertPlaylist(seed, slug: "p1")
        insertChannel(seed, key: "c1", slug: "p1", tvgId: "ABC.us")
        try seed.save()

        let stub = StubGuideFetcher()
        let now = Date()
        let guide = xmltv(channels: ["ABC.us"], programmes: [
            (channel: "ABC.us", title: "Show",
             start: now.addingTimeInterval(-1800), end: now.addingTimeInterval(1800)),
        ])
        await stub.serve(Data(guide.utf8), for: "https://guides.example/guide.xml")
        let service = EpgIngestService(container: container, fetchData: stub.fetch)
        let input = EpgIngestInput(slug: "p1", epgURL: "https://guides.example/guide.xml")

        let first = try await service.ingest(input: input)
        #expect(first.didRun)
        let afterFirst = await stub.requestedURLs.count
        #expect(afterFirst == 1)

        // Within 30 minutes, an unforced ingest is a
        // no-op — the fetcher is never asked again.
        let second = try await service.ingest(input: input)
        #expect(!second.didRun)
        #expect(second.programmesStored == 0)
        let afterSecond = await stub.requestedURLs.count
        #expect(afterSecond == 1)

        // Forced (pull-to-refresh) ignores the throttle.
        let third = try await service.ingest(input: input, force: true)
        #expect(third.didRun)
        let afterThird = await stub.requestedURLs.count
        #expect(afterThird == 2)
    }

    @Test func playlistWithoutGuideURLNeverRuns() async throws {
        let container = try makeStore()
        let seed = ModelContext(container)
        insertPlaylist(seed, slug: "p1", epgURL: "")
        try seed.save()

        let stub = StubGuideFetcher()
        let service = EpgIngestService(container: container, fetchData: stub.fetch)
        let report = try await service.ingest(
            input: EpgIngestInput(slug: "p1", epgURL: ""), force: true)
        #expect(!report.didRun)
        let requested = await stub.requestedURLs
        #expect(requested.isEmpty)
    }

    @Test func otherPlaylistsProgrammesSurviveAnIngest() async throws {
        let container = try makeStore()
        let seed = ModelContext(container)
        insertPlaylist(seed, slug: "p1")
        insertChannel(seed, key: "c1", slug: "p1", tvgId: "ABC.us")
        insertPlaylist(seed, slug: "p2")
        insertChannel(seed, key: "c2", slug: "p2", tvgId: "DEF.us")
        let now = Date()
        // A programme stored by p2's guide earlier.
        seed.insert(ProgrammeV2(
            channelId: "DEF.us", title: "Other Show", desc: "",
            start: now.addingTimeInterval(-1800),
            end: now.addingTimeInterval(1800), fetchedAt: now))
        try seed.save()

        let stub = StubGuideFetcher()
        let guide = xmltv(channels: ["ABC.us"], programmes: [
            (channel: "ABC.us", title: "My Show",
             start: now.addingTimeInterval(-1800), end: now.addingTimeInterval(1800)),
        ])
        await stub.serve(Data(guide.utf8), for: "https://guides.example/guide.xml")
        let service = EpgIngestService(container: container, fetchData: stub.fetch)
        _ = try await service.ingest(
            input: EpgIngestInput(slug: "p1", epgURL: "https://guides.example/guide.xml"),
            force: true)

        // The delete was scoped to p1's channel ids: p2's
        // programme is still there, next to p1's new one.
        let programmes = try storedProgrammes(container)
        #expect(Set(programmes.map(\.title)) == ["My Show", "Other Show"])
    }

    @Test func gzRetryFiresOnlyWhenBothPassesFindNothing() async throws {
        let container = try makeStore()
        let seed = ModelContext(container)
        insertPlaylist(seed, slug: "p1", epgURL: "https://guides.example/guide.xml.gz")
        insertChannel(seed, key: "c1", slug: "p1", tvgId: "ABC.us")
        try seed.save()

        let stub = StubGuideFetcher()
        // The .gz address serves junk (neither pass finds
        // anything); the stripped address serves the guide.
        await stub.serve(Data("definitely not a guide".utf8),
                         for: "https://guides.example/guide.xml.gz")
        let now = Date()
        let guide = xmltv(channels: ["ABC.us"], programmes: [
            (channel: "ABC.us", title: "Retried Show",
             start: now.addingTimeInterval(-1800), end: now.addingTimeInterval(1800)),
        ])
        await stub.serve(Data(guide.utf8), for: "https://guides.example/guide.xml")

        let service = EpgIngestService(container: container, fetchData: stub.fetch)
        let report = try await service.ingest(
            input: EpgIngestInput(slug: "p1", epgURL: "https://guides.example/guide.xml.gz"),
            force: true)
        #expect(report.didRun)
        #expect(report.programmesStored == 1)
        let requested = await stub.requestedURLs
        #expect(requested == [
            "https://guides.example/guide.xml.gz",
            "https://guides.example/guide.xml",
        ])
        let programmes = try storedProgrammes(container)
        #expect(programmes.map(\.title) == ["Retried Show"])
    }

    // MARK: - The prune

    @Test func pruneRemovesOnlyStaleProgrammes() async throws {
        let container = try makeStore()
        let seed = ModelContext(container)
        let now = Date()
        seed.insert(ProgrammeV2(
            channelId: "ABC.us", title: "Long Gone", desc: "",
            start: now.addingTimeInterval(-3 * 3600),
            end: now.addingTimeInterval(-2 * 3600), fetchedAt: now))
        seed.insert(ProgrammeV2(
            channelId: "ABC.us", title: "Just Ended", desc: "",
            start: now.addingTimeInterval(-3600),
            end: now.addingTimeInterval(-1800), fetchedAt: now))
        seed.insert(ProgrammeV2(
            channelId: "ABC.us", title: "Still On", desc: "",
            start: now.addingTimeInterval(-1800),
            end: now.addingTimeInterval(1800), fetchedAt: now))
        try seed.save()

        let service = EpgIngestService(container: container)
        let pruned = await service.pruneStaleProgrammes()
        #expect(pruned == 1)
        let programmes = try storedProgrammes(container)
        #expect(Set(programmes.map(\.title)) == ["Just Ended", "Still On"])
    }
}
