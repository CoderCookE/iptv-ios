// ProjectionBackfill.swift
//
// The stored-projection backfill, OFF the main context.
//
// Why this file exists: the backfill used to be two
// @MainActor statics on PlaylistLoader running on the
// CALLER's context — in practice the view's main context, in
// the same task chain that pages the catalog in. Eric's
// Instruments capture (Dec 8) showed the result: 14.65 s of a
// 17 s main thread inside the FilmCatalog fetch path's stack,
// spent in sqlite3BtreeInsert / index maintenance — the
// backfill's saves. Two compounding faults: (1) it ran on the
// main context at all, and (2) refreshProjection() assigns
// every field unconditionally, so every stale row was dirtied
// and rewritten even when its computed projection already
// matched what was stored.
//
// Now the backfill lives here, on ONE background ModelContext
// per container (the TmdbCacheStore pattern): batched stale-
// row fetches, a true DIFF per row (a field is assigned only
// when its computed value differs from the stored one, and a
// row counts as touched only when something actually
// changed), one save per batch and only when the batch
// touched something, cancellation honoured between batches.
// An up-to-date catalog is a single bounded fetch that finds
// no stale rows — a no-op check, not a rewrite. The fetch
// paths (FilmCatalog / GuideCatalog) never call this and
// never write; the callers are the launch preload (behind
// the profile picker, before the page steps that read the
// projections) and the tabs' appearance tasks, single-flight
// through BackfillCoordinator as before — whichever starts
// first does the work on this background context, the other
// joins it, and the work never lands on the main thread
// either way.

import Foundation
import SwiftData

/// What one backfill run did, as plain values — the tests
/// pin the batching / diff behaviour on these numbers, and
/// they are the honest answer to "how much work was that".
struct ProjectionBackfillOutcome: Equatable {
    /// Rows at least one field actually changed on.
    var touchedRows: Int = 0
    /// Batches fetched (the last one may be partial).
    var batches: Int = 0
    /// Saves performed — at most one per batch, and zero for
    /// a run that touched nothing.
    var saves: Int = 0
}

/// The projection backfill store: GuideChannel and VodFilm
/// stale-row passes on a background ModelContext owned by
/// this actor. All fetches, diffs and saves run on the
/// actor's executor — never the main context, never the
/// main thread.
actor ProjectionBackfillStore {
    /// The store's own context — never the app's main
    /// context. Exposed so the tests can pin that identity.
    let modelContext: ModelContext

    init(container: ModelContainer) {
        self.modelContext = ModelContext(container)
    }

    func contextIdentity() -> ObjectIdentifier {
        ObjectIdentifier(modelContext)
    }

    /// Rows per fetch / save. Small enough that a batch is a
    /// short background burst; the loop repeats until the
    /// stale set is empty.
    static let batchSize = 500

    // MARK: Channels

    /// Backfill GuideChannel projections for rows stored
    /// before the fields existed (nameSearch still the ""
    /// default). Diffed per field; see the file header.
    func backfillChannels(batchSize: Int = ProjectionBackfillStore.batchSize) async -> ProjectionBackfillOutcome {
        var outcome = ProjectionBackfillOutcome()
        var descriptor = FetchDescriptor<GuideChannel>(
            predicate: #Predicate { $0.nameSearch == "" && $0.name != "" }
        )
        descriptor.fetchLimit = batchSize
        while !Task.isCancelled {
            guard let batch = try? modelContext.fetch(descriptor), !batch.isEmpty else { break }
            outcome.batches += 1
            var batchTouched = 0
            for channel in batch where Self.applyChannelDiff(to: channel) {
                batchTouched += 1
            }
            outcome.touchedRows += batchTouched
            if batchTouched > 0 {
                do {
                    try modelContext.save()
                    outcome.saves += 1
                } catch {
                    // A failed save leaves the rows stale; the
                    // next run retries them. Stop here rather
                    // than loop on the same batch forever.
                    break
                }
            } else {
                // No row in the batch could be advanced (its
                // computed projection already matches, yet it
                // still reads stale) — re-fetching would return
                // this same batch forever. Stop; the next run
                // re-checks from the top.
                break
            }
            if batch.count < batchSize { break }
        }
        return outcome
    }

    /// Apply the computed channel projection field by field,
    /// assigning only what differs. True when the row changed.
    private static func applyChannelDiff(to channel: GuideChannel) -> Bool {
        var changed = false
        let playable = ChannelProjection.isPlayable(
            streamURL: channel.streamURL, originsJSON: channel.originsJSON)
        if channel.isPlayable != playable { channel.isPlayable = playable; changed = true }
        let categories = ChannelProjection.categoryKeys(categoriesJoined: channel.categoriesJoined)
        if channel.categoryKeys != categories { channel.categoryKeys = categories; changed = true }
        let search = ChannelProjection.nameSearch(name: channel.name)
        if channel.nameSearch != search { channel.nameSearch = search; changed = true }
        let tvg = ChannelProjection.tvgKey(tvgId: channel.tvgId)
        if channel.tvgKey != tvg { channel.tvgKey = tvg; changed = true }
        return changed
    }

    // MARK: Films

    /// Backfill VodFilm projections, same contract as the
    /// channel pass.
    func backfillFilms(batchSize: Int = ProjectionBackfillStore.batchSize) async -> ProjectionBackfillOutcome {
        var outcome = ProjectionBackfillOutcome()
        var descriptor = FetchDescriptor<VodFilm>(
            predicate: #Predicate { $0.nameSearch == "" && $0.title != "" }
        )
        descriptor.fetchLimit = batchSize
        while !Task.isCancelled {
            guard let batch = try? modelContext.fetch(descriptor), !batch.isEmpty else { break }
            outcome.batches += 1
            var batchTouched = 0
            for film in batch where Self.applyFilmDiff(to: film) {
                batchTouched += 1
            }
            outcome.touchedRows += batchTouched
            if batchTouched > 0 {
                do {
                    try modelContext.save()
                    outcome.saves += 1
                } catch {
                    break
                }
            } else {
                break
            }
            if batch.count < batchSize { break }
        }
        // Rows this pass cannot select (already backfilled
        // once) may still carry no stored kind — stamp those
        // too, in the same run (see backfillFilmKinds).
        let kinds = await backfillFilmKinds(batchSize: batchSize)
        outcome.batches += kinds.batches
        outcome.touchedRows += kinds.touchedRows
        outcome.saves += kinds.saves
        // Same for the source-slugs projection (added later
        // still — see backfillFilmSourceSlugs).
        let slugs = await backfillFilmSourceSlugs(batchSize: batchSize)
        outcome.batches += slugs.batches
        outcome.touchedRows += slugs.touchedRows
        outcome.saves += slugs.saves
        return outcome
    }

    /// Apply the computed film projection field by field,
    /// assigning only what differs. True when the row changed.
    private static func applyFilmDiff(to film: VodFilm) -> Bool {
        var changed = false
        let list = film.sources
        let playable = FilmProjection.isPlayable(sources: list)
        if film.isPlayableStored != playable { film.isPlayableStored = playable; changed = true }
        let webmOnly = FilmProjection.isWebmOnly(sources: list)
        if film.isWebmOnlyStored != webmOnly { film.isWebmOnlyStored = webmOnly; changed = true }
        let genres = FilmProjection.genreKeys(genres: film.genres)
        if film.genreKeys != genres { film.genreKeys = genres; changed = true }
        let search = FilmProjection.nameSearch(title: film.title)
        if film.nameSearch != search { film.nameSearch = search; changed = true }
        let kind = FilmProjection.kind(title: film.title, group: film.group, sources: list)
        if film.kindStored != kind { film.kindStored = kind; changed = true }
        let slugs = FilmProjection.sourceSlugs(sources: list)
        if film.sourceSlugs != slugs { film.sourceSlugs = slugs; changed = true }
        return changed
    }

    /// Stamp the stored source slugs on rows the passes
    /// above cannot select: every row stored before the
    /// sourceSlugs field existed carries "", whatever its
    /// sources. Same batched contract as backfillFilmKinds,
    /// with the main pass's no-advance stop: a genuinely
    /// slugless film (fileURL-fallback source only) computes
    /// "" forever, so a batch that stamps nothing ends the
    /// pass instead of re-fetching the same rows.
    func backfillFilmSourceSlugs(batchSize: Int = ProjectionBackfillStore.batchSize) async -> ProjectionBackfillOutcome {
        var outcome = ProjectionBackfillOutcome()
        var descriptor = FetchDescriptor<VodFilm>(
            predicate: #Predicate { $0.sourceSlugs == "" }
        )
        descriptor.fetchLimit = batchSize
        while !Task.isCancelled {
            guard let batch = try? modelContext.fetch(descriptor), !batch.isEmpty else { break }
            outcome.batches += 1
            var batchTouched = 0
            for film in batch {
                let slugs = FilmProjection.sourceSlugs(sources: film.sources)
                if !slugs.isEmpty {
                    film.sourceSlugs = slugs
                    batchTouched += 1
                }
            }
            outcome.touchedRows += batchTouched
            if batchTouched > 0 {
                do {
                    try modelContext.save()
                    outcome.saves += 1
                } catch {
                    break
                }
            } else {
                break
            }
            if batch.count < batchSize { break }
        }
        return outcome
    }

    /// Stamp the stored kind on rows the pass above cannot
    /// select: rows backfilled before kindStored existed
    /// already carry a nameSearch, so the nameSearch == ""
    /// predicate never sees them, and their kindStored stays
    /// "" (mediaKind on the legacy heuristic — the one that
    /// shelved spaced-marker series under Movies). Same
    /// batched contract: fetch a batch of unstamped rows,
    /// stamp, save, repeat until none remain. Runs inside
    /// backfillFilms, after the projection pass.
    func backfillFilmKinds(batchSize: Int = ProjectionBackfillStore.batchSize) async -> ProjectionBackfillOutcome {
        var outcome = ProjectionBackfillOutcome()
        var descriptor = FetchDescriptor<VodFilm>(
            predicate: #Predicate { $0.kindStored == "" }
        )
        descriptor.fetchLimit = batchSize
        while !Task.isCancelled {
            guard let batch = try? modelContext.fetch(descriptor), !batch.isEmpty else { break }
            outcome.batches += 1
            for film in batch {
                film.kindStored = FilmProjection.kind(
                    title: film.title, group: film.group, sources: film.sources)
            }
            outcome.touchedRows += batch.count
            do {
                try modelContext.save()
                outcome.saves += 1
            } catch {
                break
            }
            if batch.count < batchSize { break }
        }
        return outcome
    }
}

/// One ProjectionBackfillStore per ModelContainer, shared by
/// every caller for that container (the app's store, an
/// in-memory test store, …).
enum ProjectionBackfillStores {
    private static let lock = NSLock()
    private static var stores: [ObjectIdentifier: ProjectionBackfillStore] = [:]

    static func store(for container: ModelContainer) -> ProjectionBackfillStore {
        lock.lock()
        defer { lock.unlock() }
        let id = ObjectIdentifier(container)
        if let existing = stores[id] { return existing }
        let store = ProjectionBackfillStore(container: container)
        stores[id] = store
        return store
    }
}
