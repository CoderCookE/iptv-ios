#if os(iOS)
import Testing
import Foundation
import SwiftData
@testable import iptv_ios

/// The Guide programme-window suite (the per-row @Query
/// removal). Before: ChannelProgrammeRow carried its own
/// @Query over the unindexed EpgProgramme.channelId, so every
/// rendered or recycled row ran its own scan of the programme
/// store on the main context — up to ~300 scans for one page
/// of channels, repaid per row on every scroll. Pinned here:
/// the window is fetched ONCE per signature on a background
/// context; rows render from handed values with zero fetches;
/// a signature change refetches exactly once; and the four
/// coverage cases display exactly what they displayed before.
@Suite(.serialized)
@MainActor
struct GuideProgrammeWindowTests {

    private func makeContainer() throws -> ModelContainer {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        return try ModelContainer(
            for: GuideChannel.self, VodFilm.self, UserPlaylist.self,
                 ViewingProfile.self, Favorite.self, EpgProgramme.self,
                 TmdbCacheEntry.self, WatchProviderPref.self,
            configurations: config)
    }

    /// Window: 11:00–23:00 (the grid's 12 hours from the
    /// previous hour's start, for a noon "now").
    private let windowStart = Date(timeIntervalSince1970: 1_700_000_000 - 3600)
    private var hoursShown: Int { 12 }
    private func at(_ hoursFromWindowStart: Double) -> Date {
        windowStart.addingTimeInterval(hoursFromWindowStart * 3600)
    }

    private func insertProgramme(
        _ context: ModelContext, channelId: String, title: String,
        startOffset: Double, endOffset: Double
    ) {
        context.insert(EpgProgramme(
            channelId: channelId, title: title,
            start: at(startOffset), end: at(endOffset)))
    }

    /// A store with: channel A — two programmes in the window
    /// (inserted out of order), one straddling the window
    /// start, one entirely before the window, one entirely
    /// after it; channel B — one in the window; channel C —
    /// none at all.
    private func seededContainer() throws -> ModelContainer {
        let container = try makeContainer()
        let context = ModelContext(container)
        insertProgramme(context, channelId: "a", title: "A Later", startOffset: 3, endOffset: 4)
        insertProgramme(context, channelId: "a", title: "A Early", startOffset: 1, endOffset: 2)
        insertProgramme(context, channelId: "a", title: "A Straddle", startOffset: -1, endOffset: 0.5)
        insertProgramme(context, channelId: "a", title: "A Before", startOffset: -3, endOffset: -0.5)
        insertProgramme(context, channelId: "a", title: "A After", startOffset: 12.5, endOffset: 13)
        insertProgramme(context, channelId: "b", title: "B One", startOffset: 2, endOffset: 3)
        try context.save()
        return container
    }

    private func signature(
        ids: [String] = ["a", "b", "c"],
        windowStart: Date? = nil,
        epgLoadingSlugs: Set<String> = [],
        channelsVersion: Int = 1
    ) -> GuideProgrammeWindowSignature {
        GuideProgrammeWindowSignature(
            channelIds: ids,
            windowStart: windowStart ?? self.windowStart,
            hoursShown: hoursShown,
            epgLoadingSlugs: epgLoadingSlugs,
            channelsVersion: channelsVersion)
    }

    // MARK: - The window fetch itself

    @Test func windowFetchGroupsInWindowProgrammesByChannelSortedByStart() async throws {
        let container = try seededContainer()
        let grouped = await GuideProgrammeWindow.fetch(
            channelIds: ["a", "b", "c"],
            windowStart: windowStart, hoursShown: hoursShown,
            in: container)
        // A: the straddler and the two in-window programmes,
        // in start order; the before/after ones excluded by
        // the same overlap clauses the row @Query used.
        #expect(grouped["a"]?.map(\.title) == ["A Straddle", "A Early", "A Later"])
        #expect(grouped["b"]?.map(\.title) == ["B One"])
        // C has no programmes: no entry (the store's lookup
        // turns that into the empty array the row renders).
        #expect(grouped["c"] == nil)
    }

    @Test func windowFetchWritesNothingAndLeavesTheCallerContextAlone() async throws {
        let container = try seededContainer()
        let caller = ModelContext(container)
        #expect(caller.hasChanges == false)
        _ = await GuideProgrammeWindow.fetch(
            channelIds: ["a"], windowStart: windowStart,
            hoursShown: hoursShown, in: container)
        // Read-only, and on its own context: the caller's
        // context was never fetched into or written to.
        #expect(caller.hasChanges == false)
        let fresh = ModelContext(container)
        #expect(try fresh.fetch(FetchDescriptor<EpgProgramme>()).count == 6)
    }

    @Test func valueHelpersMatchTheModelHelpers() {
        let programme = EpgProgramme(
            channelId: "a", title: "T", start: at(1), end: at(3))
        let value = GuideProgrammeValue(
            channelId: "a", title: "T", start: at(1), end: at(3))
        let now = at(2)
        #expect(value.minutesLeft(from: now) == programme.minutesLeft(from: now))
        #expect(value.progress(at: now) == programme.progress(at: now))
    }

    // MARK: - Once per signature; rows never fetch

    @Test func rowsRenderFromValuesWithZeroFetches() async throws {
        let container = try seededContainer()
        let store = GuideProgrammeWindowStore()
        await store.loadIfNeeded(signature(), in: container)
        #expect(store.fetchCount == 1)
        // Render a 300-row page's worth of rows — each row
        // asks the store for its channel's values, the way
        // programmeRow does. 300 lookups, zero new fetches:
        // the per-row @Query world needed up to 300 scans of
        // the programme store for this.
        let ids = ["a", "b", "c"]
        for index in 0..<300 {
            _ = store.programmes(for: ids[index % ids.count])
        }
        #expect(store.fetchCount == 1)
        #expect(store.programmes(for: "a").map(\.title) == ["A Straddle", "A Early", "A Later"])
        #expect(store.programmes(for: "c").isEmpty)
    }

    @Test func sameSignatureFetchesExactlyOnce() async throws {
        let container = try seededContainer()
        let store = GuideProgrammeWindowStore()
        await store.loadIfNeeded(signature(), in: container)
        await store.loadIfNeeded(signature(), in: container)
        await store.loadIfNeeded(signature(), in: container)
        #expect(store.fetchCount == 1)
        #expect(store.loadedSignature == signature())
    }

    @Test func eachSignatureChangeRefetchesExactlyOnce() async throws {
        let container = try seededContainer()
        let store = GuideProgrammeWindowStore()
        await store.loadIfNeeded(signature(), in: container)
        #expect(store.fetchCount == 1)
        // A page appended (the loaded id set grew).
        await store.loadIfNeeded(signature(ids: ["a", "b", "c", "d"]), in: container)
        #expect(store.fetchCount == 2)
        // The hour rolled over (a new window start).
        await store.loadIfNeeded(
            signature(ids: ["a", "b", "c", "d"], windowStart: at(1)), in: container)
        #expect(store.fetchCount == 3)
        // The EPG-loading set changed (a load starting or
        // finishing — either way the window's data may have).
        await store.loadIfNeeded(
            signature(ids: ["a", "b", "c", "d"], windowStart: at(1),
                      epgLoadingSlugs: ["p1"]), in: container)
        #expect(store.fetchCount == 4)
        // A catalog rebuild (a playlist refresh landed).
        await store.loadIfNeeded(
            signature(ids: ["a", "b", "c", "d"], windowStart: at(1),
                      epgLoadingSlugs: ["p1"], channelsVersion: 2), in: container)
        #expect(store.fetchCount == 5)
        // And the settled signature fetches no more.
        await store.loadIfNeeded(
            signature(ids: ["a", "b", "c", "d"], windowStart: at(1),
                      epgLoadingSlugs: ["p1"], channelsVersion: 2), in: container)
        #expect(store.fetchCount == 5)
    }

    // MARK: - Row semantics: the four coverage cases

    @Test func rowDisplayPreservesTheFourCoverageCases() {
        // Covered, programmes in the window → blocks (whether
        // or not a load is also running for another playlist).
        #expect(GuideProgrammeRowDisplay.decide(
            programmesEmpty: false, isEpgLoading: false) == .blocks)
        #expect(GuideProgrammeRowDisplay.decide(
            programmesEmpty: false, isEpgLoading: true) == .blocks)
        // Covered, mid-ingest → "Loading…".
        let loading = GuideProgrammeRowDisplay.decide(
            programmesEmpty: true, isEpgLoading: true)
        #expect(loading == .loading)
        #expect(loading.emptyLabel == "Loading…")
        // Covered-but-empty in the window → "Unknown"; a
        // playlist with no guide at all → also "Unknown",
        // exactly as the row has always shown both.
        let unknown = GuideProgrammeRowDisplay.decide(
            programmesEmpty: true, isEpgLoading: false)
        #expect(unknown == .unknown)
        #expect(unknown.emptyLabel == "Unknown")
    }

    /// The window fetch's executor: the probe is recorded
    /// inside every chunk's fetch, and the fetch is called
    /// here from this @MainActor suite — the same caller
    /// context as GuideProgrammeWindowStore.loadIfNeeded.
    /// Under default MainActor isolation a merely
    /// `nonisolated` fetch inherits that executor; the
    /// fetch's @concurrent attribute is what this stands
    /// guard over (see GuideCatalog.scan's note).
    @Test func windowFetchRunsOffMainThread() async throws {
        let container = try seededContainer()
        let values = await GuideProgrammeWindow.fetch(
            channelIds: ["a", "b", "c"],
            windowStart: windowStart, hoursShown: 12, in: container)
        #expect(values["a"]?.map(\.title) == ["A Straddle", "A Early", "A Later"])
        #expect(GuideProgrammeWindow.windowProbe.lastRunOnMainThread == false)
    }

    /// The programme-title search fetch (moved off the view's
    /// main context): matching is by title within the window
    /// — a programme outside the window does not match even
    /// when its title does — and the fetch records its
    /// executor as off-main even though this suite is
    /// @MainActor.
    @Test func searchFetchMatchesTitlesInWindowOffMain() async throws {
        let container = try seededContainer()
        let windowEnd = at(12)
        let early = await GuideProgrammeWindow.searchMatchingChannelIds(
            query: "Early", windowStart: windowStart, windowEnd: windowEnd, in: container)
        #expect(early == ["a"])
        let before = await GuideProgrammeWindow.searchMatchingChannelIds(
            query: "Before", windowStart: windowStart, windowEnd: windowEnd, in: container)
        #expect(before.isEmpty)
        let none = await GuideProgrammeWindow.searchMatchingChannelIds(
            query: "No Such Show", windowStart: windowStart, windowEnd: windowEnd, in: container)
        #expect(none.isEmpty)
        #expect(GuideProgrammeWindow.searchProbe.lastRunOnMainThread == false)
    }
}
#endif
