// GuideCatalog.swift
//
// Paged, predicate-based fetching for the Guide — the data layer
// behind GuideView. The view builds a GuideFilter from its
// toggles, chips and search text; EVERYTHING predicate-shaped
// lives here, so the view stays thin and the filter semantics
// live in exactly one place (and one test file:
// GuideCatalogTests).
//
// Why: the Guide used to load every stored channel through
// @Query and filter in memory (see CatalogProjection.swift).
// Now the visible list is fetched in pages (pageSize rows,
// sorted by name as the old @Query was), counts come from a
// light projection fetch (only the properties the counts need),
// and totals from fetchCount. First open touches one page of
// full rows, not the whole store.

import Foundation
import SwiftData

/// The Guide's active filters as plain values.
struct GuideFilter {
    /// Playlist slugs switched on for the active profile.
    var slugs: [String] = []
    var country: String? = nil
    var category: String? = nil
    var favoritesOnly: Bool = false
    var favoriteKeys: [String] = []
    var onlyGuideData: Bool = false
    var hideUnplayable: Bool = true
    var adultVisible: Bool = false
    /// Search text, trimmed. Case-insensitive via nameSearch.
    var searchQuery: String = ""
    /// Normalised tvg keys whose programme titles matched the
    /// search (from GuideView's bounded programme fetch).
    var programmeTvgKeys: Set<String> = []
}

enum GuideCatalog {

    static let pageSize = 300

    /// The full-filter predicate. Each condition is the exact
    /// equivalent of the old in-memory test in rebuildDerived:
    ///   country    — channel.country == selected
    ///   category   — categories contains selected (EXACT, via
    ///                the padded categoryKeys string)
    ///   favourites — key in the favourite keys
    ///   guide data — hasGuideData
    ///   playable   — the stored isPlayable projection
    ///   adult      — hidden unless visible: categories does
    ///                NOT contain exactly "Adult"
    ///   search     — name contains (via nameSearch) OR the
    ///                channel's tvgKey is in the programme set
    static func predicate(for filter: GuideFilter) -> Predicate<GuideChannel> {
        // ONE #Predicate, deliberately kept cheap to type-check.
        // History: the first version timed out the compiler in
        // the macro expansion; the staged fix (combining
        // Predicate values with &&) does not compile at all —
        // "Cannot convert value of type 'Predicate<GuideChannel>'
        // to expected argument type 'Bool'" (Eric's build,
        // 2026-12-08): && does not combine Predicate values in
        // this toolchain. So: a single predicate whose cost is
        // cut by simplifying the CONSTRUCTS inside it —
        //   * every captured value is precomputed OUTSIDE the
        //     macro into a plain local constant (arrays, never
        //     Sets; the padded needle; the lowercased search
        //     needle; optionals flattened to a flag + a value);
        //   * inside, only equality and String/Array contains
        //     against stored, non-optional fields, flat and
        //     explicitly parenthesised — no interpolation, no
        //     ternaries, no function calls beyond contains;
        //   * the flag pattern: an inactive filter's clause is
        //     trivially true, so one predicate covers every
        //     combination, exactly as the original did.
        // Semantics are unchanged; GuideCatalogTests still
        // compare every combination against the old in-memory
        // filter and are the check on that.
        let slugs = filter.slugs
        let hasCountry = filter.country != nil
        let countryValue = filter.country ?? ""
        let hasCategory = filter.category != nil
        let categoryNeedle = CatalogProjection.needle(filter.category ?? "")
        let favoritesOnly = filter.favoritesOnly
        let favoriteKeys = filter.favoriteKeys
        let onlyGuideData = filter.onlyGuideData
        let hideUnplayable = filter.hideUnplayable
        let adultVisible = filter.adultVisible
        let adultNeedle = CatalogProjection.needle("Adult")
        let hasSearch = !filter.searchQuery.isEmpty
        let searchNeedle = filter.searchQuery.lowercased()
        let programmeKeys = Array(filter.programmeTvgKeys)
        return #Predicate<GuideChannel> { channel in
            (slugs.contains(channel.playlistSlug))
                && (!hasCountry || channel.country == countryValue)
                && (!hasCategory || channel.categoryKeys.contains(categoryNeedle))
                && (!favoritesOnly || favoriteKeys.contains(channel.key))
                && (!onlyGuideData || channel.hasGuideData)
                && (!hideUnplayable || channel.isPlayable)
                && (adultVisible || !channel.categoryKeys.contains(adultNeedle))
                && (!hasSearch || channel.nameSearch.contains(searchNeedle) || programmeKeys.contains(channel.tvgKey))
        }
    }

    /// Base predicate for counts: live channels of the enabled
    /// playlists, before every filter (the old counts were taken
    /// over exactly this set, with the adult rule applied while
    /// counting).
    static func basePredicate(slugs: [String]) -> Predicate<GuideChannel> {
        let slugs = slugs
        return #Predicate<GuideChannel> { channel in
            slugs.contains(channel.playlistSlug)
        }
    }

    /// One page of the visible list, sorted by name (the old
    /// @Query sort), starting at `offset`.
    @MainActor
    static func fetchPage(
        _ filter: GuideFilter, offset: Int, limit: Int = pageSize,
        in context: ModelContext
    ) -> [GuideChannel] {
        var descriptor = FetchDescriptor<GuideChannel>(
            predicate: predicate(for: filter),
            sortBy: [SortDescriptor(\.name)]
        )
        descriptor.fetchLimit = limit
        descriptor.fetchOffset = offset
        return (try? context.fetch(descriptor)) ?? []
    }

    /// Every row matching the filter, fetched in pages — for
    /// one-shot consumers (the guide.m3u export) that genuinely
    /// need the whole filtered set, without one giant fetch.
    @MainActor
    static func fetchAll(_ filter: GuideFilter, in context: ModelContext) -> [GuideChannel] {
        var all: [GuideChannel] = []
        var offset = 0
        while true {
            let page = fetchPage(filter, offset: offset, limit: 1000, in: context)
            all.append(contentsOf: page)
            if page.count < 1000 { break }
            offset += page.count
        }
        return all
    }

    /// How many rows match the full filter (fetchCount — the
    /// rows themselves are never materialised).
    @MainActor
    static func count(_ filter: GuideFilter, in context: ModelContext) -> Int {
        let descriptor = FetchDescriptor<GuideChannel>(predicate: predicate(for: filter))
        return (try? context.fetchCount(descriptor)) ?? 0
    }

    /// How many channels the enabled playlists hold in total.
    @MainActor
    static func totalCount(slugs: [String], in context: ModelContext) -> Int {
        let descriptor = FetchDescriptor<GuideChannel>(predicate: basePredicate(slugs: slugs))
        return (try? context.fetchCount(descriptor)) ?? 0
    }

    /// Light rows for the country/category counts: only the
    /// properties the counts pass reads are fetched
    /// (propertiesToFetch), so the pass walks lightweight faults,
    /// not full channel objects. Still one row per live channel —
    /// SwiftData has no GROUP BY — but each row is a fraction of
    /// the full object's cost, and this is the ONLY remaining
    /// whole-set pass in the Guide.
    @MainActor
    static func lightRows(slugs: [String], in context: ModelContext) -> [GuideChannel] {
        var descriptor = FetchDescriptor<GuideChannel>(predicate: basePredicate(slugs: slugs))
        descriptor.propertiesToFetch = [\.country, \.categoryKeys, \.isPlayable]
        return (try? context.fetch(descriptor)) ?? []
    }

    /// A single channel by key (the mini-player reopen lookup —
    /// it used to search the whole @Query array).
    @MainActor
    static func channel(key: String, in context: ModelContext) -> GuideChannel? {
        var descriptor = FetchDescriptor<GuideChannel>(
            predicate: #Predicate { $0.key == key }
        )
        descriptor.fetchLimit = 1
        return (try? context.fetch(descriptor))?.first
    }
}
