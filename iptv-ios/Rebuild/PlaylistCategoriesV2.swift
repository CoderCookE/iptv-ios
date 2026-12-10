// PlaylistCategoriesV2.swift
//
// Show and hide one playlist's categories (Eric, Dec 10,
// 2026: "in a specific playlist can we have the ability
// show and hide specific categories in the settings?").
//
// The choice: PER PROFILE, because enablement already
// is - a kids profile hiding different categories than
// the default is the obvious use, adult categories
// included with no special case. The hidden set lives
// in ProfileSettings (hidden only, never shown, so a
// panel with hundreds of categories syncs a short list
// through the profiles payload ICloudSettingsSync
// already carries), keyed by playlist slug, values
// prefixed live| / vod| because a both playlist can
// carry the same group name on both sides and hiding
// one must not hide the other. Identity is the name
// within the playlist: a category that disappears on
// refresh leaves a harmless orphan entry, and comes
// back hidden if it reappears.
//
// Semantics, decided here and pinned by tests:
//   - Guide, On Demand grid/rails and both searches
//     exclude hidden categories. The filters carry the
//     hidden set, so every cache signature moves with
//     it and first paint never repaints stale rows.
//   - A favourite channel still shows. Starring a
//     channel is a more specific instruction than
//     hiding its category, and a favourites list that
//     silently loses entries is a bug report waiting
//     to happen. Recently watched / Continue Watching
//     likewise read their own rows live and are not
//     category-filtered.
//   - A film merged from several sources shows while
//     ANY enabled source does not hide its group:
//     hiding Riverman's Action must not hide the same
//     film from Archive. The group is the film's
//     stored group (merged films carry one), which is
//     the honest limit of the stored data.
//   - A channel in several categories hides when any
//     of them is hidden (panels put a channel in one
//     group; the padded keys can carry more).
//
// Counts: an actor, background, honest loading in the
// views. Live is one indexed-by-slug light pass (26k
// channels is nothing). VOD walks the playlist's
// source rows in pages and resolves groups by key
// chunks - at 1.17M titles the first open takes a
// while in a Debug build, so results cache in the
// actor by slug + load stamp and the screen says it
// is counting instead of hanging (the v1 29.8s
// Settings lesson). Maintained-at-ingest category
// rows are the faster future shape; this does not
// pretend to be it.

import Foundation
import SwiftData

/// Which side of a playlist a category is on.
nonisolated enum PlaylistCategoryKindV2: String, Equatable, Sendable {
    case live
    case vod
    var label: String { self == .live ? "Live TV" : "On Demand" }
}

/// One category as Settings lists it.
nonisolated struct PlaylistCategoryV2: Equatable, Sendable, Identifiable {
    var kind: PlaylistCategoryKindV2
    var name: String
    var count: Int
    var id: String { "\(kind.rawValue)|\(name)" }
}

/// The hidden set's pure rules over ProfileSettings'
/// stored shape: slug -> sorted "live|Name" / "vod|Name".
nonisolated enum HiddenCategoriesV2 {

    static func key(_ kind: PlaylistCategoryKindV2, _ name: String) -> String {
        "\(kind.rawValue)|\(name)"
    }

    static func isHidden(
        _ stored: [String: [String]], slug: String,
        kind: PlaylistCategoryKindV2, name: String
    ) -> Bool {
        stored[slug]?.contains(key(kind, name)) ?? false
    }

    /// Flip one category, returning the new stored
    /// shape: hidden only, sorted, empty slugs dropped
    /// so the synced payload stays compact.
    static func setting(
        _ stored: [String: [String]], slug: String,
        kind: PlaylistCategoryKindV2, name: String, hidden: Bool
    ) -> [String: [String]] {
        var out = stored
        var set = Set(out[slug] ?? [])
        if hidden { set.insert(key(kind, name)) } else { set.remove(key(kind, name)) }
        out[slug] = set.isEmpty ? nil : set.sorted()
        return out
    }

    /// Show or hide a whole list at once (the screen's
    /// Show all / Hide all, over what is listed).
    static func settingAll(
        _ stored: [String: [String]], slug: String,
        categories: [PlaylistCategoryV2], hidden: Bool
    ) -> [String: [String]] {
        var out = stored
        for category in categories {
            out = setting(out, slug: slug, kind: category.kind,
                          name: category.name, hidden: hidden)
        }
        return out
    }

    /// One side's hidden names by slug, as the catalog
    /// filters carry them.
    static func names(
        _ stored: [String: [String]], kind: PlaylistCategoryKindV2
    ) -> [String: Set<String>] {
        let prefix = kind.rawValue + "|"
        var out: [String: Set<String>] = [:]
        for (slug, keys) in stored {
            let names = keys.filter { $0.hasPrefix(prefix) }
                .map { String($0.dropFirst(prefix.count)) }
            if !names.isEmpty { out[slug] = Set(names) }
        }
        return out
    }

    /// Stable signature fragment for cache keys.
    static func signature(_ names: [String: Set<String>]) -> String {
        names.keys.sorted().map { slug in
            slug + ":" + (names[slug] ?? []).sorted().joined(separator: ";")
        }.joined(separator: ",")
    }
}

/// Category counts for one playlist, in an actor.
actor PlaylistCategoryServiceV2 {
    private let container: ModelContainer
    let probe = ExecutorProbe()
    private var cache: [String: [PlaylistCategoryV2]] = [:]

    init(container: ModelContainer) {
        self.container = container
    }

    /// Live and/or VOD categories with counts, name
    /// order inside each side. `stamp` is the playlist's
    /// load stamp: a refresh is a different cache key.
    func categories(
        slug: String, includeLive: Bool, includeVod: Bool, stamp: Double
    ) async -> [PlaylistCategoryV2] {
        probe.record()
        let cacheKey = "\(slug)|\(includeLive)|\(includeVod)|\(stamp)"
        if let hit = cache[cacheKey] { return hit }
        var out: [PlaylistCategoryV2] = []
        if includeLive { out += await liveCategories(slug: slug) }
        if includeVod, !Task.isCancelled { out += await vodCategories(slug: slug) }
        if !Task.isCancelled { cache[cacheKey] = out }
        return out
    }

    private func liveCategories(slug: String) async -> [PlaylistCategoryV2] {
        let context = ModelContext(container)
        let wanted = slug
        var descriptor = FetchDescriptor<ChannelV2>(
            predicate: #Predicate { $0.playlistSlug == wanted })
        descriptor.propertiesToFetch = [\.categoryKeys]
        var counts: [String: Int] = [:]
        // One light fetch, never unsorted offset pages:
        // the Guide scan's Dec 10 lesson (a shifting scan
        // order between pages silently misses rows, and a
        // categories list that disagrees with itself by
        // load state is how this was found). Tens of
        // thousands of strings is nothing; the VOD walk
        // below is the million-row one and dedupes by key.
        let all: [String] = autoreleasepool {
            probe.record()
            return ((try? context.fetch(descriptor)) ?? []).map(\.categoryKeys)
        }
        for keys in all {
            for name in keys.split(separator: ";") {
                counts[String(name), default: 0] += 1
            }
        }
        return Self.sorted(counts, kind: .live)
    }

    private func vodCategories(slug: String) async -> [PlaylistCategoryV2] {
        let context = ModelContext(container)
        let wanted = slug
        var descriptor = FetchDescriptor<FilmSourceV2>(
            predicate: #Predicate { $0.sourceSlug == wanted })
        descriptor.propertiesToFetch = [\.filmKey]
        var counts: [String: Int] = [:]
        var seen = Set<String>()
        var offset = 0
        while !Task.isCancelled {
            descriptor.fetchOffset = offset
            descriptor.fetchLimit = 50000
            let keys: [String] = autoreleasepool {
                probe.record()
                return ((try? context.fetch(descriptor)) ?? []).map(\.filmKey)
            }
            if keys.isEmpty { break }
            // Distinct films only: two files from one
            // panel are one title in one category.
            let fresh = keys.filter { seen.insert($0).inserted }
            var index = 0
            while index < fresh.count {
                let chunk = Set(fresh[index..<min(index + 5000, fresh.count)])
                var filmDescriptor = FetchDescriptor<FilmV2>(
                    predicate: #Predicate { chunk.contains($0.key) })
                filmDescriptor.propertiesToFetch = [\.group]
                let groups: [String] = autoreleasepool {
                    ((try? context.fetch(filmDescriptor)) ?? []).map(\.group)
                }
                for group in groups where !group.isEmpty {
                    counts[group, default: 0] += 1
                }
                index += chunk.count
            }
            offset += keys.count
            if keys.count < 50000 { break }
            await Task.yield()
        }
        return Self.sorted(counts, kind: .vod)
    }

    private nonisolated static func sorted(
        _ counts: [String: Int], kind: PlaylistCategoryKindV2
    ) -> [PlaylistCategoryV2] {
        counts.keys
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
            .map { PlaylistCategoryV2(kind: kind, name: $0, count: counts[$0] ?? 0) }
    }
}
