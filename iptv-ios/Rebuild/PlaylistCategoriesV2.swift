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
// Counts, and why they were slow (Eric, Dec 10, 2026,
// "why do the categories take so long to load in the
// settlings?"): the VOD side walks the playlist's
// source rows in 50,000-row pages, dedupes a million
// keys in a set, then resolves groups in 5,000-key
// chunks - hundreds of store fetches over 1.17M rows,
// in a Debug build - and the result cached only in the
// actor's memory, while the screen built a FRESH actor
// on every open. The cache therefore never survived a
// single reopen, let alone a relaunch: every open paid
// the whole scan, live categories hostage behind it
// because both sides returned together.
//
// Now the counts are stored bookkeeping
// (CategoryCountsStoreV2, a file beside the ingest
// checkpoints, no schema change to Eric's store),
// keyed by slug and validated by the playlist's load
// stamp: a finished load recounts in the background
// (GuideLoadRunner, after the stamp), an existing store
// backfills once with the live side on screen first,
// and every open after that is a file read. Clear
// catalog nils the stamp, a refresh moves it, removing
// the playlist orphans a small file the next load of
// that slug overwrites - a stale stamp never renders.
//
// Why not incrementally at chunk commit, the obvious
// ask: the counted thing is the FILM's stored group,
// and films merge across playlists and chunks, dedupe
// re-groups them, finish() deletes stale sources, and
// favorites-first applies entries the general chunks
// apply again. An incremental counter would need to
// be right in every one of those paths, in Debug, at
// a million rows, and its failure mode is counts that
// quietly disagree with the catalog forever. A
// boundary recount is the scan's own definition, so
// it cannot drift from it; the screen's Recount is the
// repair for the one real gap (dedupe landing after
// the post-load recount can move a few films between
// groups). The Guide sidebar does not read this: its
// counts are filtered and combined across playlists,
// a different question with its own held rows.

import Foundation
import SwiftData

/// Which side of a playlist a category is on.
nonisolated enum PlaylistCategoryKindV2: String, Equatable, Sendable, Codable {
    case live
    case vod
    var label: String { self == .live ? "Live TV" : "On Demand" }
}

/// One category as Settings lists it.
nonisolated struct PlaylistCategoryV2: Equatable, Sendable, Identifiable, Codable {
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

/// One playlist's stored category bookkeeping: the
/// counts, and the load stamp they were counted under.
/// A record whose stamp is not the playlist's current
/// stamp is not a cache hit, it is history.
nonisolated struct CategoryCountsRecordV2: Equatable, Sendable, Codable {
    var slug: String
    var stamp: Double
    var includeLive: Bool
    var includeVod: Bool
    var categories: [PlaylistCategoryV2]
}

/// The bookkeeping's file work, shaped like the ingest
/// checkpoints: a value, a directory the tests can
/// throw away, hashed file names so a listing names no
/// source, atomic writes. Application Support on iOS,
/// Caches on tvOS (a purge there degrades to one
/// backfill, never to wrong counts).
nonisolated struct CategoryCountsStoreV2: Sendable {
    var directory: URL

    nonisolated static func `default`(for container: ModelContainer)
        -> CategoryCountsStoreV2 {
        if container.configurations.allSatisfy(\.isStoredInMemoryOnly) {
            return CategoryCountsStoreV2(
                directory: FileManager.default.temporaryDirectory
                    .appendingPathComponent(
                        "CategoryCounts-" + UUID().uuidString,
                        isDirectory: true))
        }
        #if os(tvOS)
        let base = FileManager.default.urls(
            for: .cachesDirectory, in: .userDomainMask).first
        #else
        let base = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask).first
        #endif
        let root = base ?? FileManager.default.temporaryDirectory
        return CategoryCountsStoreV2(
            directory: root.appendingPathComponent(
                "CategoryCounts", isDirectory: true))
    }

    private func url(slug: String) -> URL {
        directory.appendingPathComponent(
            IngestCheckpointStoreV2.sha256Hex(slug) + ".json")
    }

    func read(slug: String) -> CategoryCountsRecordV2? {
        guard let data = try? Data(contentsOf: url(slug: slug)) else { return nil }
        return try? JSONDecoder().decode(CategoryCountsRecordV2.self, from: data)
    }

    func write(_ record: CategoryCountsRecordV2) {
        try? FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(record) else { return }
        try? data.write(to: url(slug: record.slug), options: [.atomic])
    }
}

/// Category counts for one playlist, in an actor.
actor PlaylistCategoryServiceV2 {
    private let container: ModelContainer
    private let store: CategoryCountsStoreV2
    let probe = ExecutorProbe()

    init(container: ModelContainer, store: CategoryCountsStoreV2? = nil) {
        self.container = container
        self.store = store ?? .default(for: container)
    }

    /// The stored bookkeeping, when it was counted under
    /// this exact load stamp and shape — the instant
    /// open. Nil means backfill (first time, a load since,
    /// a cleared catalog, a kind change).
    func storedCategories(
        slug: String, includeLive: Bool, includeVod: Bool, stamp: Double
    ) -> [PlaylistCategoryV2]? {
        probe.record()
        guard let record = store.read(slug: slug),
              record.slug == slug, record.stamp == stamp,
              record.includeLive == includeLive,
              record.includeVod == includeVod
        else { return nil }
        return record.categories
    }

    /// One side counted fresh, for the backfill's
    /// live-first paint (26k channels must not wait on
    /// 1.17M films).
    func countedSide(
        slug: String, kind: PlaylistCategoryKindV2
    ) async -> [PlaylistCategoryV2] {
        probe.record()
        return kind == .live
            ? await liveCategories(slug: slug)
            : await vodCategories(slug: slug)
    }

    /// Stored source rows for the playlist, an indexed
    /// count — what the backfill line names, so "a while"
    /// has a number on it.
    func vodSourceCount(slug: String) -> Int {
        probe.record()
        let context = ModelContext(container)
        let wanted = slug
        return (try? context.fetchCount(FetchDescriptor<FilmSourceV2>(
            predicate: #Predicate { $0.sourceSlug == wanted }))) ?? 0
    }

    /// Live and/or VOD categories with counts, name
    /// order inside each side: the stored bookkeeping
    /// when the stamp agrees, else one count, stored
    /// before it returns. `forceRecount` is the repair
    /// (the screen's Recount, and the post-load pass,
    /// which must not read the previous load's record
    /// under a stamp that happens to match).
    func categories(
        slug: String, includeLive: Bool, includeVod: Bool, stamp: Double,
        forceRecount: Bool = false
    ) async -> [PlaylistCategoryV2] {
        probe.record()
        if !forceRecount, let stored = storedCategories(
            slug: slug, includeLive: includeLive,
            includeVod: includeVod, stamp: stamp) {
            return stored
        }
        var out: [PlaylistCategoryV2] = []
        if includeLive { out += await liveCategories(slug: slug) }
        if includeVod, !Task.isCancelled { out += await vodCategories(slug: slug) }
        if !Task.isCancelled {
            store.write(CategoryCountsRecordV2(
                slug: slug, stamp: stamp,
                includeLive: includeLive, includeVod: includeVod,
                categories: out))
        }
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
