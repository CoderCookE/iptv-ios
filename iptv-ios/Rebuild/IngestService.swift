// IngestService.swift
//
// The write side of v2 ingest — Milestone 2 of the rebuild
// (docs/REBUILD.md B.7): a playlist refresh as actor diff
// sessions over the v2 store, following the project law
// (B.3): actors with their own contexts, bulk reads, value
// results with an executor probe, single-flight per slug.
//
// The semantics are v1's PlaylistRefreshDiff, carried over
// (Part A.6): the old refresh deleted every stored row for
// a playlist and re-inserted the whole parsed list; the
// diff instead compares the parsed entries against the
// rows already stored, keyed by the same stable identity
// the parsers use, and inserts only new entries, updates
// only changed ones in place, deletes only entries that
// are gone. An unchanged row is never deleted and
// re-created — its key stays the same object, so
// favourites, resume positions and recently-watched
// entries that point at that key survive a refresh. A
// film's genres are unioned, never clobbered, and a film
// that keeps a source from another playlist survives
// losing this playlist's source, with its primary
// re-picked.
//
// What is different from v1 is the storage shape, per
// Part B: sources and origins are RECORDS (FilmSourceV2 /
// ChannelOriginV2), so the diff compares and rewrites
// records — there is no JSON to encode, decode or
// string-compare anywhere in the refresh (B.8.1, B.8.8) —
// and every derived value (kind, genre keys, playability
// roll-ups, the denormalised primary) is computed here, at
// write time, from the ingest layer's pure functions (see
// IngestParsing.swift), so no read path ever recomputes
// them (B.8.7, B.8.11).
//
// The refresh is STREAMING, as in v1: the playlist text is
// cut into chunks of at most `entriesPerChunk` entries
// (PlaylistChunkerV2), each chunk is parsed and applied
// before the next is read, and the sessions only delete
// stale rows in finish(), after the last chunk has landed
// — an earlier finish would mistake every not-yet-seen row
// for a stale one. Fetching the text (network, auth) is
// the caller's job; this service takes the playlist
// snapshot + the fetched text and returns a report
// value. Progress (M11d) is reported at the chunk
// boundaries the streaming already has — entries
// consumed of entries held, value projections only,
// no recount of anything stored — because until then
// the load centre's counts existed and nothing fed
// them, and a 103,000-entry load was static text.

import Foundation
import SwiftData

/// Batching constants for ingest. `nonisolated static let`:
/// immutable constants read from the sessions' background
/// actors (the project's companion-trap rule, A.2).
enum IngestConstants {
    /// Entries parsed + ingested per streaming chunk of a
    /// refresh. One chunk's parsed entries are the most the
    /// refresh ever holds at once.
    nonisolated static var entriesPerChunk: Int {
        // Memory-scaled like the bulk jobs (Dec 10, 2026
        // jetsam): a small-memory device holds half the
        // parsed entries and models at once. The chunk was
        // never the peak, but on a 2 GB box every bounded
        // thing should be bounded smaller.
        BulkMemoryGuardV2.isLowMemory() ? 2_500 : 5_000
    }
    /// Rows applied per SwiftData save while diffing. One
    /// save of the whole playlist was v1's memory spike;
    /// 5,000 keeps each transaction bounded.
    nonisolated static let batchSize = 5_000
}

/// What one kind's diff pass did, plus whether there were
/// stored rows to diff against at all.
struct IngestDiffCounts: Equatable, Sendable {
    var added = 0
    var updated = 0
    var removed = 0
    /// True when rows for this playlist were already
    /// stored, so the refresh diffed against them. False
    /// on the playlist's first load.
    var wasIncremental = false
    /// Executor probe: recorded inside the session's own
    /// methods; the sessions are background actors, so a
    /// correct run always reports false — asserted by the
    /// probe tests (B.3.2).
    var ranOnMainThread = false
}

/// The outcome of one playlist refresh, as plain values:
/// per-kind counts, the total entries parsed, and the
/// executor probe for the whole run.
struct IngestReport: Equatable, Sendable {
    var channels = IngestDiffCounts()
    var films = IngestDiffCounts()
    /// Entries parsed from the playlist in total (channels
    /// + films, after each parser's own merging).
    var totalParsed = 0
    /// True when any part of the refresh — the service or
    /// either session — found itself on the main thread.
    /// Must be false; IngestProbeTests pin it from a
    /// @MainActor caller.
    var ranOnMainThread = false

    /// Plain-language result, e.g. "12 added, 3 updated, 1
    /// removed" for an incremental refresh, "12,431 loaded"
    /// for a first load (v1's PlaylistRefreshReport.summary,
    /// over the combined counts).
    var summary: String {
        let added = channels.added + films.added
        let updated = channels.updated + films.updated
        let removed = channels.removed + films.removed
        if channels.wasIncremental || films.wasIncremental {
            return "\(added) added, \(updated) updated, \(removed) removed"
        }
        return "\(totalParsed.formatted()) loaded"
    }
}

// MARK: - Channel diff session

/// Diff parsed channels against the rows stored for one
/// playlist, one chunk at a time. Load the stored rows once
/// (prepare — a bulk read: the playlist's channels by their
/// indexed slug, their origins by chunked key-IN fetches),
/// apply each parsed chunk (applyChunk), and only delete
/// the keys the playlist no longer carries when the whole
/// playlist has been seen (finish). A stored row that is
/// unchanged is left exactly alone — same object, same key.
/// `hasGuideData` is never touched here; EPG state belongs
/// to the EPG ingest (M8).
///
/// Duplicates across chunk boundaries: a channel the
/// playlist lists twice lands in two different chunks, so
/// the second chunk's entry meets a row this session
/// already wrote. Its origins are *merged* into that row,
/// not written over it — replacing them would lose the
/// origins from the earlier chunk. A key seen for the
/// first time in this refresh is different: its stored
/// origins are from a previous refresh, so they are
/// replaced wholesale, exactly as v1's whole-array diff
/// did — an origin the playlist dropped does not survive a
/// refresh.
actor ChannelIngestSession {
    let slug: String
    private let container: ModelContainer
    /// Replaced per chunk (M11d scale fix): a context
    /// retains every model it touches, so one context
    /// for a 1.2-million-entry panel is the memory
    /// event itself. Chunk contexts die with the chunk.
    private var context: ModelContext
    private var byKey: [String: ChannelV2] = [:]
    /// Keys only — never the stored models (see prepare).
    private var storedKeys = Set<String>()
    /// Stored origins per channel key, in rank order —
    /// loaded in bulk by prepare() and kept in step as the
    /// session writes, so change detection never fetches.
    private var originsByKey: [String: [ChannelOriginV2]] = [:]
    /// Keys seen in any chunk of this refresh — also what
    /// finish() uses to find the stale ones.
    private var seen = Set<String>()
    private(set) var added = 0
    private(set) var updated = 0
    private(set) var removed = 0
    /// Entries applied so far, for the report's total.
    private(set) var processed = 0
    private(set) var wasIncremental = false
    private var sawMainThread = false

    init(slug: String, container: ModelContainer) {
        self.slug = slug
        self.container = container
        self.context = ModelContext(container)
    }

    private func noteExecutor() {
        if Thread.isMainThread { sawMainThread = true }
    }

    var counts: IngestDiffCounts {
        IngestDiffCounts(added: added, updated: updated, removed: removed,
                         wasIncremental: wasIncremental, ranOnMainThread: sawMainThread)
    }

    /// This session's counters for the load checkpoint
    /// (IngestCheckpointV2).
    func checkpointState(storedAtStart: Int?) -> IngestSessionCheckpointV2 {
        IngestSessionCheckpointV2(
            added: added, updated: updated, processed: processed,
            wasIncremental: wasIncremental, storedAtStart: storedAtStart)
    }

    /// Pick up an interrupted load (IngestCheckpointV2):
    /// the keys its committed chunks saw — without them
    /// finish() would delete those very rows, and a
    /// cross-chunk duplicate would read as a first
    /// sighting — and its counters, so the report
    /// describes the whole load. Call after prepare():
    /// the stored keys are read fresh (they include the
    /// committed chunks, which is exactly what the diff
    /// wants), only the load's own memory is restored.
    func restore(seenKeys: Set<String>, state: IngestSessionCheckpointV2) {
        noteExecutor()
        seen = seenKeys
        added = state.added
        updated = state.updated
        processed = state.processed
        if let was = state.wasIncremental { wasIncremental = was }
    }

    /// The stored side as KEYS ONLY (M11d, Eric's
    /// 1,215,433-entry Riverman panel — ten times the
    /// scale M2 was designed around, and "Checking what's
    /// already stored" sat there while prepare()
    /// materialised every stored ChannelV2, every origin,
    /// and, in the film session, the WHOLE film catalog
    /// as models). Rows are fetched per chunk, for the
    /// chunk's keys only; an empty store skips the diff
    /// reads entirely.
    func prepare() -> Int {
        noteExecutor()
        let slug = slug
        var descriptor = FetchDescriptor<ChannelV2>(
            predicate: #Predicate { $0.playlistSlug == slug })
        descriptor.propertiesToFetch = [\.key]
        storedKeys = Set(((try? context.fetch(descriptor)) ?? []).map(\.key))
        wasIncremental = !storedKeys.isEmpty
        return storedKeys.count
    }

    /// This chunk's existing rows and origins, in bulk
    /// IN fetches over indexed keys — the only stored
    /// models the session ever holds, and only for the
    /// chunk. First load into an empty store: no reads.
    private func loadChunkRows(keys: [String]) {
        byKey = [:]
        originsByKey = [:]
        let wanted = keys.filter { storedKeys.contains($0) || seen.contains($0) }
        for start in stride(from: 0, to: wanted.count, by: 1_000) {
            let chunk = Array(wanted[start..<min(start + 1_000, wanted.count)])
            for row in (try? context.fetch(FetchDescriptor<ChannelV2>(
                predicate: #Predicate { chunk.contains($0.key) }))) ?? [] {
                byKey[row.key] = row
            }
            let origins = (try? context.fetch(FetchDescriptor<ChannelOriginV2>(
                predicate: #Predicate { chunk.contains($0.channelKey) },
                sortBy: [SortDescriptor(\.rank)]))) ?? []
            for row in origins {
                originsByKey[row.channelKey, default: []].append(row)
            }
        }
    }

    /// Apply one parsed chunk: insert new keys, update
    /// changed rows in place, merge duplicate origins
    /// across chunks.
    func applyChunk(
        _ parsed: [ParsedChannelV2], countsTowardTotal: Bool = true
    ) async throws {
        noteExecutor()
        context = ModelContext(container)
        loadChunkRows(keys: parsed.map(\.key))
        for start in stride(from: 0, to: parsed.count, by: IngestConstants.batchSize) {
            try Task.checkCancellation()
            let end = min(start + IngestConstants.batchSize, parsed.count)
            for entry in parsed[start..<end] {
                let firstSight = seen.insert(entry.key).inserted
                if let row = byKey[entry.key] {
                    if firstSight {
                        if channelChanged(row, entry) {
                            updateChannel(row, entry)
                            updated += 1
                        }
                    } else if mergeDuplicateOrigins(row, entry) {
                        updated += 1
                    }
                } else {
                    let row = makeChannel(entry)
                    context.insert(row)
                    insertOrigins(for: entry)
                    byKey[entry.key] = row
                    added += 1
                }
            }
            // The favourites-first pass does not count here:
            // the general chunks apply every entry again
            // (FavoritesFirstV2's safety rule), and the
            // total must describe the file once.
            if countsTowardTotal { processed += end - start }
            try context.save()
            await Task.yield()
        }
    }

    /// Delete the keys the playlist no longer carries (and
    /// their origin records), in batches. Call only after
    /// every chunk has been applied — earlier, `seen` is
    /// incomplete and live rows would look stale.
    func finish() async throws -> IngestDiffCounts {
        noteExecutor()
        let stale = Array(storedKeys.subtracting(seen))
        for start in stride(from: 0, to: stale.count, by: IngestConstants.batchSize) {
            try Task.checkCancellation()
            context = ModelContext(container)
            let keys = Array(stale[start..<min(start + IngestConstants.batchSize, stale.count)])
            for keyStart in stride(from: 0, to: keys.count, by: 1_000) {
                let chunk = Array(keys[keyStart..<min(keyStart + 1_000, keys.count)])
                for origin in (try? context.fetch(FetchDescriptor<ChannelOriginV2>(
                    predicate: #Predicate { chunk.contains($0.channelKey) }))) ?? [] {
                    context.delete(origin)
                }
                for channel in (try? context.fetch(FetchDescriptor<ChannelV2>(
                    predicate: #Predicate { chunk.contains($0.key) }))) ?? [] {
                    context.delete(channel)
                    removed += 1
                }
            }
            try context.save()
            await Task.yield()
        }
        return counts
    }

    // MARK: Row construction / update

    private func makeChannel(_ entry: ParsedChannelV2) -> ChannelV2 {
        ChannelV2(
            key: entry.key,
            playlistSlug: slug,
            name: entry.name,
            rawName: entry.rawName,
            tvgId: entry.tvgId,
            logoURL: entry.logoURL,
            country: entry.country,
            quality: entry.quality,
            primaryStreamURL: entry.primary?.url ?? "",
            primaryReferer: entry.primary?.referer ?? "",
            primaryUserAgent: entry.primary?.userAgent ?? "",
            hasGuideData: false,
            isPlayable: !(entry.primary?.url ?? "").isEmpty || !entry.origins.isEmpty,
            categoryKeys: IngestProjection.paddedKeys(entry.categories),
            nameSearch: entry.name.lowercased(),
            tvgKey: IngestProjection.tvgKey(tvgId: entry.tvgId)
        )
    }

    private func insertOrigins(for entry: ParsedChannelV2) {
        var rows: [ChannelOriginV2] = []
        for (rank, origin) in entry.origins.enumerated() {
            let row = ChannelOriginV2(
                channelKey: entry.key, url: origin.url,
                referer: origin.referer, userAgent: origin.userAgent, rank: rank)
            context.insert(row)
            rows.append(row)
        }
        originsByKey[entry.key] = rows
    }

    /// True when any stored field of a channel differs from
    /// the freshly parsed entry — origins compared as
    /// values (url / referer / userAgent, in rank order),
    /// where v1 compared the encoded JSON strings; the
    /// stored projection fields are compared too, so a row
    /// stored before a projection existed is updated exactly
    /// once and never again.
    private func channelChanged(_ row: ChannelV2, _ entry: ParsedChannelV2) -> Bool {
        if row.name != entry.name
            || row.rawName != entry.rawName
            || row.tvgId != entry.tvgId
            || row.logoURL != entry.logoURL
            || row.country != entry.country
            || row.quality != entry.quality
            || row.primaryStreamURL != (entry.primary?.url ?? "")
            || row.primaryReferer != (entry.primary?.referer ?? "")
            || row.primaryUserAgent != (entry.primary?.userAgent ?? "")
            || row.categoryKeys != IngestProjection.paddedKeys(entry.categories)
            || row.nameSearch != entry.name.lowercased()
            // An empty playlist tvg-id keeps a guide id an EPG
            // name match stamped (Dec 10, 2026) - wiping it
            // here would orphan its programmes until the next
            // guide fetch, and report the row changed forever.
            || (!entry.tvgId.isEmpty
                && row.tvgKey != IngestProjection.tvgKey(tvgId: entry.tvgId))
            || row.isPlayable != (!(entry.primary?.url ?? "").isEmpty || !entry.origins.isEmpty) {
            return true
        }
        let stored = originsByKey[row.key] ?? []
        guard stored.count == entry.origins.count else { return true }
        for (storedOrigin, parsedOrigin) in zip(stored, entry.origins) {
            if storedOrigin.url != parsedOrigin.url
                || storedOrigin.referer != parsedOrigin.referer
                || storedOrigin.userAgent != parsedOrigin.userAgent {
                return true
            }
        }
        return false
    }

    /// Rewrite a stored channel's fields from a parsed
    /// entry, in place, replacing its origin records. The
    /// key and `hasGuideData` are never touched.
    private func updateChannel(_ row: ChannelV2, _ entry: ParsedChannelV2) {
        row.name = entry.name
        row.rawName = entry.rawName
        row.tvgId = entry.tvgId
        row.logoURL = entry.logoURL
        row.country = entry.country
        row.quality = entry.quality
        row.primaryStreamURL = entry.primary?.url ?? ""
        row.primaryReferer = entry.primary?.referer ?? ""
        row.primaryUserAgent = entry.primary?.userAgent ?? ""
        row.isPlayable = !(entry.primary?.url ?? "").isEmpty || !entry.origins.isEmpty
        row.categoryKeys = IngestProjection.paddedKeys(entry.categories)
        row.nameSearch = entry.name.lowercased()
        if !entry.tvgId.isEmpty {
            row.tvgKey = IngestProjection.tvgKey(tvgId: entry.tvgId)
        }
        for origin in originsByKey[row.key] ?? [] {
            context.delete(origin)
        }
        insertOrigins(for: entry)
        row.fetchedAt = Date()
    }

    /// Merge a duplicate entry's origins into the row this
    /// session already wrote for the same key (see the
    /// class comment). Returns true when an origin was
    /// actually added.
    private func mergeDuplicateOrigins(_ row: ChannelV2, _ entry: ParsedChannelV2) -> Bool {
        var merged = (originsByKey[row.key] ?? []).map {
            ParsedOriginV2(url: $0.url, referer: $0.referer, userAgent: $0.userAgent)
        }
        var changed = false
        for origin in entry.origins where !merged.contains(origin) {
            merged.append(origin)
            changed = true
        }
        guard changed else { return false }
        for origin in originsByKey[row.key] ?? [] {
            context.delete(origin)
        }
        let replacement = ParsedChannelV2(
            key: entry.key, name: entry.name, rawName: entry.rawName,
            tvgId: entry.tvgId, logoURL: entry.logoURL,
            categories: entry.categories, country: entry.country,
            quality: entry.quality, origins: merged)
        insertOrigins(for: replacement)
        row.fetchedAt = Date()
        return true
    }
}

// MARK: - Film diff session

/// Diff parsed films against the stored catalog, for one
/// playlist's sources only, one chunk at a time (see
/// ChannelIngestSession). A film is keyed by title + year
/// (see FilmParserV2.mergeKey), so the same title from
/// several playlists is one card:
///   - a parsed film already stored gains this playlist's
///     sources (replacing its old sources from this
///     playlist) and keeps its other sources, genres
///     unioned;
///   - a new title is inserted;
///   - a stored film that carried this playlist's sources
///     but is no longer in the playlist loses those
///     sources, and is deleted only when no source remains.
/// `wasIncremental` is true when any stored film carried
/// this playlist's sources before the refresh — i.e. this
/// was not the playlist's first load.
///
/// Duplicates across chunk boundaries: a film listed twice
/// in the playlist lands in two chunks. The second chunk's
/// entry must *union* its sources with the ones the first
/// chunk already stored — replacing this playlist's
/// sources, as a first sighting does, would drop the first
/// chunk's sources for that film.
///
/// The stored reads are bulk and chunk-scoped (B.8.6,
/// M11d scale fix): prepare() reads keys only, and each
/// chunk fetches its own films and sources by indexed
/// IN queries. No whole-catalog models, no per-entry
/// fetches, and a fresh context per chunk so inserts
/// are not retained for the whole panel.
actor FilmIngestSession {
    let slug: String
    private let container: ModelContainer
    /// Replaced per chunk — see ChannelIngestSession.
    private var context: ModelContext
    private var byKey: [String: FilmV2] = [:]
    /// Film keys that carried this playlist's sources
    /// before the refresh — prepare()'s bulk slug fetch;
    /// finish()'s stale candidates come from here.
    /// Hashes, not keys (KeyHashV2): a million Strings
    /// here and a million in seen was a quarter of the
    /// TV's memory before the payload.
    private var slugFilmHashes = Set<UInt64>()
    /// Full source lists for films this session has read or
    /// written, keyed by film key.
    private var sourcesByKey: [String: [FilmSourceV2]] = [:]
    private var seen = Set<UInt64>()
    private(set) var added = 0
    private(set) var updated = 0
    private(set) var removed = 0
    private(set) var processed = 0
    private(set) var wasIncremental = false
    private var sawMainThread = false

    init(slug: String, container: ModelContainer) {
        self.slug = slug
        self.container = container
        self.context = ModelContext(container)
    }

    private func noteExecutor() {
        if Thread.isMainThread { sawMainThread = true }
    }

    var counts: IngestDiffCounts {
        IngestDiffCounts(added: added, updated: updated, removed: removed,
                         wasIncremental: wasIncremental, ranOnMainThread: sawMainThread)
    }

    /// This session's counters for the load checkpoint
    /// (IngestCheckpointV2).
    func checkpointState(storedAtStart: Int?) -> IngestSessionCheckpointV2 {
        IngestSessionCheckpointV2(
            added: added, updated: updated, processed: processed,
            wasIncremental: wasIncremental, storedAtStart: storedAtStart)
    }

    /// Pick up an interrupted load (IngestCheckpointV2):
    /// the keys its committed chunks saw — without them
    /// finish() would delete those very rows, and a
    /// cross-chunk duplicate would read as a first
    /// sighting — and its counters, so the report
    /// describes the whole load. Call after prepare():
    /// the stored keys are read fresh (they include the
    /// committed chunks, which is exactly what the diff
    /// wants), only the load's own memory is restored.
    func restore(seenKeys: Set<String>, seenHashes: Set<UInt64> = [],
                 state: IngestSessionCheckpointV2) {
        noteExecutor()
        seen = seenHashes.union(seenKeys.map(KeyHashV2.hash))
        added = state.added
        updated = state.updated
        processed = state.processed
        if let was = state.wasIncremental { wasIncremental = was }
    }

    /// Keys only (M11d scale fix — this used to fetch
    /// EVERY FilmV2 in the store as models, plus this
    /// playlist's source records whole, which on a
    /// partially-loaded 1.2-million-entry panel is the
    /// freeze Eric photographed). What prepare actually
    /// needs is which film keys carried this playlist's
    /// sources; films and sources are fetched per chunk,
    /// for the chunk's keys.
    func prepare() -> Int {
        noteExecutor()
        let slug = slug
        var descriptor = FetchDescriptor<FilmSourceV2>(
            predicate: #Predicate { $0.sourceSlug == slug })
        descriptor.propertiesToFetch = [\.filmKey]
        // Paged, a fresh context per page: one fetch of a
        // million light models in one context was its own
        // spike, before the set it built.
        slugFilmHashes = []
        var offset = 0
        while true {
            var page = descriptor
            page.fetchLimit = 50_000
            page.fetchOffset = offset
            let keys: [String] = autoreleasepool {
                let pageContext = ModelContext(container)
                return ((try? pageContext.fetch(page)) ?? []).map(\.filmKey)
            }
            if keys.isEmpty { break }
            for key in keys { slugFilmHashes.insert(KeyHashV2.hash(key)) }
            offset += keys.count
            if keys.count < 50_000 { break }
        }
        wasIncremental = !slugFilmHashes.isEmpty
        return slugFilmHashes.count
    }

    /// This chunk's existing films and their full source
    /// lists, bulk IN fetches over indexed keys. A film
    /// can exist from another source, so every chunk key
    /// is asked — but only the chunk's.
    private func loadChunkRows(keys: [String]) {
        byKey = [:]
        sourcesByKey = [:]
        for start in stride(from: 0, to: keys.count, by: 1_000) {
            let chunk = Array(keys[start..<min(start + 1_000, keys.count)])
            for row in (try? context.fetch(FetchDescriptor<FilmV2>(
                predicate: #Predicate { chunk.contains($0.key) }))) ?? [] {
                byKey[row.key] = row
                sourcesByKey[row.key] = []
            }
            let existing = chunk.filter { byKey[$0] != nil }
            guard !existing.isEmpty else { continue }
            for row in (try? context.fetch(FetchDescriptor<FilmSourceV2>(
                predicate: #Predicate { existing.contains($0.filmKey) }))) ?? [] {
                sourcesByKey[row.filmKey, default: []].append(row)
            }
        }
        for key in sourcesByKey.keys {
            sourcesByKey[key]?.sort { ($0.rank, $0.url) < ($1.rank, $1.url) }
        }
    }

    /// A film's stored sources, in (rank, url) order — the
    /// deterministic order the primary pick and the change
    /// comparison both use. One indexed fetch per film,
    /// cached for the session.
    private func sources(for filmKey: String) -> [FilmSourceV2] {
        if let cached = sourcesByKey[filmKey] { return cached }
        let rows = ((try? context.fetch(FetchDescriptor<FilmSourceV2>(
            predicate: #Predicate { $0.filmKey == filmKey }
        ))) ?? []).sorted { ($0.rank, $0.url) < ($1.rank, $1.url) }
        sourcesByKey[filmKey] = rows
        return rows
    }

    /// Apply one parsed chunk: insert new titles, merge
    /// sources for stored ones, unioning duplicates across
    /// chunks.
    func applyChunk(_ parsed: [ParsedFilmV2]) async throws {
        noteExecutor()
        context = ModelContext(container)
        loadChunkRows(keys: parsed.map(\.key))
        for start in stride(from: 0, to: parsed.count, by: IngestConstants.batchSize) {
            try Task.checkCancellation()
            let end = min(start + IngestConstants.batchSize, parsed.count)
            for entry in parsed[start..<end] {
                let firstSight = seen.insert(KeyHashV2.hash(entry.key)).inserted
                if let existing = byKey[entry.key] {
                    if mergeSlugSources(existing, entry, replaceSlugSources: firstSight) {
                        updated += 1
                    }
                } else {
                    let film = makeFilm(entry)
                    context.insert(film)
                    var rows: [FilmSourceV2] = []
                    for source in entry.sources {
                        let row = makeSource(filmKey: entry.key, source)
                        context.insert(row)
                        rows.append(row)
                    }
                    sourcesByKey[entry.key] = rows.sorted { ($0.rank, $0.url) < ($1.rank, $1.url) }
                    byKey[entry.key] = film
                    added += 1
                }
            }
            processed += end - start
            try context.save()
            await Task.yield()
        }
    }

    /// Stored films that carried this playlist's sources
    /// but are no longer in it: drop those source records.
    /// A film with no sources left is deleted (with the
    /// dropped records); one that keeps another playlist's
    /// source survives, with its primary and roll-ups
    /// recomputed. Call only after every chunk has been
    /// applied (see ChannelIngestSession).
    func finish() async throws -> IngestDiffCounts {
        noteExecutor()
        // Exact stale keys, re-read from the store in
        // pages: hashes decide who is a candidate, only
        // a real key is ever deleted, and the array held
        // is the stale set itself, not the catalog.
        var staleKeys: [String] = []
        if !slugFilmHashes.subtracting(seen).isEmpty {
            let slug = slug
            var descriptor = FetchDescriptor<FilmSourceV2>(
                predicate: #Predicate { $0.sourceSlug == slug })
            descriptor.propertiesToFetch = [\.filmKey]
            var found = Set<UInt64>()
            var offset = 0
            while true {
                var page = descriptor
                page.fetchLimit = 50_000
                page.fetchOffset = offset
                let keys: [String] = autoreleasepool {
                    let pageContext = ModelContext(container)
                    return ((try? pageContext.fetch(page)) ?? []).map(\.filmKey)
                }
                if keys.isEmpty { break }
                for key in keys {
                    let hash = KeyHashV2.hash(key)
                    if slugFilmHashes.contains(hash), !seen.contains(hash),
                       found.insert(hash).inserted {
                        staleKeys.append(key)
                    }
                }
                offset += keys.count
                if keys.count < 50_000 { break }
            }
            staleKeys.sort()
        }
        for start in stride(from: 0, to: staleKeys.count, by: IngestConstants.batchSize) {
            try Task.checkCancellation()
            context = ModelContext(container)
            loadChunkRows(keys: Array(staleKeys[
                start..<min(start + IngestConstants.batchSize, staleKeys.count)]))
            let end = min(start + IngestConstants.batchSize, staleKeys.count)
            for key in staleKeys[start..<end] {
                guard let film = byKey[key] else { continue }
                let all = sources(for: key)
                let dropped = all.filter { $0.sourceSlug == slug }
                let remaining = all.filter { $0.sourceSlug != slug }
                for row in dropped {
                    context.delete(row)
                }
                if remaining.isEmpty {
                    SeriesGroupingStateV2.noteAffectedShows([film.showKey])
                    context.delete(film)
                    byKey[key] = nil
                    sourcesByKey[key] = nil
                    removed += 1
                } else {
                    sourcesByKey[key] = remaining
                    recomputeRollUps(film, sources: remaining)
                    film.fetchedAt = Date()
                    updated += 1
                }
            }
            try context.save()
            await Task.yield()
        }
        return counts
    }

    // MARK: Row construction / merge

    private func makeSource(filmKey: String, _ source: ParsedFilmSourceV2) -> FilmSourceV2 {
        FilmSourceV2(
            filmKey: filmKey, url: source.url, format: source.format,
            sourceSlug: source.sourceSlug, posterURL: source.posterURL,
            durationSec: source.durationSec, userAgent: source.userAgent,
            referer: source.referer, rank: source.rank, engineRaw: source.engineRaw)
    }

    private func makeFilm(_ entry: ParsedFilmV2) -> FilmV2 {
        let sources = entry.sources
        let best = sources.first
        let film = FilmV2(
            key: entry.key,
            title: entry.title,
            year: entry.year,
            group: entry.group,
            durationSec: entry.durationSec,
            posterURL: entry.posterURL,
            kind: FilmKindV2.kind(title: entry.title, group: entry.group,
                                  sourceURLs: sources.map(\.url)),
            genreKeys: IngestProjection.paddedKeys(entry.genres),
            nameSearch: entry.title.lowercased(),
            isPlayable: IngestProjection.filmIsPlayable(engineRaws: sources.map(\.engineRaw)),
            isWebmOnly: IngestProjection.filmIsWebmOnly(formats: sources.map(\.format)),
            primaryURL: best?.url ?? "",
            primaryFormat: best?.format ?? ""
        )
        // Series identity at ingest (Dec 10, 2026); the
        // row stays seriesStamped == false so the boundary
        // reconcile does the show bookkeeping and picks
        // the card - ingest never guesses at other rows.
        // Until that reconcile, a grouped episode is not
        // a card of its own.
        SeriesGroupingLogicV2.applyIdentity(to: film)
        if film.isEpisodeRow, SeriesGroupingStateV2.isReady() {
            film.isCatalogCard = false
        }
        film.seriesStamped = film.kind != "tv"
        return film
    }

    /// Recompute a film's stored derived values from its
    /// (full, current) source list: the primary (best
    /// ranked; ties broken by URL so the pick is
    /// deterministic across runs), the playability
    /// roll-ups, and the kind — classified from ALL the
    /// film's source URLs, never just this playlist's, so a
    /// merge can move a film between Movies and TV when the
    /// strongest signal arrives with another source.
    private func recomputeRollUps(_ film: FilmV2, sources: [FilmSourceV2]) {
        let ordered = sources.sorted { ($0.rank, $0.url) < ($1.rank, $1.url) }
        let best = ordered.first
        film.primaryURL = best?.url ?? ""
        film.primaryFormat = best?.format ?? ""
        film.isPlayable = IngestProjection.filmIsPlayable(engineRaws: sources.map(\.engineRaw))
        film.isWebmOnly = IngestProjection.filmIsWebmOnly(formats: sources.map(\.format))
        let beforeKind = film.kind
        let beforeShowKey = film.showKey
        film.kind = FilmKindV2.kind(title: film.title, group: film.group,
                                    sourceURLs: sources.map(\.url))
        if film.kind != beforeKind {
            // A reclassification re-stamps identity and owes
            // bookkeeping; the show it left is recounted.
            SeriesGroupingStateV2.noteAffectedShows([beforeShowKey])
            SeriesGroupingLogicV2.applyIdentity(to: film)
            if film.isEpisodeRow, SeriesGroupingStateV2.isReady() {
                film.isCatalogCard = false
            }
            film.seriesStamped = film.kind != "tv"
        }
        if let best, !best.posterURL.isEmpty {
            film.posterURL = best.posterURL
        }
        if film.durationSec == 0, let best {
            film.durationSec = best.durationSec
        }
    }

    /// Merge one parsed entry into a stored film: replace
    /// (first sighting) or union (cross-chunk duplicate)
    /// this playlist's sources, keep every other playlist's,
    /// union the genres, follow the group label. Returns
    /// true when anything on the film or its source records
    /// changed — an unchanged film is left exactly alone,
    /// fetchedAt included (the diff-identity rule).
    private func mergeSlugSources(
        _ film: FilmV2,
        _ entry: ParsedFilmV2,
        replaceSlugSources: Bool
    ) -> Bool {
        let existing = sources(for: film.key)
        // The desired source set, as values: this playlist's
        // part comes from the entry; the rest is what is
        // stored (kept verbatim on a union, kept minus this
        // slug on a replace).
        var desired: [ParsedFilmSourceV2] = existing
            .filter { !(replaceSlugSources && $0.sourceSlug == slug) }
            .map { row in
                ParsedFilmSourceV2(
                    url: row.url, format: row.format, sourceSlug: row.sourceSlug,
                    posterURL: row.posterURL, durationSec: row.durationSec,
                    userAgent: row.userAgent, referer: row.referer)
            }
        for source in entry.sources where !desired.contains(where: { $0.url == source.url }) {
            desired.append(source)
        }

        var changed = false
        // Records: delete what is no longer desired, insert
        // what is new, update what persists with new values.
        let desiredByURL = Dictionary(uniqueKeysWithValues: desired.map { ($0.url, $0) })
        var kept: [FilmSourceV2] = []
        for row in existing {
            guard let want = desiredByURL[row.url] else {
                context.delete(row)
                changed = true
                continue
            }
            if row.format != want.format || row.sourceSlug != want.sourceSlug
                || row.posterURL != want.posterURL || row.durationSec != want.durationSec
                || row.userAgent != want.userAgent || row.referer != want.referer
                || row.rank != want.rank || row.engineRaw != want.engineRaw {
                row.format = want.format
                row.sourceSlug = want.sourceSlug
                row.posterURL = want.posterURL
                row.durationSec = want.durationSec
                row.userAgent = want.userAgent
                row.referer = want.referer
                row.rank = want.rank
                row.engineRaw = want.engineRaw
                changed = true
            }
            kept.append(row)
        }
        let existingURLs = Set(existing.map(\.url))
        for source in desired where !existingURLs.contains(source.url) {
            let row = makeSource(filmKey: film.key, source)
            context.insert(row)
            kept.append(row)
            changed = true
        }
        if changed {
            sourcesByKey[film.key] = kept.sorted { ($0.rank, $0.url) < ($1.rank, $1.url) }
        }

        // Film fields: group follows the playlist, genres
        // union (never clobbered — a TMDB-enriched film
        // keeps its enriched genres), derived values
        // recompute from the merged source list.
        let unionedGenres = IngestProjection.paddedKeys(
            Set(IngestProjection.keys(in: film.genreKeys)).union(entry.genres).sorted())
        if film.group != entry.group || film.genreKeys != unionedGenres {
            film.group = entry.group
            film.genreKeys = unionedGenres
            changed = true
        }
        let beforeKind = film.kind
        let beforePlayable = film.isPlayable
        let beforeWebmOnly = film.isWebmOnly
        let beforePrimaryURL = film.primaryURL
        let beforePrimaryFormat = film.primaryFormat
        let beforePosterURL = film.posterURL
        let beforeDurationSec = film.durationSec
        recomputeRollUps(film, sources: sourcesByKey[film.key] ?? kept)
        if film.kind != beforeKind || film.isPlayable != beforePlayable
            || film.isWebmOnly != beforeWebmOnly
            || film.primaryURL != beforePrimaryURL
            || film.primaryFormat != beforePrimaryFormat
            || film.posterURL != beforePosterURL
            || film.durationSec != beforeDurationSec {
            changed = true
        }
        guard changed else { return false }
        film.fetchedAt = Date()
        return true
    }
}

/// One progress report from a playlist refresh: the
/// phase, and in the reading phase the entries the
/// chunker has consumed of the entries the file holds.
/// Both numbers are byproducts of the work itself —
/// the total is one scan of the fetched text, the
/// running count is the chunks already applied — so
/// displaying progress never recounts the catalog.
struct IngestProgressV2: Equatable, Sendable {
    var phase: SourceLoadPhaseV2
    var entriesDone: Int = 0
    /// Entries in the chunk being read right now, not yet
    /// committed — reported before the chunk parses, so
    /// a load whose first chunk legitimately takes time
    /// says what it is doing instead of sitting at an
    /// unexplained 0 (Eric, Dec 10: "now we are sitting
    /// at 0 / 1,200,000 loaded"). entriesDone only ever
    /// counts committed chunks.
    var entriesInFlight: Int = 0
    var entriesTotal: Int = 0
    var storedChannelsAtStart: Int? = nil
    var storedFilmsAtStart: Int? = nil
    /// Favourite channels the favourites-first pass
    /// committed (FavoritesFirstV2) — reported the moment
    /// that commit lands, which is the runner's cue to
    /// rebuild the grids at once instead of at the first
    /// 100,000-entry boundary, and carried on every later
    /// report so the label never un-says it.
    var favoritesStored: Int = 0
}

nonisolated enum IngestProgressLogicV2 {
    /// Entries in playlist text: `#EXTINF:` lines, the
    /// same marker the chunker counts, found in one
    /// byte scan (a 103,000-entry file is tens of
    /// megabytes; splitting it into lines to count
    /// would be the memory spike the chunking exists
    /// to avoid).
    nonisolated static func entryCount(in text: String) -> Int {
        // Foundation's byte search, not a Swift loop:
        // this runs in Debug builds too, and a
        // byte-at-a-time scan of tens of megabytes
        // unoptimised would be seconds of the load it
        // is supposed to be reporting.
        let data = Data(text.utf8)
        let marker = Data("#EXTINF:".utf8)
        var count = 0
        var start = 0
        while start < data.count,
              let found = data.range(of: marker, in: start..<data.count) {
            count += 1
            start = found.upperBound
        }
        return count
    }
}

// MARK: - The service

/// Playlist refresh for the v2 store: parse + diff,
/// single-flight per slug (B.3.4). A second caller for a
/// slug already in flight joins the running refresh and
/// awaits its report instead of starting a second parse +
/// ingest of the same huge playlist — in v1, that second
/// start cancelled the first mid-parse and stacked parses
/// on top of each other. Only the job itself clears its
/// registry entry (token-checked, in its own defer), so an
/// entry never outlives the job and a newer job is never
/// wiped by an older one's cleanup. A caller that stops
/// waiting (its view goes away) only abandons the wait —
/// the refresh keeps going; cancelling the job's task is
/// what stops it, at the parsers' next cancellation check
/// or the sessions' next batch.
/// The refresh read a playlist and got no usable
/// entries out of it. Never a success, never a wipe.
struct IngestEmptyError: LocalizedError {
    var entriesTotal: Int
    /// Counts-only shape of the failure (see
    /// IngestParseDiagnosticsV2), when the refresh had
    /// a first chunk to measure. The plain line stays
    /// first; this is what lets the next parser
    /// regression name itself in a screenshot.
    var diagnostics: String = ""
    var errorDescription: String? {
        let plain = entriesTotal == 0
            ? "The playlist came back empty (no entries) — nothing was changed. The panel may be rate-limiting, or the address/sign-in now points somewhere empty; try Refresh again."
            : "The playlist held \(entriesTotal.formatted()) entries but none could be read as channels or titles — nothing was changed."
        return diagnostics.isEmpty ? plain : plain + " " + diagnostics
    }
}

/// One playlist's bookkeeping, for IngestService's
/// unmarked-interruption detection.
nonisolated struct UnmarkedCheckV2: Sendable {
    var slug: String
    var isLive: Bool
    var isVod: Bool
    var lastFetchedAt: Date?
    var lastFetchError: String?
}

actor IngestService {
    private let container: ModelContainer
    let probe = ExecutorProbe()
    private var inFlight: [String: (task: Task<IngestReport, Error>, token: UUID)] = [:]

    /// Entries per chunk; the production constant, with a
    /// test seam so interruption tests can cut a synthetic
    /// playlist into chunks without 5,000-entry fixtures.
    private let entriesPerChunk: Int

    init(container: ModelContainer,
         entriesPerChunk: Int = IngestConstants.entriesPerChunk) {
        self.container = container
        self.entriesPerChunk = entriesPerChunk
    }

    /// Refresh one playlist from its already-fetched text.
    /// Channels are parsed when the kind feeds the Guide,
    /// films when it feeds On Demand; a `both` playlist
    /// splits its entries by URL (see EntryClassifierV2).
    func refresh(
        input: IngestPlaylistInput, text: String,
        checkpoint: IngestCheckpointPlanV2? = nil,
        progress: (@Sendable (IngestProgressV2) -> Void)? = nil
    ) async throws -> IngestReport {
        try await refresh(
            input: input, payload: .text(text),
            checkpoint: checkpoint, progress: progress)
    }

    /// Refresh from the payload FILE - the production
    /// path since the Dec 10, 2026 jetsam. The file is
    /// the checkpoint's own payload; it is counted,
    /// scanned and chunked in windows and never exists
    /// whole in memory.
    func refresh(
        input: IngestPlaylistInput, fileURL: URL,
        checkpoint: IngestCheckpointPlanV2? = nil,
        progress: (@Sendable (IngestProgressV2) -> Void)? = nil
    ) async throws -> IngestReport {
        try await refresh(
            input: input, payload: .file(fileURL),
            checkpoint: checkpoint, progress: progress)
    }

    /// Text is the test seam (small fixtures, direct
    /// service tests); file is production. One refresh
    /// below either way, so the two cannot drift.
    nonisolated enum PayloadV2: Sendable {
        case text(String)
        case file(URL)
    }

    private func refresh(
        input: IngestPlaylistInput, payload: PayloadV2,
        checkpoint: IngestCheckpointPlanV2? = nil,
        progress: (@Sendable (IngestProgressV2) -> Void)? = nil
    ) async throws -> IngestReport {
        if let running = inFlight[input.slug] {
            if !running.task.isCancelled {
                // Joiner: wait for the owner's result. If
                // this caller is cancelled, only the wait
                // ends.
                return try await running.task.value
            }
            // Cancelled but still unwinding (Dec 10, 2026):
            // this used to fall through and start a SECOND
            // runRefresh for the slug beside it — actor
            // reentrancy made that two interleaved loads
            // reporting one slug's counts, the banner
            // jumping between them, each writing the same
            // checkpoint files. Wait for the old job to
            // actually finish (its next chunk boundary),
            // then start clean. Its result is the old
            // caller's, not this one's.
            _ = try? await running.task.value
            if inFlight[input.slug]?.token == running.token {
                inFlight[input.slug] = nil
            }
            try Task.checkCancellation()
            // A caller that arrived during the wait may
            // have started the slug already.
            if let again = inFlight[input.slug],
               !again.task.isCancelled {
                return try await again.task.value
            }
        }
        let token = UUID()
        let container = container
        let job = Task<IngestReport, Error> { [weak self] in
            defer {
                Task { [weak self] in
                    await self?.clearInFlight(slug: input.slug, token: token)
                }
            }
            guard let self else { throw CancellationError() }
            return try await self.runRefresh(
                input: input, payload: payload, container: container,
                checkpoint: checkpoint, progress: progress)
        }
        inFlight[input.slug] = (task: job, token: token)
        // The OWNER's cancellation cancels the job (M11d:
        // awaiting job.value alone meant Cancel only
        // abandoned the wait while a 1.2-million-entry
        // ingest kept the store and the CPU). A joiner
        // above still only abandons its wait. Chunks
        // already committed stay; the next run diffs
        // against their keys and resumes.
        return try await withTaskCancellationHandler {
            try await job.value
        } onCancel: {
            job.cancel()
        }
    }

    /// What a pre-checkpoint build left mid-load, from the
    /// only evidence on disk. Eric, Dec 10, 2026: "I just
    /// hit it, I quit and came back, then we stopped
    /// loading channels" — his store has no marker, and
    /// the new build must heal it, not just future quits.
    ///
    /// Two shapes are proof, and only these two are acted
    /// on:
    ///   - never stamped loaded, yet rows are stored, and
    ///     no failure was recorded: a first load died
    ///     between chunks (the stamp is written only on
    ///     success; a recorded error means the load ENDED,
    ///     badly, and retrying it is the user's call);
    ///   - stamped loaded, yet CHANNEL rows were written
    ///     well after that stamp: channel fetchedAt is
    ///     touched by ingest alone (new or changed rows),
    ///     so a refresh wrote chunks and never reached its
    ///     success stamp. Film fetchedAt cannot testify —
    ///     dedupe restamps survivors after every load — so
    ///     a stamped film-only playlist, and a refresh
    ///     whose committed chunks happened to be unchanged
    ///     (the diff leaves unchanged rows exactly alone),
    ///     leave no evidence and are not guessed at; their
    ///     Refresh button works as it always did.
    ///
    /// Indexed COUNTs per playlist, in this actor; no rows
    /// are fetched.
    func unmarkedInterruptions(
        _ checks: [UnmarkedCheckV2]
    ) -> [(slug: String, channels: Int, filmSources: Int)] {
        probe.record()
        let context = ModelContext(container)
        var found: [(slug: String, channels: Int, filmSources: Int)] = []
        for check in checks where check.lastFetchError == nil {
            let slug = check.slug
            let channels = check.isLive
                ? ((try? context.fetchCount(FetchDescriptor<ChannelV2>(
                    predicate: #Predicate { $0.playlistSlug == slug }))) ?? 0)
                : 0
            let films = check.isVod
                ? ((try? context.fetchCount(FetchDescriptor<FilmSourceV2>(
                    predicate: #Predicate { $0.sourceSlug == slug }))) ?? 0)
                : 0
            if check.lastFetchedAt == nil {
                if channels + films > 0 {
                    found.append((slug, channels, films))
                }
            } else if let stamp = check.lastFetchedAt, check.isLive {
                // A minute of slack: rows written by the
                // successful load all precede its stamp, but
                // clock and save ordering owe nobody a
                // second-exact alibi.
                let cutoff = stamp.addingTimeInterval(60)
                let newer = (try? context.fetchCount(FetchDescriptor<ChannelV2>(
                    predicate: #Predicate {
                        $0.playlistSlug == slug && $0.fetchedAt > cutoff
                    }))) ?? 0
                if newer > 0 {
                    found.append((slug, channels, films))
                }
            }
        }
        return found
    }

    private func clearInFlight(slug: String, token: UUID) {
        if inFlight[slug]?.token == token {
            inFlight[slug] = nil
        }
    }

    /// This playlist's stars, as values. Every profile's
    /// (Dec 11, 2026): the catalog is shared, and a
    /// channel somebody starred should land early whoever
    /// is watching - de-duplicated by channel, since two
    /// profiles starring one channel is one needle, not
    /// two. Read on this actor at load time, as the stars
    /// stand when the payload lands.
    private func favoriteRefs(slug: String) -> [FavoriteChannelRefV2] {
        probe.record()
        let context = ModelContext(container)
        let rows = (try? context.fetch(FetchDescriptor<FavoriteV2>())) ?? []
        var seen = Set<String>()
        let refs = rows.compactMap { row -> FavoriteChannelRefV2? in
            let channel = row.contentKey.isEmpty ? row.key : row.contentKey
            guard seen.insert(channel).inserted else { return nil }
            return FavoriteChannelRefV2(
                key: channel, name: row.name, tvgId: row.tvgId)
        }
        return FavoritesScopeV2.favorites(refs, forSlug: slug)
    }

    private func runRefresh(
        input: IngestPlaylistInput,
        payload: PayloadV2,
        container: ModelContainer,
        checkpoint: IngestCheckpointPlanV2? = nil,
        progress: (@Sendable (IngestProgressV2) -> Void)? = nil
    ) async throws -> IngestReport {
        probe.record()
        let isLive = input.kind.isLive
        let isVod = input.kind.isVod
        let isBoth = input.kind == .both
        // The checkpoint (IngestCheckpointV2), when the
        // caller runs a load lifecycle: a fresh download is
        // kept for a possible resume BEFORE any chunk is
        // parsed (this actor's executor, never the main
        // thread — the payload can be hundreds of
        // megabytes), and a resumed load trusts the
        // marker's total instead of re-scanning the file it
        // already counted.
        var plan = checkpoint
        let resumed = plan?.resumed == true
        let markerTotal = plan?.marker.entriesTotal ?? 0
        let entriesTotal = resumed && markerTotal > 0
            ? markerTotal
            : payload.entryCount
        if var current = plan, !resumed {
            current.marker.entriesTotal = entriesTotal
            current.marker.entriesDone = 0
            current.marker.byteOffset = 0
            current.marker.seenBytes = 0
            current.marker.fetchedAt = Date()
            current.marker.payloadBytes = payload.byteCount
            // A fresh payload owes a fresh favourites pass,
            // whatever an earlier life's marker claimed.
            current.marker.favoritesFirstDone = nil
            // A file payload already IS the checkpoint file
            // (downloaded there); only the text seam writes.
            // The old 768 MB keep-cap is gone with the copy
            // it protected: the file must exist to parse at
            // all, and it is deleted when the load lands.
            switch payload {
            case .text(let text):
                current.marker.hasPayload = current.store.writePayload(
                    slug: input.slug, text: text)
            case .file:
                current.store.clearSeen(slug: input.slug)
                current.marker.hasPayload = true
            }
            current.marker.phase = "preparing"
            current.store.save(current.marker)
            plan = current
        }
        progress?(IngestProgressV2(
            phase: .preparing,
            entriesDone: resumed ? (plan?.marker.entriesDone ?? 0) : 0,
            entriesTotal: entriesTotal))

        // The sessions read stored KEYS once, up front,
        // on their own background contexts, and apply one
        // parsed chunk at a time. Nothing is written before
        // the first chunk is parsed, so a playlist that
        // parses to nothing leaves the stored rows untouched
        // until finish() — and a cancelled refresh keeps
        // whatever it already stored (the next refresh
        // finishes the job).
        let channelSession = isLive
            ? ChannelIngestSession(slug: input.slug, container: container)
            : nil
        var storedChannels: Int? = nil
        if let channelSession { storedChannels = await channelSession.prepare() }
        let filmSession = isVod
            ? FilmIngestSession(slug: input.slug, container: container)
            : nil
        var storedFilms: Int? = nil
        if let filmSession { storedFilms = await filmSession.prepare() }
        if resumed, let plan {
            // The load's own memory, restored over the fresh
            // stored-key reads (see the sessions' restore).
            // The "already stored" counts are the original
            // load's, not today's partial catalog's.
            await channelSession?.restore(
                seenKeys: plan.seenChannelKeys, state: plan.marker.channels)
            await filmSession?.restore(
                seenKeys: plan.seenFilmKeys,
                seenHashes: plan.seenFilmHashes, state: plan.marker.films)
            storedChannels = plan.marker.channels.storedAtStart ?? storedChannels
            storedFilms = plan.marker.films.storedAtStart ?? storedFilms
        }

        var entriesDone = resumed ? (plan?.marker.entriesDone ?? 0) : 0
        var favoritesStored = 0
        // FAVOURITES FIRST (FavoritesFirstV2, Eric Dec 10:
        // "favorites first everywhere"): the stars are found
        // in the payload's bytes and committed before the
        // first general chunk, so a refresh's new addresses
        // for the channels the user actually watches are
        // playable while the other 1.2 million entries chew
        // — and a load into a cleared store shows them in
        // seconds instead of whenever the panel happened to
        // list them. The general chunks below still apply
        // every entry, favourites included (the safety rule
        // in FavoritesFirstV2): this pass buys order, never
        // at the catalog's expense.
        //
        // With the checkpoint, in the checkpoint's own order
        // — rows commit, seen keys append, marker moves —
        // and neither the byte offset nor the entry count
        // moves, because no chunk has been consumed. A kill
        // before the marker resumes with the pass unrun and
        // re-runs it over rows already there (a diff, so a
        // no-op); a kill after it resumes with the keys in
        // the seen file, which is also what keeps finish()
        // from ever deleting a favourite this pass wrote.
        // A marker from a pre-favourites build has no such
        // flag, so its resume runs the pass over the kept
        // payload before its next chunk: a star its
        // committed chunks already wrote only merges the
        // origins of its later listings early. No stars, no
        // phase, no scan — the star table is user-scale and
        // the check is the whole cost.
        if let channelSession, plan?.marker.favoritesFirstDone != true {
            let favorites = favoriteRefs(slug: input.slug)
            if !favorites.isEmpty {
                progress?(IngestProgressV2(
                    phase: .favoritesFirst,
                    entriesDone: min(entriesDone, entriesTotal),
                    entriesTotal: entriesTotal,
                    storedChannelsAtStart: storedChannels,
                    storedFilmsAtStart: storedFilms))
                let scan = try payload.favoritesScan(
                    slug: input.slug, favorites: favorites, probe: probe)
                var parsed: [ParsedChannelV2] = []
                if !scan.text.isEmpty {
                    let wanted = Set(favorites.map(\.key))
                    // The ordinary parser over the extracted
                    // listings, liveOnly and all: a `both`
                    // playlist's film listing under a star's
                    // line is still a film, and lands in its
                    // chunk. The key filter is the belt to the
                    // scan's braces.
                    parsed = try ChannelParserV2.parseThrowing(
                        text: scan.text, input: input, liveOnly: isBoth,
                        probe: probe
                    ).filter { wanted.contains($0.key) }
                }
                if !parsed.isEmpty {
                    try await channelSession.applyChunk(
                        parsed, countsTowardTotal: false)
                    favoritesStored = parsed.count
                }
                if checkpoint?.favoritesInterruption == .beforeCheckpoint {
                    throw CancellationError()
                }
                if var current = plan, !Task.isCancelled {
                    var keysLanded = true
                    if current.marker.hasPayload, !parsed.isEmpty {
                        if let seenBytes = current.store.appendSeen(
                            slug: input.slug,
                            channelKeys: parsed.map(\.key), filmKeys: []) {
                            current.marker.seenBytes = seenBytes
                        } else {
                            keysLanded = false
                        }
                    }
                    guard keysLanded else {
                        // Dec 10, 2026: this used to set the
                        // plan nil and run the whole load
                        // uncheckpointed under a marker frozen
                        // at 0. Stop plainly instead.
                        throw IngestCheckpointError(
                            entriesDone: entriesDone)
                    }
                    current.marker.favoritesFirstDone = true
                    current.marker.phase = "favoritesFirst"
                    current.marker.channels = await channelSession
                        .checkpointState(storedAtStart: storedChannels)
                    guard current.store.save(current.marker) else {
                        throw IngestCheckpointError(
                            entriesDone: entriesDone)
                    }
                    plan = current
                }
                if checkpoint?.favoritesInterruption == .afterCheckpoint {
                    throw CancellationError()
                }
                if favoritesStored > 0 {
                    // The commit the grids rebuild on, at once
                    // (see the runner): favourites usable now,
                    // not at the first visibility boundary.
                    progress?(IngestProgressV2(
                        phase: .favoritesFirst,
                        entriesDone: min(entriesDone, entriesTotal),
                        entriesTotal: entriesTotal,
                        storedChannelsAtStart: storedChannels,
                        storedFilmsAtStart: storedFilms,
                        favoritesStored: favoritesStored))
                }
            }
        }

        // The parse runs here, in the refresh's own task —
        // off the main thread, and its cancellation checks
        // see the refresh's own cancellation (a detached
        // parse task would not; that was one of v1's
        // stacked-parse bugs). "Off the main thread by the
        // actor's executor" is what this comment used to
        // claim, and Eric's Dec 10 trace proved it false:
        // under default MainActor isolation the unannotated
        // chunker and parsers were MainActor-isolated, so
        // this actor hopped to main for every chunk (a
        // 90.2 s severe hang in the first one). The parsing
        // types are nonisolated now, and the probe rides
        // into each parse so the probe tests would catch a
        // regression where it happens, not at the door.
        let chunker = payload.chunkSource(
            maxEntries: entriesPerChunk,
            startOffset: resumed ? (plan?.marker.byteOffset ?? 0) : 0)
        // Held only so an all-empty parse can name its
        // own shape (see IngestParseDiagnosticsV2): one
        // chunk, a few thousand entries, dropped with
        // the refresh.
        var firstChunk: (text: String, entries: Int)? = nil
        progress?(IngestProgressV2(phase: .reading,
                                   entriesDone: min(entriesDone, entriesTotal),
                                   entriesTotal: entriesTotal,
                                   storedChannelsAtStart: storedChannels,
                                   storedFilmsAtStart: storedFilms,
                                   favoritesStored: favoritesStored))
        while let chunkText = chunker.next() {
            try Task.checkCancellation()
            // Say what this chunk holds BEFORE parsing it:
            // the committed count must not sit unexplained
            // while a chunk is being read.
            let chunkEntries = IngestProgressLogicV2.entryCount(in: chunkText)
            if firstChunk == nil { firstChunk = (chunkText, chunkEntries) }
            progress?(IngestProgressV2(
                phase: .reading,
                entriesDone: min(entriesDone, entriesTotal),
                entriesInFlight: chunkEntries,
                entriesTotal: entriesTotal,
                storedChannelsAtStart: storedChannels,
                storedFilmsAtStart: storedFilms,
                favoritesStored: favoritesStored))
            var chunkChannelKeys: [String] = []
            var chunkFilmKeys: [String] = []
            if let channelSession {
                let parsed = try ChannelParserV2.parseThrowing(
                    text: chunkText, input: input, liveOnly: isBoth,
                    probe: probe)
                chunkChannelKeys = parsed.map(\.key)
                try await channelSession.applyChunk(parsed)
            }
            if let filmSession {
                let parsed = try FilmParserV2.parseThrowing(
                    text: chunkText, input: input, excludeHls: isBoth,
                    probe: probe)
                chunkFilmKeys = parsed.map(\.key)
                try await filmSession.applyChunk(parsed)
            }
            // The chunk is committed (each session saves
            // per batch): the count moves by exactly the
            // entries that chunk held, and the centre's
            // publish gate leashes the display.
            entriesDone += chunkEntries
            // Checkpoint AFTER the commit, seen keys before
            // the marker (IngestCheckpointV2's order): a
            // quit or kill from here on resumes at the next
            // chunk. A cancelled load writes nothing more —
            // Cancel is about to clear the checkpoint, and
            // must not race it back into existence. A failed
            // seen append stops checkpointing rather than
            // recording an offset whose keys are not on disk
            // (that checkpoint would delete committed rows
            // at finish()); the marker stays at the last
            // whole chunk, which is still a true resume.
            if var current = plan, !Task.isCancelled {
                var keysLanded = true
                if current.marker.hasPayload {
                    if let seenBytes = current.store.appendSeen(
                        slug: input.slug, channelKeys: chunkChannelKeys,
                        filmKeys: chunkFilmKeys) {
                        current.marker.seenBytes = seenBytes
                    } else {
                        keysLanded = false
                    }
                }
                guard keysLanded else {
                    // Never the silent plan = nil this used
                    // to be (Dec 10, 2026, Eric's "resumed
                    // at 0" loop): chunks kept committing
                    // in memory under a frozen marker, so
                    // no relaunch kept any of it. The load
                    // stops at the last whole checkpoint,
                    // with the reason on the row.
                    throw IngestCheckpointError(
                        entriesDone: entriesDone)
                }
                if keysLanded {
                    current.marker.phase = "reading"
                    current.marker.entriesDone = entriesDone
                    current.marker.byteOffset = chunker.byteOffset
                    if let channelSession {
                        current.marker.channels = await channelSession
                            .checkpointState(storedAtStart: storedChannels)
                    }
                    if let filmSession {
                        current.marker.films = await filmSession
                            .checkpointState(storedAtStart: storedFilms)
                    }
                    guard current.store.save(current.marker) else {
                        throw IngestCheckpointError(
                            entriesDone: entriesDone)
                    }
                    plan = current
                }
            }
            if let stop = checkpoint?.interruptionAfterEntries,
               entriesDone >= stop {
                // The test seam (see the plan): die here, no
                // cleanup, exactly as a kill between chunks.
                throw CancellationError()
            }
            // Pressure pacing (Dec 10, 2026 jetsam): the
            // load is what Eric is waiting on, so no
            // half-speed duty cycle here - but when the
            // footprint is already high on a small-memory
            // device, a beat between chunks lets caches and
            // the store settle instead of the system
            // deciding. Chunks, contexts and buffers are
            // bounded either way; this is the margin.
            if BulkMemoryGuardV2.isLowMemory(),
               let resident = AppMemoryV2.residentBytes(),
               resident > 600 * 1024 * 1024 {
                try? await Task.sleep(for: .milliseconds(300))
            }
            // A load Eric pressed while something plays is
            // never refused (BulkWorkPauseV2's rule), but it
            // breathes between chunks so the stream keeps
            // the cores and the store.
            if BulkWorkPauseV2.isPlaybackPaused {
                try? await Task.sleep(for: .milliseconds(250))
            }
            // No post-chunk report (Dec 10, 2026 — Eric:
            // "it flashes loading 5000 on and off"). The
            // old loop reported every chunk twice, in
            // flight then not, and the publish gate made
            // the "not" visible for a beat at every
            // boundary: a banner strobing its own chunk
            // size. The next chunk's report carries this
            // chunk's committed count the moment it is
            // cut, and one final reading report below
            // closes the phase. Progress within a load
            // only ever moves forward, and says each
            // count once.
        }
        progress?(IngestProgressV2(
            phase: .reading,
            entriesDone: min(entriesDone, entriesTotal),
            entriesTotal: entriesTotal,
            storedChannelsAtStart: storedChannels,
            storedFilmsAtStart: storedFilms,
            favoritesStored: favoritesStored))
        // A playlist that yielded NOTHING must never reach
        // finish(): finish deletes every stored key the
        // refresh did not see, so an empty answer (a panel
        // returning a bare #EXTM3U under load, a sign-in
        // that now resolves somewhere empty, entries the
        // parsers could not use) would wipe the catalog
        // and then be stamped "Loaded" — Eric, Dec 10:
        // "the ui says loaded, but nothing shows up?"
        // The stamp only ever followed a returned ingest,
        // but a returned ingest could be an empty one.
        // Refuse it here, stored rows untouched, with the
        // entry count in the message so the next screenshot
        // says which empty it was.
        let parsedChannels = await channelSession?.processed ?? 0
        let parsedFilms = await filmSession?.processed ?? 0
        guard parsedChannels + parsedFilms > 0 else {
            throw IngestEmptyError(
                entriesTotal: entriesTotal,
                diagnostics: firstChunk.map {
                    IngestParseDiagnosticsV2.summary(
                        text: $0.text, entryMarkers: $0.entries)
                } ?? "")
        }
        if var current = plan, !Task.isCancelled {
            // Killed mid-deletion, the resume finds the
            // offset at the end, the seen keys whole, and
            // finish() simply runs again over what is left.
            current.marker.phase = "finishing"
            current.store.save(current.marker)
            plan = current
        }
        progress?(IngestProgressV2(phase: .finishing,
                                   entriesDone: entriesTotal,
                                   entriesTotal: entriesTotal,
                                   storedChannelsAtStart: storedChannels,
                                   storedFilmsAtStart: storedFilms,
                                   favoritesStored: favoritesStored))

        var report = IngestReport(ranOnMainThread: probe.lastRunOnMainThread ?? true)
        if let channelSession {
            report.channels = try await channelSession.finish()
            report.totalParsed += await channelSession.processed
            report.ranOnMainThread = report.ranOnMainThread || report.channels.ranOnMainThread
        }
        if let filmSession {
            report.films = try await filmSession.finish()
            report.totalParsed += await filmSession.processed
            report.ranOnMainThread = report.ranOnMainThread || report.films.ranOnMainThread
        }
        return report
    }
}

// MARK: - Payload, text or file, one refresh

/// Chunks from either payload shape, one interface for
/// the refresh loop: next chunk text, and the absolute
/// byte offset a checkpoint resumes from.
nonisolated final class PlaylistChunkSourceV2 {
    private var textChunker: PlaylistChunkerV2?
    private let fileChunker: FilePlaylistChunkerV2?

    init(text: String, maxEntries: Int, startOffset: Int) {
        textChunker = PlaylistChunkerV2(
            text: text, maxEntries: maxEntries, startOffset: startOffset)
        fileChunker = nil
    }

    init(fileURL: URL, maxEntries: Int, startOffset: Int) {
        textChunker = nil
        fileChunker = FilePlaylistChunkerV2(
            url: fileURL, maxEntries: maxEntries, startOffset: startOffset)
    }

    var byteOffset: Int {
        fileChunker?.byteOffset ?? textChunker?.byteOffset ?? 0
    }

    func next() -> String? {
        if let fileChunker { return fileChunker.next() }
        return textChunker?.next()
    }
}

nonisolated extension IngestService.PayloadV2 {
    var byteCount: Int {
        switch self {
        case .text(let text): return text.utf8.count
        case .file(let url): return PlaylistFileV2.byteCount(of: url)
        }
    }

    var entryCount: Int {
        switch self {
        case .text(let text):
            return IngestProgressLogicV2.entryCount(in: text)
        case .file(let url):
            return PlaylistFileV2.entryCount(of: url)
        }
    }

    func chunkSource(maxEntries: Int, startOffset: Int)
        -> PlaylistChunkSourceV2 {
        switch self {
        case .text(let text):
            return PlaylistChunkSourceV2(
                text: text, maxEntries: maxEntries, startOffset: startOffset)
        case .file(let url):
            return PlaylistChunkSourceV2(
                fileURL: url, maxEntries: maxEntries, startOffset: startOffset)
        }
    }

    /// The favourites-first byte scan. Over a file it runs
    /// chunk by chunk with the ordinary scan - a first
    /// streaming pass over disk is cheap, the extracted
    /// listings are user-scale, and the general pass still
    /// applies every entry, so a needle cap met per chunk
    /// rather than per file can only change order, never
    /// the catalog.
    func favoritesScan(
        slug: String, favorites: [FavoriteChannelRefV2],
        probe: ExecutorProbe?
    ) throws -> FavoritesFirstScanV2.Result {
        switch self {
        case .text(let text):
            return try FavoritesFirstScanV2.scan(
                text: text, slug: slug, favorites: favorites, probe: probe)
        case .file(let url):
            var combined = FavoritesFirstScanV2.Result()
            let chunker = FilePlaylistChunkerV2(
                url: url, maxEntries: 20_000)
            while let chunk = chunker.next() {
                try Task.checkCancellation()
                let scan = try FavoritesFirstScanV2.scan(
                    text: chunk, slug: slug,
                    favorites: favorites, probe: probe)
                combined.text += scan.text
                combined.entries += scan.entries
                combined.matchedKeys.formUnion(scan.matchedKeys)
                combined.needlesScanned =
                    max(combined.needlesScanned, scan.needlesScanned)
                combined.needlesAbandoned += scan.needlesAbandoned
            }
            return combined
        }
    }
}
