// GuideViewLogicTests.swift
//
// Milestone 4 of the rebuild (docs/REBUILD.md B.7): the
// Guide's pure logic, pinned without a view — the
// appearance gate's run/skip rule, the two filter
// signatures (the grid-reset signature must NOT move per
// keystroke, A.3), the Settings-country mapping, the
// empty-state decision's five conditions (each one
// individually vetoing the load form), the programme
// row's display decision, the active-filter wording, the
// profile-selection seam, and the window store's fetch
// discipline (a signature moves the fetch count by
// exactly one; an unchanged signature never refetches).

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

@Suite(.serialized)
struct GuideViewLogicTests {

    // MARK: - Appearance gate

    @Test func gateRunsFirstAppearanceAndSkipsRepeats() {
        var gate = AppearanceGateV2()
        #expect(gate.shouldLoad(forKey: "v1"))
        gate.markLoaded("v1")
        #expect(!gate.shouldLoad(forKey: "v1"))
        // A data-version change is a new key: it loads once.
        #expect(gate.shouldLoad(forKey: "v2"))
        gate.markLoaded("v2")
        #expect(!gate.shouldLoad(forKey: "v2"))
        // Reset forgets: the next appearance loads again.
        gate.reset()
        #expect(gate.shouldLoad(forKey: "v2"))
    }

    // MARK: - Filter signatures

    @Test func gridResetSignatureIgnoresSearchText() {
        // The A.3 rule: per-keystroke inputs are excluded
        // from any signature that writes state. Two builds
        // differing ONLY in search text must produce the
        // same grid-reset signature (no scroll reset per
        // keystroke) but different full signatures (the
        // derived rebuild does key on the text).
        let a = GuideFilterSignatureV2.build(
            country: "us", category: "News", searchText: "alp",
            favoritesOnly: false, onlyGuideData: false,
            adultVisible: false, hideUnplayable: true)
        let b = GuideFilterSignatureV2.build(
            country: "us", category: "News", searchText: "alpha",
            favoritesOnly: false, onlyGuideData: false,
            adultVisible: false, hideUnplayable: true)
        #expect(a != b)
        let resetA = GuideFilterSignatureV2.gridReset(
            country: "us", category: "News",
            favoritesOnly: false, onlyGuideData: false,
            adultVisible: false, hideUnplayable: true)
        let resetB = GuideFilterSignatureV2.gridReset(
            country: "us", category: "News",
            favoritesOnly: false, onlyGuideData: false,
            adultVisible: false, hideUnplayable: true)
        #expect(resetA == resetB)
    }

    @Test func signaturesMoveWithEveryDiscreteFilter() {
        let base = GuideFilterSignatureV2.gridReset(
            country: nil, category: nil, favoritesOnly: false,
            onlyGuideData: false, adultVisible: false, hideUnplayable: true)
        #expect(GuideFilterSignatureV2.gridReset(
            country: "us", category: nil, favoritesOnly: false,
            onlyGuideData: false, adultVisible: false,
            hideUnplayable: true) != base)
        #expect(GuideFilterSignatureV2.gridReset(
            country: nil, category: "News", favoritesOnly: false,
            onlyGuideData: false, adultVisible: false,
            hideUnplayable: true) != base)
        #expect(GuideFilterSignatureV2.gridReset(
            country: nil, category: nil, favoritesOnly: true,
            onlyGuideData: false, adultVisible: false,
            hideUnplayable: true) != base)
        #expect(GuideFilterSignatureV2.gridReset(
            country: nil, category: nil, favoritesOnly: false,
            onlyGuideData: true, adultVisible: false,
            hideUnplayable: true) != base)
        #expect(GuideFilterSignatureV2.gridReset(
            country: nil, category: nil, favoritesOnly: false,
            onlyGuideData: false, adultVisible: true,
            hideUnplayable: true) != base)
        #expect(GuideFilterSignatureV2.gridReset(
            country: nil, category: nil, favoritesOnly: false,
            onlyGuideData: false, adultVisible: false,
            hideUnplayable: false) != base)
    }

    // MARK: - Settings country

    @Test func settingsCountryMapping() {
        #expect(GuideSettingsCountryV2.filterValue(forDefaultCountry: "") == nil)
        #expect(GuideSettingsCountryV2.filterValue(forDefaultCountry: "xx") == "")
        #expect(GuideSettingsCountryV2.filterValue(forDefaultCountry: "us") == "us")
    }

    // MARK: - Empty state

    @Test func emptyStateLoadFormNeedsEveryCondition() {
        // All conditions met → the load form.
        #expect(GuideEmptyStateV2.kind(
            matchingCount: 0, onlyGuideData: true, epgNeverLoaded: true,
            guideDataBlockedCount: 3, loadInFlight: false) == .loadGuideData)
        // Each condition, removed one at a time, vetoes it.
        #expect(GuideEmptyStateV2.kind(
            matchingCount: 1, onlyGuideData: true, epgNeverLoaded: true,
            guideDataBlockedCount: 3, loadInFlight: false) == .plain)
        #expect(GuideEmptyStateV2.kind(
            matchingCount: 0, onlyGuideData: false, epgNeverLoaded: true,
            guideDataBlockedCount: 3, loadInFlight: false) == .plain)
        #expect(GuideEmptyStateV2.kind(
            matchingCount: 0, onlyGuideData: true, epgNeverLoaded: false,
            guideDataBlockedCount: 3, loadInFlight: false) == .plain)
        #expect(GuideEmptyStateV2.kind(
            matchingCount: 0, onlyGuideData: true, epgNeverLoaded: true,
            guideDataBlockedCount: 0, loadInFlight: false) == .plain)
        #expect(GuideEmptyStateV2.kind(
            matchingCount: 0, onlyGuideData: true, epgNeverLoaded: true,
            guideDataBlockedCount: 3, loadInFlight: true) == .plain)
    }

    // MARK: - Programme row display

    @Test func rowDisplayDecision() {
        #expect(GuideProgrammeRowDisplayV2.decide(
            programmesEmpty: false, isEpgLoading: false) == .blocks)
        #expect(GuideProgrammeRowDisplayV2.decide(
            programmesEmpty: false, isEpgLoading: true) == .blocks)
        #expect(GuideProgrammeRowDisplayV2.decide(
            programmesEmpty: true, isEpgLoading: true) == .loading)
        #expect(GuideProgrammeRowDisplayV2.decide(
            programmesEmpty: true, isEpgLoading: false) == .unknown)
        #expect(GuideProgrammeRowDisplayV2.loading.emptyLabel == "Loading…")
        #expect(GuideProgrammeRowDisplayV2.unknown.emptyLabel == "Unknown")
    }

    // MARK: - Active-filter wording

    @Test func activeFilterTextNamesOnlyRealFilters() {
        #expect(GuideActiveFilterText.descriptions(
            searchText: "", country: nil, category: nil,
            favoritesOnly: false, onlyGuideData: false,
            adultVisible: false, hasAdultChannels: false,
            hideUnplayable: true, hasUnplayableChannels: false).isEmpty)

        let parts = GuideActiveFilterText.descriptions(
            searchText: " news ", country: "us", category: "News",
            favoritesOnly: true, onlyGuideData: true,
            adultVisible: false, hasAdultChannels: true,
            hideUnplayable: true, hasUnplayableChannels: true)
        #expect(parts == [
            "search “news”", "country US", "category News",
            "Favorites only", "Only guide data",
            "adult channels hidden",
            "channels with no playable source hidden",
        ])

        // The two conditional toggles stay unnamed when
        // they hide nothing that's loaded.
        let unnamed = GuideActiveFilterText.descriptions(
            searchText: "", country: nil, category: nil,
            favoritesOnly: false, onlyGuideData: false,
            adultVisible: false, hasAdultChannels: false,
            hideUnplayable: true, hasUnplayableChannels: false)
        #expect(unnamed.isEmpty)
        // Unknown-country wording for the no-country code.
        #expect(GuideActiveFilterText.descriptions(
            searchText: "", country: "", category: nil,
            favoritesOnly: false, onlyGuideData: false,
            adultVisible: true, hasAdultChannels: false,
            hideUnplayable: false, hasUnplayableChannels: false)
            == ["country Unknown"])
    }

    // MARK: - Profile selection

    private func profile(id: String, created: TimeInterval,
                           settings: ProfileSettings) throws -> ViewingProfileV2 {
        let data = try JSONEncoder().encode(settings)
        return ViewingProfileV2(
            id: id, name: id,
            createdAt: Date(timeIntervalSince1970: created),
            settingsJSON: String(data: data, encoding: .utf8) ?? "")
    }

    @Test func activeProfilePrefersStoredIdElseOldest() throws {
        let older = try profile(id: "a", created: 100, settings: ProfileSettings())
        let newer = try profile(id: "b", created: 200, settings: ProfileSettings())
        #expect(GuideProfileSelection.activeProfile(
            profiles: [newer, older], activeId: "b")?.id == "b")
        #expect(GuideProfileSelection.activeProfile(
            profiles: [newer, older], activeId: "missing")?.id == "a")
        #expect(GuideProfileSelection.activeProfile(
            profiles: [newer, older], activeId: nil)?.id == "a")
        #expect(GuideProfileSelection.activeProfile(
            profiles: [], activeId: nil) == nil)
    }

    @Test func playlistEnablementFallsBackThenMapWins() throws {
        let playlist = PlaylistV2(
            slug: "p1", name: "P1", url: "https://example.com/x.m3u",
            kind: .live, isEnabled: false)
        // No profile: the playlist's own switch.
        #expect(!GuideProfileSelection.isPlaylistEnabled(playlist, profile: nil))
        // Profile without an entry: still the fallback.
        let silent = try profile(id: "a", created: 100, settings: ProfileSettings())
        #expect(!GuideProfileSelection.isPlaylistEnabled(playlist, profile: silent))
        // Profile with an entry: the map wins.
        var settings = ProfileSettings()
        settings.sourceEnabled["p1"] = true
        let mapped = try profile(id: "b", created: 200, settings: settings)
        #expect(GuideProfileSelection.isPlaylistEnabled(playlist, profile: mapped))
        // An undecodable settings blob reads as defaults.
        let corrupt = ViewingProfileV2(id: "c", name: "c", settingsJSON: "{nope")
        #expect(!GuideProfileSelection.isPlaylistEnabled(playlist, profile: corrupt))
    }

    // MARK: - Window store fetch discipline

    @Test @MainActor func windowStoreFetchesOncePerSignature() async throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        context.insert(ProgrammeV2(
            channelId: "alpha.us", title: "Second Show",
            start: start.addingTimeInterval(3600),
            end: start.addingTimeInterval(7200)))
        context.insert(ProgrammeV2(
            channelId: "alpha.us", title: "First Show",
            start: start, end: start.addingTimeInterval(3600)))
        context.insert(ProgrammeV2(
            channelId: "alpha.us", title: "Outside",
            start: start.addingTimeInterval(20 * 3600),
            end: start.addingTimeInterval(21 * 3600)))
        context.insert(ProgrammeV2(
            channelId: "beta", title: "Other Channel",
            start: start, end: start.addingTimeInterval(3600)))
        try context.save()

        let service = GuideCatalogService(container: container)
        let store = GuideWindowStoreV2()
        let signature = GuideWindowSignatureV2(
            channelIds: ["alpha.us"], windowStart: start, hoursShown: 12,
            epgLoadingSlugs: [], channelsVersion: 1)

        await store.loadIfNeeded(signature, service: service)
        #expect(store.fetchCount == 1)
        // In-window programmes only, sorted by start; the
        // other channel's rows are not this row's business.
        #expect(store.programmes(for: "alpha.us").map(\.title)
            == ["First Show", "Second Show"])
        #expect(store.programmes(for: "beta").isEmpty)
        #expect(store.programmes(for: "never-loaded").isEmpty)

        // Same signature: rendering any number of rows
        // must not refetch.
        await store.loadIfNeeded(signature, service: service)
        #expect(store.fetchCount == 1)

        // A moved signature fetches exactly once more.
        var moved = signature
        moved.channelsVersion = 2
        await store.loadIfNeeded(moved, service: service)
        #expect(store.fetchCount == 2)
        #expect(store.loadedSignature == moved)
    }

    @Test func windowStartIsPreviousHourStartMinusOne() {
        // 2023-11-14 22:13:20 UTC — the hour start is
        // 22:00, so the window starts at 21:00 local-hour
        // arithmetic (Calendar.current, as the grid uses).
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let start = GuideWindowMath.windowStart(for: now)
        let hourStart = Calendar.current.dateInterval(of: .hour, for: now)?.start
        #expect(hourStart != nil)
        #expect(start == Calendar.current.date(
            byAdding: .hour, value: -1, to: hourStart ?? now))
        #expect(start <= now)
    }

    // MARK: Now line geometry (Dec 10, 2026)

    /// Eric's screenshot, as numbers: window 6 PM, now
    /// 7:42 PM, 180pt hours, the grid resting one hour in
    /// (7 PM at the programme area's left edge), a 300pt
    /// iPad channel column. The line belongs 126pt into
    /// the programme area - through the 7:30 show, not
    /// near 11:30 PM. (The drawing bug itself was layout:
    /// a centred 2pt overlay stack added half the screen.
    /// No unit test renders SwiftUI here, so this pins the
    /// number the view must draw, and the view's
    /// topLeading note carries the rest.)
    @Test func nowLineSitsAtNowInRowCoordinates() {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let now = start.addingTimeInterval((1 * 3600) + (42 * 60))
        let x = GuideWindowMath.nowLineXInRow(
            now: now, windowStart: start, hourWidth: 180,
            channelColumnWidth: 300, dividerWidth: 1,
            scrollOffset: 180)
        #expect(abs(x - (301 + 126)) < 0.001)
        // Phone column, no scroll: 196 + 1 + 306.
        let phone = GuideWindowMath.nowLineXInRow(
            now: now, windowStart: start, hourWidth: 180,
            channelColumnWidth: 196, dividerWidth: 1,
            scrollOffset: 0)
        #expect(abs(phone - 503) < 0.001)
    }

    /// One geometry: a programme starting exactly now, the
    /// ruler's hour starts and the line all read the same
    /// x(), so at any scroll offset the line is on that
    /// programme's left edge - earlier and later alike.
    @Test func lineRulerAndBlocksShareOneGeometry() {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let now = start.addingTimeInterval(2.5 * 3600)
        for offset in [0.0, 180, 540, 1_200] {
            let line = GuideWindowMath.nowLineXInRow(
                now: now, windowStart: start, hourWidth: 180,
                channelColumnWidth: 300, dividerWidth: 1,
                scrollOffset: offset)
            let blockEdge = 301
                + GuideWindowMath.x(for: now, windowStart: start, hourWidth: 180)
                - offset
            #expect(abs(line - blockEdge) < 0.001)
        }
        // Ruler hour h starts at h hour-widths, exactly.
        for hour in 0..<12 {
            let date = start.addingTimeInterval(Double(hour) * 3600)
            #expect(GuideWindowMath.x(
                for: date, windowStart: start, hourWidth: 180)
                == Double(hour) * 180)
        }
    }

    @Test func nowButtonPutsNowOneHourInAndClamps() {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let now = start.addingTimeInterval((1 * 3600) + (42 * 60))
        let offset = GuideWindowMath.scrollOffsetForNow(
            now: now, windowStart: start, hourWidth: 180,
            maxOffset: 1_500)
        #expect(abs(offset - 126) < 0.001)
        // The line is then one hour into the programme area.
        let line = GuideWindowMath.nowLineXInRow(
            now: now, windowStart: start, hourWidth: 180,
            channelColumnWidth: 300, dividerWidth: 1,
            scrollOffset: offset)
        #expect(abs(line - (301 + 180)) < 0.001)
        // A grid wider than its window cannot scroll at all.
        #expect(GuideWindowMath.scrollOffsetForNow(
            now: now, windowStart: start, hourWidth: 180,
            maxOffset: 0) == 0)
    }

    /// Elapsed time, not wall-clock labels: two instants
    /// two real hours apart are two hour-widths apart even
    /// across a DST fall-back, where the wall clock repeats
    /// an hour. (Instants are absolute; this is the cheap
    /// half of DST. The ruler's labels are Calendar's.)
    @Test func dstRepeatedHourKeepsItsRealWidth() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York") ?? .current
        // 2026 fall-back: Nov 1, 2 AM EDT becomes 1 AM EST.
        let start = calendar.date(from: DateComponents(
            year: 2026, month: 11, day: 1, hour: 0)) ?? Date()
        let threeRealHoursLater = start.addingTimeInterval(3 * 3600)
        #expect(GuideWindowMath.x(
            for: threeRealHoursLater, windowStart: start,
            hourWidth: 180) == 540)
        // And the wall clock really did repeat: 3 real hours
        // after midnight is 2 AM, not 3.
        #expect(calendar.component(.hour, from: threeRealHoursLater) == 2)
    }

    @Test func dragLeftTravelsIntoLaterHours() {
        #expect(GuideWindowMath.offsetDelta(forDragTranslation: -100) == 100)
        #expect(GuideWindowMath.offsetDelta(forDragTranslation: 100) == -100)
    }
}
