// PlaylistRefreshDiff.swift
//
// Incremental refresh for large playlists.
//
// The old refresh deleted every stored channel / film source for a
// playlist and re-inserted the whole parsed list in one save. For a
// large Xtream playlist — tens of thousands of entries — that meant
// every refresh re-wrote the entire local cache, and a refresh that
// was interrupted half-way left the list half-deleted. Each device
// does the large load once (the first refresh of a playlist is still
// a full load), and every refresh after that diffs instead:
//
//   - fetch the playlist, parse it as before;
//   - compare the parsed entries against the rows already stored
//     for this playlist, keyed by the same stable identity the
//     parsers already use (channels: playlist + tvg-id, else name —
//     see ChannelMerge.key; films: title + year, see
//     VodParser.mergeKey);
//   - insert only new entries, update only changed ones in place,
//     delete only entries that are gone from the playlist.
//
// An unchanged row is never deleted and re-created: its key stays
// the same object, so favourites, resume positions and Recently
// Watched entries that point at that key survive a refresh. A
// film's TMDB-enriched genres are unioned, never clobbered, and a
// film that keeps a source from another playlist survives losing
// this playlist's source, with its primary re-picked — the same
// rules as the old delete-then-merge path, just applied only to
// the rows that actually changed.
//
// The diff itself runs in batches of
// `PlaylistLoader.ingestBatchSize` rows with a save and a yield
// between batches, so a large diff does not block the UI in one
// transaction, and a cancelled refresh keeps whatever it already
// stored (the next refresh finishes the job). The local SwiftData
// cache is the only store — playlist contents are never synced to
// iCloud (settings-only sync, as before), so each device does its
// one large load locally.

import Foundation
import SwiftData

/// The outcome of one playlist refresh, for the progress state the
/// Guide / On Demand show after a refresh: how many entries were
/// added, updated and removed, and whether this was an incremental
/// refresh or the first full load of the playlist.
struct PlaylistRefreshReport: Sendable {
    var playlistName: String
    var added: Int
    var updated: Int
    var removed: Int
    /// Entries parsed from the playlist in total (channels + films).
    var total: Int
    /// True when rows for this playlist were already stored, so
    /// the refresh diffed against them. False on the first load.
    var wasIncremental: Bool

    /// Plain-language result, e.g. "12 added, 3 updated, 1
    /// removed" for an incremental refresh, "12,431 loaded" for
    /// a first load. The caller prefixes the playlist name.
    var summary: String {
        if wasIncremental {
            return "\(added) added, \(updated) updated, \(removed) removed"
        }
        return "\(total.formatted()) loaded"
    }
}

enum PlaylistRefreshDiff {

    /// Rows applied per SwiftData save while diffing a refresh —
    /// the same batch size the freeze fix ingests at (see
    /// PlaylistLoader.ingestBatchSize): one save of the whole
    /// playlist was the memory spike, and 500 keeps each
    /// transaction small while keeping the number of @Query
    /// re-renders (one per save) low enough to stay smooth.

    /// What one diff pass did, plus whether there were stored rows
    /// to diff against at all.
    struct DiffResult: Sendable {
        var added: Int
        var updated: Int
        var removed: Int
        var wasIncremental: Bool
    }

    // MARK: - Channels

    /// Diff parsed channels against the rows stored for one
    /// playlist: insert new keys, update changed rows in place,
    /// delete keys the playlist no longer carries. Returns what
    /// changed. A stored row that is unchanged is left exactly
    /// alone — same object, same key — so favourites and Recently
    /// Watched entries for it survive. `hasGuideData` is never
    /// touched here; EPG state belongs to EpgLoader.
    @MainActor
    static func applyChannels(
        _ parsed: [M3UParser.ParsedChannel],
        slug: String,
        context: ModelContext,
        report: (PlaylistLoader.PlaylistRefreshProgress.Phase, Int, Int) -> Void
    ) async throws -> DiffResult {
        let slug = slug
        let stored = (try? context.fetch(FetchDescriptor<GuideChannel>(
            predicate: #Predicate { $0.playlistSlug == slug }
        ))) ?? []
        let wasIncremental = !stored.isEmpty
        var byKey: [String: GuideChannel] = [:]
        byKey.reserveCapacity(stored.count)
        for channel in stored {
            byKey[channel.key] = channel
        }
        var seen = Set<String>()
        seen.reserveCapacity(parsed.count)
        var added = 0
        var updated = 0
        for start in stride(from: 0, to: parsed.count, by: PlaylistLoader.ingestBatchSize) {
            try Task.checkCancellation()
            let end = min(start + PlaylistLoader.ingestBatchSize, parsed.count)
            for entry in parsed[start..<end] {
                seen.insert(entry.key)
                if let row = byKey[entry.key] {
                    if channelChanged(row, entry) {
                        updateChannel(row, entry)
                        updated += 1
                    }
                } else {
                    let row = GuideChannel(
                        key: entry.key,
                        playlistSlug: slug,
                        name: entry.name,
                        rawName: entry.rawName,
                        tvgId: entry.tvgId,
                        logoURL: entry.logoURL,
                        categories: entry.categories,
                        country: entry.country,
                        quality: entry.quality,
                        streamURL: entry.streamURL,
                        referer: entry.referer,
                        userAgent: entry.userAgent,
                        origins: entry.origins,
                        originsJSON: entry.originsJSON
                    )
                    context.insert(row)
                    byKey[entry.key] = row
                    added += 1
                }
            }
            try context.save()
            report(.storingChannels, end, parsed.count)
            await Task.yield()
        }
        // Keys the playlist no longer carries: delete them, in
        // batches, so a playlist that shrank by thousands does not
        // delete in one transaction either.
        let stale = stored.filter { !seen.contains($0.key) }
        var removed = 0
        for start in stride(from: 0, to: stale.count, by: PlaylistLoader.ingestBatchSize) {
            try Task.checkCancellation()
            let end = min(start + PlaylistLoader.ingestBatchSize, stale.count)
            for channel in stale[start..<end] {
                context.delete(channel)
            }
            try context.save()
            report(.clearing, end, stale.count)
            removed += end - start
            await Task.yield()
        }
        return DiffResult(added: added, updated: updated, removed: removed, wasIncremental: wasIncremental)
    }

    /// True when any stored field of a channel differs from the
    /// freshly parsed entry. Origins are compared as their
    /// encoded JSON strings (see ParsedChannel.originsJSON):
    /// decoding the stored row's JSON per row per refresh on
    /// the main actor was tens of thousands of JSONDecoder
    /// creations during every large ingest. A stored row from
    /// before originsJSON existed ("") differs from any encoded
    /// entry, so it is updated once and never again.
    private static func channelChanged(_ row: GuideChannel, _ entry: M3UParser.ParsedChannel) -> Bool {
        row.name != entry.name
            || row.rawName != entry.rawName
            || row.tvgId != entry.tvgId
            || row.logoURL != entry.logoURL
            || row.categoriesJoined != entry.categories.joined(separator: ";")
            || row.country != entry.country
            || row.quality != entry.quality
            || row.streamURL != entry.streamURL
            || row.referer != entry.referer
            || row.userAgent != entry.userAgent
            || row.originsJSON != entry.originsJSON
    }

    /// Rewrite a stored channel's fields from a parsed entry, in
    /// place. The key and `hasGuideData` are never touched.
    private static func updateChannel(_ row: GuideChannel, _ entry: M3UParser.ParsedChannel) {
        row.name = entry.name
        row.rawName = entry.rawName
        row.tvgId = entry.tvgId
        row.logoURL = entry.logoURL
        row.categoriesJoined = entry.categories.joined(separator: ";")
        row.country = entry.country
        row.quality = entry.quality
        row.streamURL = entry.streamURL
        row.referer = entry.referer
        row.userAgent = entry.userAgent
        row.originsJSON = entry.originsJSON
        row.fetchedAt = Date()
    }

    // MARK: - Films

    /// Diff parsed films against the stored catalog, for one
    /// playlist's sources only. A film is keyed by title + year
    /// (see VodParser.mergeKey), so the same title from several
    /// playlists is one card:
    ///   - a parsed film already stored gains this playlist's
    ///     sources (replacing its old sources from this playlist)
    ///     and keeps its other sources, genres unioned;
    ///   - a new title is inserted;
    ///   - a stored film that carried this playlist's sources but
    ///     is no longer in the playlist loses those sources, and
    ///     is deleted only when no source remains.
    /// Returns what changed. `wasIncremental` is true when any
    /// stored film carried this playlist's sources before the
    /// refresh — i.e. this was not the playlist's first load.
    @MainActor
    static func applyFilms(
        _ parsed: [VodParser.ParsedFilm],
        slug: String,
        context: ModelContext,
        report: (PlaylistLoader.PlaylistRefreshProgress.Phase, Int, Int) -> Void
    ) async throws -> DiffResult {
        let slug = slug
        let stored = (try? context.fetch(FetchDescriptor<VodFilm>())) ?? []
        var byKey: [String: VodFilm] = [:]
        byKey.reserveCapacity(stored.count)
        for film in stored {
            byKey[film.key] = film
        }
        let wasIncremental = stored.contains { film in
            film.sources.contains { $0.playlistSlug == slug }
        }
        var seen = Set<String>()
        seen.reserveCapacity(parsed.count)
        var added = 0
        var updated = 0
        for start in stride(from: 0, to: parsed.count, by: PlaylistLoader.ingestBatchSize) {
            try Task.checkCancellation()
            let end = min(start + PlaylistLoader.ingestBatchSize, parsed.count)
            for entry in parsed[start..<end] {
                seen.insert(entry.key)
                if let existing = byKey[entry.key] {
                    if mergeSlugSources(existing, entry, slug: slug) {
                        updated += 1
                    }
                } else {
                    let film = VodFilm(
                        key: entry.key,
                        title: entry.title,
                        year: entry.year,
                        group: entry.group,
                        durationSec: entry.durationSec,
                        posterURL: entry.posterURL,
                        fileURL: entry.fileURL,
                        userAgent: entry.userAgent,
                        referer: entry.referer,
                        format: entry.format,
                        sources: entry.sources,
                        genres: entry.genres,
                        sourcesJSON: entry.sourcesJSON
                    )
                    context.insert(film)
                    byKey[entry.key] = film
                    added += 1
                }
            }
            try context.save()
            report(.storingFilms, end, parsed.count)
            await Task.yield()
        }
        // Stored films that carried this playlist's sources but
        // are no longer in it: drop those sources. A film with no
        // sources left is deleted; one that keeps another source
        // survives, with its primary re-picked.
        let stale = stored.filter { film in
            film.sources.contains { $0.playlistSlug == slug } && !seen.contains(film.key)
        }
        var removed = 0
        for start in stride(from: 0, to: stale.count, by: PlaylistLoader.ingestBatchSize) {
            try Task.checkCancellation()
            let end = min(start + PlaylistLoader.ingestBatchSize, stale.count)
            for film in stale[start..<end] {
                let remaining = film.sources.filter { $0.playlistSlug != slug }
                if remaining.isEmpty {
                    context.delete(film)
                    removed += 1
                } else {
                    film.sourcesJSON = VodFilmCoding.encode(remaining)
                    film.repickPrimary()
                    film.fetchedAt = Date()
                    updated += 1
                }
            }
            try context.save()
            report(.clearing, end, stale.count)
            await Task.yield()
        }
        return DiffResult(added: added, updated: updated, removed: removed, wasIncremental: wasIncremental)
    }

    /// Replace one film's sources from one playlist with the
    /// freshly parsed ones, keeping its sources from other
    /// playlists. Returns true when anything on the row changed.
    /// Genres are unioned, never clobbered, so a TMDB-enriched
    /// film keeps its enriched genres; the group label is updated
    /// when the playlist renamed it.
    private static func mergeSlugSources(
        _ film: VodFilm,
        _ entry: VodParser.ParsedFilm,
        slug: String
    ) -> Bool {
        let other = film.sources.filter { $0.playlistSlug != slug }
        var merged = other
        for source in entry.sources
            where !merged.contains(where: { $0.url == source.url }) {
            merged.append(source)
        }
        merged.sort { $0.rank < $1.rank }
        var changed = false
        if merged != film.sources {
            film.sourcesJSON = VodFilmCoding.encode(merged)
            changed = true
        }
        if film.group != entry.group {
            film.group = entry.group
            changed = true
        }
        let unioned = Set(film.genres).union(entry.genres)
        if Set(film.genres) != unioned {
            film.setGenres(Array(unioned))
            changed = true
        }
        guard changed else { return false }
        film.repickPrimary()
        film.fetchedAt = Date()
        return true
    }
}
