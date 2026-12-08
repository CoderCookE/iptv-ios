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
// Streaming refresh (no entry cap): the playlist is parsed and
// ingested one chunk at a time (see PlaylistLoader), so the whole
// parsed list is never held in memory at once. The diff therefore
// runs as a session, not a single whole-array pass: one session
// loads the stored rows once, applies one parsed chunk at a time,
// and only deletes the keys the playlist no longer carries when
// the last chunk has landed (see ChannelDiffSession /
// FilmDiffSession). Applying a whole-array diff per chunk would
// delete every row not seen in that chunk.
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
/// refresh or the playlist's first load.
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

    /// Progress reports from a diff session: phase, entries of
    /// this kind applied so far, and entries in the playlist in
    /// total (see PlaylistLoader, which turns the per-kind counts
    /// into one cumulative count for the banner).
    typealias ProgressReport = (PlaylistLoader.PlaylistRefreshProgress.Phase, Int, Int) -> Void

    // MARK: - Channel session

    /// Diff parsed channels against the rows stored for one
    /// playlist, one chunk at a time. Load the stored rows once
    /// (init), apply each parsed chunk (applyChunk), and only
    /// delete the keys the playlist no longer carries when the
    /// whole playlist has been seen (finish). A stored row that
    /// is unchanged is left exactly alone — same object, same
    /// key — so favourites and Recently Watched entries for it
    /// survive. `hasGuideData` is never touched here; EPG state
    /// belongs to EpgLoader.
    ///
    /// Duplicates across chunk boundaries: a channel the playlist
    /// lists twice lands in two different chunks, so the second
    /// chunk's entry meets a row this session already wrote. Its
    /// origins are *merged* into that row (see
    /// mergeDuplicateOrigins), not written over it — replacing
    /// them would lose the origins from the earlier chunk. A key
    /// seen for the first time in this refresh is different: its
    /// stored origins are from a previous refresh, so they are
    /// replaced wholesale (see channelChanged / updateChannel),
    /// exactly as the old whole-array diff did — an origin the
    /// playlist dropped does not survive a refresh.
    @MainActor
    final class ChannelDiffSession {
        let slug: String
        private let context: ModelContext
        private let report: ProgressReport
        private var byKey: [String: GuideChannel]
        private var stored: [GuideChannel]
        /// Keys seen in any chunk of this refresh — also what
        /// finish() uses to find the stale ones.
        private var seen = Set<String>()
        private(set) var added = 0
        private(set) var updated = 0
        private(set) var removed = 0
        /// Entries of this kind applied so far, for progress.
        private(set) var processed = 0
        /// True when rows for this playlist were already stored,
        /// so the refresh diffed against them.
        let wasIncremental: Bool

        init(slug: String, context: ModelContext, report: @escaping ProgressReport) {
            self.slug = slug
            self.context = context
            self.report = report
            let slug = slug
            self.stored = (try? context.fetch(FetchDescriptor<GuideChannel>(
                predicate: #Predicate { $0.playlistSlug == slug }
            ))) ?? []
            self.wasIncremental = !stored.isEmpty
            var byKey: [String: GuideChannel] = [:]
            byKey.reserveCapacity(stored.count)
            for channel in stored {
                byKey[channel.key] = channel
            }
            self.byKey = byKey
        }

        /// Apply one parsed chunk: insert new keys, update changed
        /// rows in place, merge duplicate origins across chunks.
        /// `total` is the playlist's entry count, for progress.
        func applyChunk(_ parsed: [M3UParser.ParsedChannel], total: Int) async throws {
            for start in stride(from: 0, to: parsed.count, by: PlaylistLoader.ingestBatchSize) {
                try Task.checkCancellation()
                let end = min(start + PlaylistLoader.ingestBatchSize, parsed.count)
                for entry in parsed[start..<end] {
                    let firstSight = seen.insert(entry.key).inserted
                    if let row = byKey[entry.key] {
                        if firstSight {
                            if PlaylistRefreshDiff.channelChanged(row, entry) {
                                PlaylistRefreshDiff.updateChannel(row, entry)
                                updated += 1
                            }
                        } else if mergeDuplicateOrigins(row, entry) {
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
                processed += end - start
                try context.save()
                report(.storingChannels, processed, total)
                await Task.yield()
            }
        }

        /// Delete the keys the playlist no longer carries, in
        /// batches, so a playlist that shrank by thousands does
        /// not delete in one transaction either. Call only after
        /// every chunk has been applied — earlier, `seen` is
        /// incomplete and live rows would look stale.
        func finish() async throws -> DiffResult {
            let stale = stored.filter { !seen.contains($0.key) }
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

        /// Merge a duplicate entry's origins into the row this
        /// session already wrote for the same key (see the class
        /// comment). The stored row's origins JSON is decoded
        /// only here, on a duplicate — duplicates are rare, so
        /// the common path never pays for a decode.
        private func mergeDuplicateOrigins(_ row: GuideChannel, _ entry: M3UParser.ParsedChannel) -> Bool {
            var merged = row.origins
            var changed = false
            for origin in entry.origins where !merged.contains(origin) {
                merged.append(origin)
                changed = true
            }
            guard changed else { return false }
            row.originsJSON = StreamOriginCoding.encode(merged)
            row.refreshProjection()
            row.fetchedAt = Date()
            return true
        }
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
            // The stored projection too: a row stored before the
            // projection existed (defaults) differs from the
            // values computed from this entry, so it is updated
            // exactly once and never again — the same transition
            // the originsJSON comparison above already made for
            // pre-Checkpoint-3 rows.
            || row.isPlayable != ChannelProjection.isPlayable(
                streamURL: entry.streamURL, originsJSON: entry.originsJSON)
            || row.categoryKeys != ChannelProjection.categoryKeys(categories: entry.categories)
            || row.nameSearch != ChannelProjection.nameSearch(name: entry.name)
            || row.tvgKey != ChannelProjection.tvgKey(tvgId: entry.tvgId)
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
        row.refreshProjection()
        row.fetchedAt = Date()
    }

    // MARK: - Film session

    /// Diff parsed films against the stored catalog, for one
    /// playlist's sources only, one chunk at a time (see
    /// ChannelDiffSession). A film is keyed by title + year
    /// (see VodParser.mergeKey), so the same title from several
    /// playlists is one card:
    ///   - a parsed film already stored gains this playlist's
    ///     sources (replacing its old sources from this playlist)
    ///     and keeps its other sources, genres unioned;
    ///   - a new title is inserted;
    ///   - a stored film that carried this playlist's sources but
    ///     is no longer in the playlist loses those sources, and
    ///     is deleted only when no source remains.
    /// `wasIncremental` is true when any stored film carried this
    /// playlist's sources before the refresh — i.e. this was not
    /// the playlist's first load.
    ///
    /// Duplicates across chunk boundaries: a film listed twice in
    /// the playlist lands in two chunks. The second chunk's entry
    /// must *union* its sources with the ones the first chunk
    /// already stored — replacing this playlist's sources, as a
    /// first sighting does, would drop the first chunk's sources
    /// for that film (see mergeSlugSources, replaceSlugSources:
    /// false).
    @MainActor
    final class FilmDiffSession {
        let slug: String
        private let context: ModelContext
        private let report: ProgressReport
        private var byKey: [String: VodFilm]
        private var stored: [VodFilm]
        private var seen = Set<String>()
        private(set) var added = 0
        private(set) var updated = 0
        private(set) var removed = 0
        private(set) var processed = 0
        let wasIncremental: Bool

        init(slug: String, context: ModelContext, report: @escaping ProgressReport) {
            self.slug = slug
            self.context = context
            self.report = report
            self.stored = (try? context.fetch(FetchDescriptor<VodFilm>())) ?? []
            var byKey: [String: VodFilm] = [:]
            byKey.reserveCapacity(stored.count)
            for film in stored {
                byKey[film.key] = film
            }
            self.byKey = byKey
            let slug = slug
            // Stored-string check only (see
            // VodFilm.hasSource(fromSlug:)): this scan runs over
            // every stored film on every refresh, and
            // `film.sources` decodes the film's sources JSON with
            // a fresh JSONDecoder per access — tens of thousands
            // of decodes per large refresh for one boolean.
            self.wasIncremental = stored.contains { film in
                film.hasSource(fromSlug: slug)
            }
        }

        /// Apply one parsed chunk: insert new titles, merge
        /// sources for stored ones, unioning duplicates across
        /// chunks. `total` is the playlist's entry count, for
        /// progress.
        func applyChunk(_ parsed: [VodParser.ParsedFilm], total: Int) async throws {
            for start in stride(from: 0, to: parsed.count, by: PlaylistLoader.ingestBatchSize) {
                try Task.checkCancellation()
                let end = min(start + PlaylistLoader.ingestBatchSize, parsed.count)
                for entry in parsed[start..<end] {
                    let firstSight = seen.insert(entry.key).inserted
                    if let existing = byKey[entry.key] {
                        if PlaylistRefreshDiff.mergeSlugSources(
                            existing, entry, slug: slug,
                            replaceSlugSources: firstSight
                        ) {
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
                processed += end - start
                try context.save()
                report(.storingFilms, processed, total)
                await Task.yield()
            }
        }

        /// Stored films that carried this playlist's sources but
        /// are no longer in it: drop those sources. A film with no
        /// sources left is deleted; one that keeps another source
        /// survives, with its primary re-picked. Call only after
        /// every chunk has been applied (see ChannelDiffSession).
        func finish() async throws -> DiffResult {
            // Stored-string check only, like init's
            // wasIncremental scan (see VodFilm.hasSource(fromSlug:)):
            // only the stale films this filter selects go on to
            // decode their sources below, to drop this playlist's.
            let stale = stored.filter { film in
                film.hasSource(fromSlug: slug) && !seen.contains(film.key)
            }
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
    }

    /// Replace one film's sources from one playlist with the
    /// freshly parsed ones, keeping its sources from other
    /// playlists. Returns true when anything on the row changed.
    /// Genres are unioned, never clobbered, so a TMDB-enriched
    /// film keeps its enriched genres; the group label is updated
    /// when the playlist renamed it.
    /// `replaceSlugSources` false is the cross-chunk duplicate
    /// case: this playlist's sources already stored by an earlier
    /// chunk are kept and the new ones unioned in, instead of
    /// being replaced by this chunk's sources alone.
    private static func mergeSlugSources(
        _ film: VodFilm,
        _ entry: VodParser.ParsedFilm,
        slug: String,
        replaceSlugSources: Bool = true
    ) -> Bool {
        let other = replaceSlugSources
            ? film.sources.filter { $0.playlistSlug != slug }
            : film.sources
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
