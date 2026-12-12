// TVGuideLogic.swift
//
// The Apple TV Guide's pure logic — M11b of the rebuild
// (docs/REBUILD.md B.7, the M11 slice plan): every
// decision the TV time-grid, its detail strip and its
// search make that can be decided without SwiftUI,
// factored out exactly as GuideViewLogic.swift factors
// the iPhone Guide's (the body law, B.4).
//
// This file lives in the SHARED sources, not iptv-tv/,
// for one reason: the test target is an iOS target, and
// logic only the tvOS target compiles is logic no test
// can pin. Only the SwiftUI is tvOS-gated. (The
// AppearanceLoadGate precedent: platform-free on
// purpose, because the TV target uses it too — here the
// arrow points the other way.)
//
// What is NOT here, because it already exists and the TV
// reuses it rather than forking it: the filter itself
// and its scan (GuideCatalogService), the window fetch
// and its store (GuideWindowStoreV2), the window start
// (GuideWindowMath — the start of the previous hour, so
// both platforms fetch the same 12 hours), the
// programme-row display decision
// (GuideProgrammeRowDisplayV2: blocks / Loading… /
// Unknown), and the active-filter wording
// (GuideActiveFilterText). This file is only what ten
// feet changes: three visible hours instead of a drag,
// hour steps instead of a scroll offset, one focused
// channel's now/next, and the filters the TV actually
// has controls for.

import Foundation

// MARK: - Grid window math

/// The TV grid's time geometry. The FETCH is the iPhone
/// grid's — 12 hours from GuideWindowMath.windowStart,
/// one window fetch per signature — but a remote does
/// not drag, so the visible slice is a whole number of
/// hours at a whole-hour offset, stepped by header
/// buttons. Three hours: at TV width that is roughly
/// 460pt an hour after the channel column, wide enough
/// that a half-hour programme carries its full title at
/// ten feet, and few enough that "later tonight" is a
/// handful of steps, not a scroll.
enum TVGuideGridMath {
    /// Hours the window fetch holds (the iPhone grid's
    /// 12 — one fetch, both platforms, and hour steps
    /// inside it never touch the store).
    nonisolated static let fetchedHours = 12
    /// Hours on screen at once.
    nonisolated static let visibleHours = 3
    /// Where the grid opens, and where Now returns it:
    /// the window starts at the previous hour
    /// (GuideWindowMath), so offset 1 puts the current
    /// hour at the left edge — now is always inside the
    /// first visible hour, with the previous hour one
    /// step back for "what did I just miss".
    nonisolated static let defaultHourOffset = 1

    /// The furthest the visible slice can step before it
    /// would run past the fetched window.
    nonisolated static var maxHourOffset: Int { fetchedHours - visibleHours }

    /// An offset the fetched window can actually show.
    /// Every step goes through here, so the header
    /// buttons can be dumb and the grid can never render
    /// hours nobody fetched.
    nonisolated static func clampedHourOffset(_ offset: Int) -> Int {
        min(max(offset, 0), maxHourOffset)
    }

    nonisolated static func canStepEarlier(_ offset: Int) -> Bool {
        clampedHourOffset(offset) > 0
    }

    nonisolated static func canStepLater(_ offset: Int) -> Bool {
        clampedHourOffset(offset) < maxHourOffset
    }

    /// The left edge of the visible slice.
    nonisolated static func visibleStart(windowStart: Date, hourOffset: Int) -> Date {
        windowStart.addingTimeInterval(
            TimeInterval(clampedHourOffset(hourOffset)) * 3600)
    }

    /// The ruler's hour starts, left to right.
    nonisolated static func hourStarts(windowStart: Date, hourOffset: Int) -> [Date] {
        let start = visibleStart(windowStart: windowStart, hourOffset: hourOffset)
        return (0..<visibleHours).map {
            start.addingTimeInterval(TimeInterval($0) * 3600)
        }
    }

    /// Where the now line sits in the visible slice, in
    /// points from its left edge — nil when now is
    /// outside the slice (the user stepped away from it;
    /// a red line pinned to an edge would be a lie).
    nonisolated static func nowLineX(
        now: Date, visibleStart: Date, hourWidth: Double
    ) -> Double? {
        let hours = now.timeIntervalSince(visibleStart) / 3600
        guard hours >= 0, hours <= Double(visibleHours) else { return nil }
        return hours * hourWidth
    }
}

/// One programme block's place in the visible slice:
/// plain numbers the view draws, decided here so the
/// clipping rules are testable without a screen.
struct TVProgrammeBlockLayout: Equatable, Sendable {
    /// Points from the visible slice's left edge.
    var x: Double
    /// Clipped width in points (a programme that started
    /// before the slice or ends after it is cut at the
    /// edge, never drawn over the channel column).
    var width: Double
    var isCurrent: Bool
    /// The programme began before the visible slice —
    /// its real start is off screen to the left, so the
    /// block must not claim the edge is its start time.
    var startsBeforeSlice: Bool
}

extension TVGuideGridMath {
    /// Lay one programme into the visible slice, or nil
    /// when no part of it is visible. A programme ending
    /// exactly at the left edge, or starting exactly at
    /// the right, shows nothing — zero width is not a
    /// block. No minimum width is invented here: the
    /// iPhone grid floors blocks at 36pt because a finger
    /// needs a target, but TV blocks are not focus stops
    /// (the row is), so a five-minute programme is
    /// honestly five minutes wide.
    nonisolated static func block(
        programme: ProgrammeRow,
        visibleStart: Date,
        hourWidth: Double,
        now: Date
    ) -> TVProgrammeBlockLayout? {
        let sliceWidth = Double(visibleHours) * hourWidth
        let rawX = programme.start.timeIntervalSince(visibleStart) / 3600 * hourWidth
        let rawEnd = programme.end.timeIntervalSince(visibleStart) / 3600 * hourWidth
        let x = max(0, rawX)
        let end = min(sliceWidth, rawEnd)
        guard end > x else { return nil }
        return TVProgrammeBlockLayout(
            x: x,
            width: end - x,
            isCurrent: programme.start <= now && now < programme.end,
            startsBeforeSlice: rawX < 0)
    }
}

// MARK: - Now / next

/// The focused channel's now and next, from the window
/// values the row already holds (sorted by start — the
/// window fetch's order).
struct TVNowNext: Equatable, Sendable {
    var current: ProgrammeRow?
    var next: ProgrammeRow?
}

enum TVNowNextLogic {
    /// Current is the programme containing `now` (start
    /// inclusive, end exclusive — the boundary belongs
    /// to the programme starting). Next is the first
    /// programme starting at or after the current one's
    /// end, or at or after `now` in a gap. The M10 TV
    /// Guide took the first start >= now, which at an
    /// exact boundary named the current programme as its
    /// own next; and with overlapping guide data it could
    /// name a programme that ends before the current one
    /// does. Both are the same fix: next begins where
    /// current ends.
    nonisolated static func nowNext(
        programmes: [ProgrammeRow], now: Date
    ) -> TVNowNext {
        let current = programmes.first { $0.start <= now && now < $0.end }
        let floor = current?.end ?? now
        let next = programmes.first { $0.start >= floor }
        return TVNowNext(current: current, next: next)
    }
}

// MARK: - Focus / detail selection

/// Which channel the detail strip shows. The strip
/// follows the last CHANNEL row that held focus — never
/// focus itself, or moving up to the header buttons
/// would snap the strip back to the first channel (the
/// M10 Guide's rule, kept). These are the two decisions
/// around that memory.
enum TVGuideSelectionLogic {
    /// The row to show: the remembered channel while it
    /// is still in the loaded pages, else the first row
    /// (a filter change or a refresh can remove the
    /// remembered channel; the strip then shows the top
    /// of what IS there, not a ghost). Nil only when
    /// nothing is loaded.
    nonisolated static func detailRow(
        rows: [ChannelRow], detailKey: String?
    ) -> ChannelRow? {
        if let detailKey, let match = rows.first(where: { $0.key == detailKey }) {
            return match
        }
        return rows.first
    }

    /// Whether the grid should claim focus for its first
    /// row: only when nothing holds focus and a row
    /// exists. Claiming focus over a header button the
    /// user deliberately moved to — because a load landed
    /// and rows changed — is the remote being taken away.
    nonisolated static func shouldClaimInitialFocus(
        focusIsNil: Bool, rowsEmpty: Bool
    ) -> Bool {
        focusIsNil && !rowsEmpty
    }
}

// MARK: - Filters the TV has controls for

/// The TV Guide's catalog filter, in one place so Guide
/// and Search cannot drift. M11b applied only what the
/// TV had controls for — a filter with no TV control is
/// a filter the user cannot undo from the couch — so
/// country and Only-guide-data waited. M11d built those
/// controls (Settings → Profile → Guide), so both apply
/// now, with the iPhone's exact semantics: the stored
/// country default mapped by GuideSettingsCountryV2
/// ("" all, "xx" unknown, else the code), only-guide-
/// data as the service's clause. Search takes the same
/// filter, as the iPhone's in-Guide search does — a
/// channel the Guide hides does not reappear because it
/// was typed. Unplayable channels stay hidden
/// unconditionally, the one deliberate difference from
/// iPhone: the Hide-unplayable switch is a TITLES switch
/// on TV, because a channel row Select cannot play is a
/// dead focus stop, and the Guide screen says so.
enum TVGuideFilterLogic {
    nonisolated static func filter(
        slugs: [String],
        category: String? = nil,
        favoritesOnly: Bool = false,
        favoriteKeys: [String] = [],
        adultVisible: Bool = false,
        defaultCountry: String = "",
        onlyGuideData: Bool = false,
        searchQuery: String = "",
        programmeTvgKeys: Set<String> = [],
        hiddenCategories: [String: Set<String>] = [:],
        recentlyViewedOnly: Bool = false,
        recentlyViewedKeys: [String] = [],
        kidsRestriction: KidsRestrictionV2 = KidsRestrictionV2.current()
    ) -> GuideFilterV2 {
        var filter = GuideFilterV2(
            slugs: slugs,
            country: GuideSettingsCountryV2.filterValue(
                forDefaultCountry: defaultCountry),
            category: category,
            favoritesOnly: favoritesOnly,
            favoriteKeys: favoriteKeys,
            onlyGuideData: onlyGuideData,
            hideUnplayable: true,
            adultVisible: adultVisible,
            searchQuery: searchQuery.trimmingCharacters(in: .whitespaces),
            programmeTvgKeys: programmeTvgKeys,
            hiddenCategories: hiddenCategories,
            recentlyViewedOnly: recentlyViewedOnly,
            recentlyViewedKeys: recentlyViewedKeys)
        filter.kidsRestriction = kidsRestriction
        return filter
    }

    /// The category menu's entries from a scan's
    /// byproduct counts: name order, counts attached —
    /// the iPhone drawer's ordering, so the two platforms
    /// list the same categories the same way.
    nonisolated static func categories(
        from counts: [String: Int]
    ) -> [(name: String, count: Int)] {
        counts.keys
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
            .map { (name: $0, count: counts[$0] ?? 0) }
    }
}

// MARK: - Search

/// The Search tab's one decision: a query is active when
/// it has non-whitespace in it. Inactive means no scan at
/// all — the tab shows its prompt, and a 100k-channel
/// store is never scanned to fill a screen nobody typed
/// into yet.
enum TVSearchLogic {
    nonisolated static func query(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespaces)
    }

    nonisolated static func isActive(_ text: String) -> Bool {
        !query(text).isEmpty
    }
}
