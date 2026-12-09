import Foundation
import SwiftData
import Testing
@testable import iptv_ios

/// The EPG background-ingest suite (main-thread audit, Dec 8):
/// refresh's storage half — coverage marking, the channel-id
/// read, the old-programme delete, the programme inserts,
/// the stale prune — used to run on the caller's MAIN context
/// (the playlist's whole channel list materialised there, an
/// insert+save burst per batch). These pin the background
/// replacements: same results, landed in the store, and the
/// caller's own context never touched — the counting seam is
/// the caller context's hasChanges plus a fresh-context read
/// of what landed.
@Suite(.serialized)
struct EpgIngestTests {

    private func makeContainer() throws -> ModelContainer {
        let schema = Schema([GuideChannel.self, UserPlaylist.self, EpgProgramme.self])
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        return try ModelContainer(for: schema, configurations: [config])
    }

    private func seedChannel(
        _ key: String, slug: String, tvgId: String, hasGuideData: Bool,
        in context: ModelContext
    ) {
        context.insert(GuideChannel(
            key: key, playlistSlug: slug, name: key, tvgId: tvgId,
            streamURL: "https://x/\(key).m3u8", hasGuideData: hasGuideData))
    }

    private func entry(_ id: String, _ title: String, start: Date, end: Date) -> EpgProgrammeEntry {
        EpgProgrammeEntry(channelId: id, title: title, desc: "", start: start, end: end)
    }

    @Test func backgroundCoverageMarksExactlyLikeTheMainContextVersion() async throws {
        let container = try makeContainer()
        let seed = ModelContext(container)
        seedChannel("covered", slug: "p1", tvgId: "ABC.us", hasGuideData: false, in: seed)
        seedChannel("stale", slug: "p1", tvgId: "Dropped.us", hasGuideData: true, in: seed)
        seedChannel("other", slug: "p2", tvgId: "ABC.us", hasGuideData: false, in: seed)
        try seed.save()

        let caller = ModelContext(container)
        let covered = await EpgLoader.backgroundMarkGuideCoverage(
            coveredChannelIds: ["ABC.us", "XYZ.us"], playlistSlug: "p1", in: container)
        #expect(covered == 1)
        // The caller's context did none of this work.
        #expect(!caller.hasChanges)

        let check = ModelContext(container)
        let channels = try check.fetch(FetchDescriptor<GuideChannel>(
            sortBy: [SortDescriptor(\.key)]))
        let byKey = Dictionary(uniqueKeysWithValues: channels.map { ($0.key, $0.hasGuideData) })
        #expect(byKey["covered"] == true)
        #expect(byKey["stale"] == false)
        #expect(byKey["other"] == false)
    }

    @Test func backgroundChannelIdsAreNormalisedAndScoped() async throws {
        let container = try makeContainer()
        let seed = ModelContext(container)
        seedChannel("a", slug: "p1", tvgId: "ABC.us@SD", hasGuideData: false, in: seed)
        seedChannel("b", slug: "p1", tvgId: "XYZ.us", hasGuideData: false, in: seed)
        seedChannel("c", slug: "p2", tvgId: "Other.us", hasGuideData: false, in: seed)
        try seed.save()

        let ids = await EpgLoader.backgroundChannelIds(for: "p1", in: container)
        #expect(ids == ["ABC.us", "XYZ.us"])
    }

    @Test func backgroundDeleteRemovesOnlyTheGivenChannels() async throws {
        let container = try makeContainer()
        let seed = ModelContext(container)
        let now = Date()
        seed.insert(EpgProgramme(channelId: "ABC.us", title: "A", desc: "",
                                 start: now, end: now.addingTimeInterval(600), fetchedAt: now))
        seed.insert(EpgProgramme(channelId: "Keep.us", title: "K", desc: "",
                                 start: now, end: now.addingTimeInterval(600), fetchedAt: now))
        try seed.save()

        await EpgLoader.backgroundDeleteProgrammes(forChannelIds: ["ABC.us"], in: container)

        let check = ModelContext(container)
        let remaining = try check.fetch(FetchDescriptor<EpgProgramme>())
        #expect(remaining.map(\.channelId) == ["Keep.us"])
    }

    @Test func backgroundInsertStoresEveryBatchAndReportsCounts() async throws {
        let container = try makeContainer()
        let now = Date()
        // One entry past a batch boundary: two batches.
        let total = EpgLoader.ingestBatchSize + 1
        let entries = (0..<total).map { i in
            entry("ABC.us", "T\(i)", start: now, end: now.addingTimeInterval(600))
        }
        // The batch reports arrive from the ingest's batches;
        // collect them under a lock (the callback is @Sendable).
        final class Counts: @unchecked Sendable {
            private let lock = NSLock()
            private(set) var values: [Int] = []
            func append(_ v: Int) { lock.lock(); values.append(v); lock.unlock() }
        }
        let counts = Counts()
        let stored = try await EpgLoader.backgroundInsertProgrammes(
            entries, fetchedAt: now, in: container) { counts.append($0) }
        #expect(stored == total)
        #expect(counts.values == [EpgLoader.ingestBatchSize, total])

        let check = ModelContext(container)
        #expect(try check.fetchCount(FetchDescriptor<EpgProgramme>()) == total)
    }

    /// The ingest's executor: the probe is recorded inside
    /// every insert batch, and this test is @MainActor — the
    /// same caller context as EpgLoader.refresh. Under the
    /// project's default MainActor isolation, a merely
    /// `nonisolated` ingest inherits that executor and its
    /// 5,000-row batch saves run on the main thread; the
    /// @concurrent attributes on the background* functions
    /// are what this assertion stands guard over (see
    /// GuideCatalog.scan's note).
    @Test @MainActor func backgroundInsertRunsOffMainThread() async throws {
        let container = try makeContainer()
        let now = Date()
        let entries = [entry("ABC.us", "T", start: now, end: now.addingTimeInterval(600))]
        let stored = try await EpgLoader.backgroundInsertProgrammes(
            entries, fetchedAt: now, in: container) { _ in }
        #expect(stored == 1)
        #expect(EpgLoader.ingestProbe.lastRunOnMainThread == false)
    }

    @Test func backgroundInsertHonoursCancellationBeforeTheFirstBatch() async throws {
        let container = try makeContainer()
        let now = Date()
        let entries = [entry("ABC.us", "T", start: now, end: now.addingTimeInterval(600))]
        let task = Task {
            try await EpgLoader.backgroundInsertProgrammes(
                entries, fetchedAt: now, in: container) { _ in }
        }
        task.cancel()
        await #expect(throws: CancellationError.self) {
            _ = try await task.value
        }
        let check = ModelContext(container)
        #expect(try check.fetchCount(FetchDescriptor<EpgProgramme>()) == 0)
    }

    @Test func backgroundPruneRemovesOnlyStaleProgrammes() async throws {
        let container = try makeContainer()
        let seed = ModelContext(container)
        let now = Date()
        seed.insert(EpgProgramme(channelId: "ABC.us", title: "Old", desc: "",
                                 start: now.addingTimeInterval(-7200),
                                 end: now.addingTimeInterval(-3601), fetchedAt: now))
        seed.insert(EpgProgramme(channelId: "ABC.us", title: "Now", desc: "",
                                 start: now, end: now.addingTimeInterval(600), fetchedAt: now))
        try seed.save()

        await EpgLoader.backgroundPruneStaleProgrammes(in: container)

        let check = ModelContext(container)
        let remaining = try check.fetch(FetchDescriptor<EpgProgramme>())
        #expect(remaining.map(\.title) == ["Now"])
    }
}
