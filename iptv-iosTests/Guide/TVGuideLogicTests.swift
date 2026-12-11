// TVGuideLogicTests.swift
//
// M11b of the rebuild (docs/REBUILD.md B.7, the M11
// slice plan): the Apple TV Guide's pure logic and its
// channel list model, pinned from the iOS test target —
// which is why both live in the shared sources.
//
// What is pinned:
//   - Grid geometry: hour offsets clamp to the fetched
//     window, Now's offset puts the current hour first,
//     the now line exists only inside the visible slice,
//     and programme blocks clip at both edges with zero
//     width meaning no block (and no invented minimum
//     width — TV blocks are not focus stops).
//   - Now/next: the boundary belongs to the programme
//     starting, next begins where current ends (never
//     current as its own next), gaps and empty guides
//     stay honest.
//   - Selection: the detail strip keeps the remembered
//     channel while it is loaded, falls to the first row
//     when a filter removed it, and initial focus is
//     claimed only when nothing holds it.
//   - Filters: the TV applies only what it has controls
//     for (no country, no only-guide-data), unplayable
//     always hidden, categories in the iPhone drawer's
//     order.
//   - The list model against a real in-memory store:
//     scan + first page + paging over the key list,
//     appearance gating (the same key never rescans),
//     category/favourites/search filters through the
//     service, and programme-title search keys.

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

@Suite(.serialized)
struct TVGuideLogicTests {

    /// A fixed window start; every date below is an
    /// offset from it, so no test reads a clock or a
    /// time zone.
    private let windowStart = Date(timeIntervalSince1970: 1_700_000_000)

    private func at(_ hours: Double) -> Date {
        windowStart.addingTimeInterval(hours * 3600)
    }

    private func programme(_ title: String, _ start: Double, _ end: Double) -> ProgrammeRow {
        ProgrammeRow(channelId: "ch", title: title, start: at(start), end: at(end))
    }

    // MARK: - Grid geometry

    @Test func hourOffsetsClampToTheFetchedWindow() {
        #expect(TVGuideGridMath.fetchedHours == 12)
        #expect(TVGuideGridMath.visibleHours == 3)
        #expect(TVGuideGridMath.maxHourOffset == 9)
        #expect(TVGuideGridMath.clampedHourOffset(-4) == 0)
        #expect(TVGuideGridMath.clampedHourOffset(0) == 0)
        #expect(TVGuideGridMath.clampedHourOffset(5) == 5)
        #expect(TVGuideGridMath.clampedHourOffset(99) == 9)
        #expect(!TVGuideGridMath.canStepEarlier(0))
        #expect(TVGuideGridMath.canStepEarlier(1))
        #expect(TVGuideGridMath.canStepLater(8))
        #expect(!TVGuideGridMath.canStepLater(9))
        // Out-of-range offsets answer as their clamp, so
        // a header button can never enable a step into
        // hours nobody fetched.
        #expect(!TVGuideGridMath.canStepLater(99))
        #expect(!TVGuideGridMath.canStepEarlier(-1))
    }

    @Test func defaultOffsetPutsTheCurrentHourFirst() {
        // GuideWindowMath starts the fetch at the previous
        // hour; offset 1 is the current hour's start.
        #expect(TVGuideGridMath.defaultHourOffset == 1)
        #expect(TVGuideGridMath.visibleStart(
            windowStart: windowStart, hourOffset: 1) == at(1))
        #expect(TVGuideGridMath.hourStarts(
            windowStart: windowStart, hourOffset: 1) == [at(1), at(2), at(3)])
        // The last slice ends exactly where the fetch does.
        #expect(TVGuideGridMath.hourStarts(
            windowStart: windowStart, hourOffset: 9) == [at(9), at(10), at(11)])
    }

    @Test func nowLineExistsOnlyInsideTheSlice() {
        let start = at(1)
        #expect(TVGuideGridMath.nowLineX(
            now: at(1.5), visibleStart: start, hourWidth: 400) == 200)
        #expect(TVGuideGridMath.nowLineX(
            now: at(1), visibleStart: start, hourWidth: 400) == 0)
        #expect(TVGuideGridMath.nowLineX(
            now: at(4), visibleStart: start, hourWidth: 400) == 1200)
        // Stepped away from now: no line, not a line
        // pinned to an edge.
        #expect(TVGuideGridMath.nowLineX(
            now: at(0.5), visibleStart: start, hourWidth: 400) == nil)
        #expect(TVGuideGridMath.nowLineX(
            now: at(4.5), visibleStart: start, hourWidth: 400) == nil)
    }

    @Test func blocksClipAtBothEdges() {
        let start = at(1)          // slice: hours 1...4
        let now = at(1.5)
        func block(_ p: ProgrammeRow) -> TVProgrammeBlockLayout? {
            TVGuideGridMath.block(
                programme: p, visibleStart: start, hourWidth: 400, now: now)
        }
        // Wholly inside, on now.
        #expect(block(programme("News", 1, 2)) == TVProgrammeBlockLayout(
            x: 0, width: 400, isCurrent: true, startsBeforeSlice: false))
        // Started before the slice: cut at the edge, and
        // the block knows its start is off screen.
        #expect(block(programme("Film", 0, 2.5)) == TVProgrammeBlockLayout(
            x: 0, width: 600, isCurrent: true, startsBeforeSlice: true))
        // Runs past the right edge.
        #expect(block(programme("Match", 3.5, 6)) == TVProgrammeBlockLayout(
            x: 1000, width: 200, isCurrent: false, startsBeforeSlice: false))
        // Five minutes is five minutes wide — no finger
        // target minimum on a row-focus grid.
        let short = block(programme("Weather", 2, 2 + 5.0 / 60))
        #expect(short != nil)
        #expect(abs((short?.width ?? 0) - 400.0 * 5 / 60) < 0.001)
        // Outside, and exactly touching an edge: nothing.
        #expect(block(programme("Before", -1, 0.5)) == nil)
        #expect(block(programme("EndsAtEdge", 0, 1)) == nil)
        #expect(block(programme("StartsAtEdge", 4, 5)) == nil)
        #expect(block(programme("After", 5, 6)) == nil)
    }

    // MARK: - Now / next

    @Test func nowNextBoundariesGapsAndOverlaps() {
        let guide = [
            programme("One", 1, 2),
            programme("Two", 2, 3),
            programme("Four", 4, 5),
        ]
        var result = TVNowNextLogic.nowNext(programmes: guide, now: at(1.5))
        #expect(result.current?.title == "One")
        #expect(result.next?.title == "Two")
        // The exact boundary belongs to the programme
        // starting — and it is not its own next (the M10
        // Guide's first-start->=now named it as both).
        result = TVNowNextLogic.nowNext(programmes: guide, now: at(2))
        #expect(result.current?.title == "Two")
        #expect(result.next?.title == "Four")
        // A gap: nothing current, next is what is coming.
        result = TVNowNextLogic.nowNext(programmes: guide, now: at(3.5))
        #expect(result.current == nil)
        #expect(result.next?.title == "Four")
        // Past everything, and no guide at all.
        #expect(TVNowNextLogic.nowNext(programmes: guide, now: at(9))
            == TVNowNext(current: nil, next: nil))
        #expect(TVNowNextLogic.nowNext(programmes: [], now: at(1))
            == TVNowNext(current: nil, next: nil))
        // Overlapping guide data: next begins where the
        // current programme ends, not inside it.
        let overlapping = [
            programme("Long", 1, 4),
            programme("Inside", 2, 3),
            programme("After", 4, 5),
        ]
        result = TVNowNextLogic.nowNext(programmes: overlapping, now: at(1.5))
        #expect(result.current?.title == "Long")
        #expect(result.next?.title == "After")
    }

    // MARK: - Selection

    @Test func detailRowRemembersThenFallsBack() throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        let rows = ["a", "b", "c"].map { key in
            let channel = ChannelV2(
                key: key, playlistSlug: "s", name: key.uppercased(),
                primaryStreamURL: "https://edge.example/\(key).m3u8")
            context.insert(channel)
            return ChannelRow(channel)
        }
        #expect(TVGuideSelectionLogic.detailRow(rows: rows, detailKey: "b")?.key == "b")
        // A filter removed the remembered channel: the
        // top of what is there, not a ghost.
        #expect(TVGuideSelectionLogic.detailRow(rows: rows, detailKey: "gone")?.key == "a")
        #expect(TVGuideSelectionLogic.detailRow(rows: rows, detailKey: nil)?.key == "a")
        #expect(TVGuideSelectionLogic.detailRow(rows: [], detailKey: "b") == nil)

        #expect(TVGuideSelectionLogic.shouldClaimInitialFocus(
            focusIsNil: true, rowsEmpty: false))
        #expect(!TVGuideSelectionLogic.shouldClaimInitialFocus(
            focusIsNil: false, rowsEmpty: false))
        #expect(!TVGuideSelectionLogic.shouldClaimInitialFocus(
            focusIsNil: true, rowsEmpty: true))
    }

    // MARK: - Filters and search

    @Test func tvFilterDefaultsAndControls() {
        let filter = TVGuideFilterLogic.filter(
            slugs: ["panel"], category: "News",
            favoritesOnly: true, favoriteKeys: ["a"],
            adultVisible: false, searchQuery: "  cnn  ",
            programmeTvgKeys: ["cnn.us"])
        #expect(filter.slugs == ["panel"])
        #expect(filter.category == "News")
        #expect(filter.favoritesOnly)
        // Defaults: no country, no only-guide-data. Since
        // M11d the TV HAS those controls and the stored
        // values apply — SettingsOrganizationV2Tests pins
        // that half.
        #expect(filter.country == nil)
        #expect(!filter.onlyGuideData)
        // A row Select cannot play is a dead focus stop.
        #expect(filter.hideUnplayable)
        #expect(filter.searchQuery == "cnn")
        #expect(filter.programmeTvgKeys == ["cnn.us"])

        let categories = TVGuideFilterLogic.categories(
            from: ["sports": 2, "News": 5, "Kids": 1])
        #expect(categories.map(\.name) == ["Kids", "News", "sports"])
        #expect(categories.map(\.count) == [1, 5, 2])

        #expect(!TVSearchLogic.isActive(""))
        #expect(!TVSearchLogic.isActive("   "))
        #expect(TVSearchLogic.isActive(" cnn "))
        #expect(TVSearchLogic.query(" cnn ") == "cnn")
    }
}

@Suite(.serialized)
@MainActor
struct TVChannelListModelTests {

    /// Five playable channels across two categories, one
    /// unplayable, one adult, one programme — enough for
    /// paging at pageSize 2 and every filter the TV has.
    private func seed() throws -> ModelContainer {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        func channel(
            _ key: String, _ name: String, category: String = "News",
            playable: Bool = true, tvgKey: String = ""
        ) {
            context.insert(ChannelV2(
                key: key, playlistSlug: "panel", name: name,
                primaryStreamURL: playable ? "https://edge.example/\(key).m3u8" : "",
                isPlayable: playable,
                categoryKeys: ";\(category);",
                nameSearch: name.lowercased(),
                tvgKey: tvgKey))
        }
        channel("cnn", "CNN", tvgKey: "cnn.us")
        channel("bbc", "BBC News")
        channel("espn", "ESPN", category: "Sports")
        channel("sky", "Sky Sports", category: "Sports")
        channel("pbs", "PBS")
        channel("dead", "Dead Channel", playable: false)
        channel("adult", "Adult Channel", category: "Adult")
        let now = Date()
        context.insert(ProgrammeV2(
            channelId: "cnn.us", title: "Election Special",
            start: now.addingTimeInterval(-600),
            end: now.addingTimeInterval(3000)))
        try context.save()
        return container
    }

    private func filter(
        category: String? = nil, favoritesOnly: Bool = false,
        favoriteKeys: [String] = [], query: String = "",
        programmeKeys: Set<String> = []
    ) -> GuideFilterV2 {
        TVGuideFilterLogic.filter(
            slugs: ["panel"], category: category,
            favoritesOnly: favoritesOnly, favoriteKeys: favoriteKeys,
            searchQuery: query, programmeTvgKeys: programmeKeys)
    }

    @Test func scanPagesAndCountsThroughTheService() async throws {
        let model = TVChannelListModel(container: try seed(), pageSize: 2)
        #expect(!model.hasLoadedOnce)
        await model.rebuild(
            key: "all", filter: filter(), refreshEpoch: 0, loadProgressTick: 0)
        #expect(model.hasLoadedOnce)
        // Seven stored; unplayable and adult hidden.
        #expect(model.total == 7)
        #expect(model.matchingCount == 5)
        #expect(model.hasAdultChannels)
        #expect(model.hasUnplayableChannels)
        // Name order, first page only — the rest is keys.
        #expect(model.rows.map(\.name) == ["BBC News", "CNN"])
        #expect(model.hasMorePages)
        // Counts are scan byproducts; the hidden adult
        // channel contributes to no category.
        #expect(model.categories.map(\.name) == ["News", "Sports"])

        model.loadMore()
        // The page lands in a task; give it the turn it
        // needs, bounded.
        for _ in 0..<100 where model.rows.count < 4 {
            await Task.yield()
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        #expect(model.rows.map(\.name) == ["BBC News", "CNN", "ESPN", "PBS"])
        model.rowAppeared("pbs")
        for _ in 0..<100 where model.rows.count < 5 {
            await Task.yield()
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        #expect(model.rows.count == 5)
        #expect(!model.hasMorePages)
    }

    @Test func sameKeyNeverRescansAndFiltersNarrow() async throws {
        let model = TVChannelListModel(container: try seed(), pageSize: 50)
        await model.rebuild(
            key: "all", filter: filter(), refreshEpoch: 0, loadProgressTick: 0)
        let version = model.channelsVersion
        // A tab switch back: same key, even a different
        // filter object — the gate is the key's, and the
        // caller builds the key from the true inputs.
        await model.rebuild(
            key: "all", filter: filter(category: "Sports"),
            refreshEpoch: 0, loadProgressTick: 0)
        #expect(model.channelsVersion == version)
        #expect(model.matchingCount == 5)

        await model.rebuild(
            key: "sports", filter: filter(category: "Sports"),
            refreshEpoch: 0, loadProgressTick: 0)
        #expect(model.rows.map(\.name) == ["ESPN", "Sky Sports"])

        await model.rebuild(
            key: "favs",
            filter: filter(favoritesOnly: true, favoriteKeys: ["pbs", "cnn"]),
            refreshEpoch: 0, loadProgressTick: 0)
        #expect(model.rows.map(\.name) == ["CNN", "PBS"])
    }

    @Test func searchFindsChannelsAndProgrammes() async throws {
        let model = TVChannelListModel(container: try seed(), pageSize: 50)
        await model.rebuild(
            key: "q1", filter: filter(query: "sports"),
            refreshEpoch: 0, loadProgressTick: 0)
        // Name, categories and guide id together
        // (GuideSearchLogicV2, Dec 10, 2026: "'movies'
        // finds the 'USA | Movies' category even when no
        // channel name says it") — ESPN answers "sports"
        // through its category, which the name-only rule
        // this test was written against did not do.
        #expect(model.rows.map(\.name) == ["ESPN", "Sky Sports"])
        // Every word must match, so a name word still
        // narrows inside the category's matches.
        await model.rebuild(
            key: "q1b", filter: filter(query: "sky sports"),
            refreshEpoch: 0, loadProgressTick: 0)
        #expect(model.rows.map(\.name) == ["Sky Sports"])

        // A programme title nobody's channel name contains:
        // the bounded programme search supplies the tvg
        // key, the scan does the rest — the iPhone path.
        let programmeKeys = await model.programmeTvgKeys(query: "Election")
        #expect(programmeKeys == ["cnn.us"])
        await model.rebuild(
            key: "q2",
            filter: filter(query: "Election", programmeKeys: programmeKeys),
            refreshEpoch: 0, loadProgressTick: 0)
        #expect(model.rows.map(\.name) == ["CNN"])
    }
}
