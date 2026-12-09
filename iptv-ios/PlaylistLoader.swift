// PlaylistLoader.swift
//
// Fetches a user's playlist, parses it with M3UParser, and stores the
// channels locally — Checkpoint 2.
//
// Channels are stored in SwiftData, so the Guide loads without
// re-downloading on every launch. A playlist is re-fetched when the user
// pulls to refresh in the Guide, re-enables the playlist, or the Guide
// finds it has no stored channels yet. A failed fetch never wipes the
// channels already stored: the old rows stay and the error is recorded
// on the playlist, so the Guide keeps working offline.
//
// Large-playlist refresh (Xtream freeze fix): a large Xtream get.php
// playlist — live + VOD, tens of thousands of entries — used to be
// downloaded, parsed, and stored entirely on the main actor: one
// `components(separatedBy:)` over the whole file, a regex per entry,
// then every row inserted into one ModelContext and saved once. The
// UI could not draw for the whole of that — seconds to minutes —
// until the watchdog killed the app. A refresh now runs in stages,
// and the UI stays live through all of them:
//   1. Download on the main actor (the network await suspends, so
//      it never blocks), then parse off the main thread in a
//      detached task, streaming line by line with no regex.
//   2. Ingest in batches of `ingestBatchSize` rows with a save and
//      a yield between batches, so the run loop gets a turn and
//      the progress bar updates.
//   3. Cancellation is honoured between batches (and before any
//      stored row is touched): a cancelled refresh keeps whatever
//      it already stored and says so plainly, instead of leaving
//      the old list half-deleted with no message.
// What a refresh loads is unchanged — same channels and films at
// the end, same toggles and filters. There is no entry cap: a
// playlist of any size loads — the refresh streams it in chunks
// (see entriesPerChunk / PlaylistChunker) and ingests each chunk
// before parsing the next, so the whole parsed list is never held
// in memory at once, and the Guide / On Demand stay usable while
// it runs: every chunk save lands in the shared SwiftData store,
// so channels and films pop in as each chunk lands instead of
// appearing only when the whole playlist finishes.
//
// Background refresh: a refresh runs in its own job (see
// runOncePerSlug), not in the view that started it — a caller that
// stops waiting (tab switch, pull-to-refresh ending) only abandons
// the wait, and the refresh keeps going. Its progress lives in
// PlaylistRefreshStatus, shared by the Guide and On Demand, so the
// banner and Cancel follow the refresh to whichever tab the user
// is on instead of dying with the view that started it.
//
// Incremental refresh (see PlaylistRefreshDiff): the first refresh
// of a playlist is a full load, and every refresh after that diffs
// the parsed entries against the rows already stored — only new
// entries are inserted, changed ones updated in place, and entries
// the playlist no longer carries deleted. An unchanged row is never
// deleted and re-created, so favourites, resume positions and
// Recently Watched entries for it survive a refresh.
//
// Cancelled-parse fix: the first version of this still cancelled
// spuriously and spiked the CPU to 100%, because of three defects
// that are fixed here (see runOncePerSlug / parseChunkText):
//   - A refresh could be started twice for the same playlist —
//     Guide's .task and its .onChange fired together, and Guide
//     and On Demand each refreshed a `both` playlist — and the
//     second start cancelled the first mid-parse. A refresh for a
//     slug already in flight is now joined, not restarted.
//   - The parse ran in a detached task that nothing ever
//     cancelled: cancelling the refresh only stopped the code
//     waiting for it, while the parse kept burning a core to
//     completion — and every re-trigger stacked another one
//     alongside it. The parse task is now cancelled explicitly
//     and the parsers check for cancellation every 256 lines.
//   - Cancelling the view's task (tab switch, .task re-run)
//     used to cancel the refresh with it. It no longer does:
//     only an explicit Cancel, or a newer refresh, stops a
//     refresh in flight; a view going away just stops waiting
//     for it and the refresh finishes in the background.

import Foundation
import SwiftData
import Combine

/// The playlist fields a parse needs, copied off the @Model row
/// before the parse leaves the main actor: the row itself must
/// never cross into a detached task. Sendable, so the background
/// parse can own it.
struct PlaylistParseInput: Sendable {
    var slug: String
    var country: String
    var category: String
    /// The playlist's `Authorization` header value ("" for a
    /// public playlist), read on the main actor before the parse.
    var authorization: String

    init(playlist: UserPlaylist) {
        self.slug = playlist.slug
        self.country = playlist.country
        self.category = playlist.category
        self.authorization = KeychainHelper.authorizationHeader(for: playlist) ?? ""
    }

    init(slug: String, country: String, category: String, authorization: String) {
        self.slug = slug
        self.country = country
        self.category = category
        self.authorization = authorization
    }
}

enum PlaylistLoader {

    /// Entries parsed + ingested per streaming chunk of a
    /// refresh (see performRefreshReporting). One chunk's parsed
    /// channels + films are the most the refresh ever holds at
    /// once: the chunk is parsed, ingested into SwiftData, and
    /// released before the next chunk is read. 10,000 keeps a
    /// chunk's parse + ingest bounded while keeping the number of
    /// @Query re-renders (one per ingest save) low enough to stay
    /// smooth — and the Guide / On Demand show each chunk as it
    /// lands, so a 100,000-entry playlist is usable long before
    /// it finishes loading.
    static let entriesPerChunk = 10_000

    /// Rows written per SwiftData save while ingesting a refresh.
    /// One save of the whole playlist was the memory spike — but
    /// 500 was too small the other way: every save re-renders the
    /// Guide / On Demand, each recomputing its groupings over
    /// every stored channel and programme, so a 50,000-entry
    /// playlist paid for ~100 full re-renders on the main thread
    /// and the CPU sat at 100% for the whole ingest. 5,000 keeps
    /// each transaction bounded while cutting that to ~10. The
    /// diff ingest (PlaylistRefreshDiff) batches on this too.
    /// nonisolated: an immutable constant, read from the diff
    /// sessions' background actors — the FilmCatalog.pageSize
    /// pattern (see FilmCatalog.swift).
    nonisolated static let ingestBatchSize = 5000

    /// Refreshes in flight, keyed by playlist slug. A refresh for
    /// a slug already running is joined, not restarted (see
    /// runOncePerSlug). The token lets the job's own cleanup tell
    /// whether the registry still holds this job, or a newer one
    /// that replaced it while the old one was dying.
    @MainActor
    private static var inFlightRefreshes: [String: (task: Task<PlaylistRefreshReport, Error>, token: UUID)] = [:]

    /// Run `operation` once per playlist slug: a second caller for
    /// the same slug awaits the first call's result instead of
    /// starting a second parse + ingest of the same huge playlist.
    /// That second start used to cancel the first mid-parse (the
    /// Guide's .task and .onChange fired together; Guide and On
    /// Demand each refreshed a `both` playlist), and each
    /// cancelled parse kept running detached in the background —
    /// so the parse looked "just cancelled" while the CPU sat at
    /// 100% with several parsers stacked on top of each other.
    /// Only the job itself clears its registry entry (in its own
    /// defer, token-checked), so an entry never outlives the job
    /// and a newer job is never wiped by an older one's cleanup.
    /// A caller that stops waiting (view goes away, pull-to-refresh
    /// task ends) only abandons the wait — the refresh keeps
    /// going in the background. Only an explicit cancel (see
    /// cancelRefresh) stops the job itself.
    @MainActor
    private static func runOncePerSlug(
        _ slug: String,
        operation: @escaping () async throws -> PlaylistRefreshReport
    ) async throws -> PlaylistRefreshReport {
        if let running = inFlightRefreshes[slug], !running.task.isCancelled {
            // Joiner: wait for the owner's result. If this caller
            // is cancelled, only the wait ends.
            return try await running.task.value
        }
        let token = UUID()
        let job = Task<PlaylistRefreshReport, Error> {
            defer {
                if inFlightRefreshes[slug]?.token == token {
                    inFlightRefreshes[slug] = nil
                }
            }
            return try await operation()
        }
        inFlightRefreshes[slug] = (task: job, token: token)
        return try await job.value
    }

    /// Stop the refresh in flight for one playlist, if any. This
    /// is what the progress banner's Cancel button calls: cancelling
    /// the view's task alone never stopped the refresh — it only
    /// stopped the code waiting for it, while the parse kept
    /// running. Cancelling the job itself stops the parse (see
    /// parseChunkText) and the diff at the next batch.
    @MainActor
    static func cancelRefresh(for slug: String) {
        inFlightRefreshes[slug]?.task.cancel()
    }

    /// Stop the refreshes in flight for these playlists, if any.
    @MainActor
    static func cancelRefreshes(for playlists: [UserPlaylist]) {
        for playlist in playlists {
            cancelRefresh(for: playlist.slug)
        }
    }

    /// Progress of a playlist refresh, for the Guide / On Demand
    /// progress bar. `total` is 0 while it is still unknown
    /// (downloading / parsing).
    struct PlaylistRefreshProgress: Sendable {
        enum Phase: Sendable {
            case downloading
            case parsing
            case clearing
            case storingChannels
            case storingFilms

            var label: String {
                switch self {
                case .downloading: return "Downloading"
                case .parsing: return "Reading"
                case .clearing: return "Clearing old entries"
                case .storingChannels: return "Storing channels"
                case .storingFilms: return "Storing films"
                }
            }
        }

        var playlistName: String
        var phase: Phase
        var completed: Int
        var total: Int

        var message: String {
            if total > 0 {
                return "\(phase.label) \(playlistName) — \(completed.formatted()) of \(total.formatted())"
            }
            return "\(phase.label) \(playlistName)…"
        }
    }

    /// Fetch one playlist and store what it holds, by kind: live
    /// playlists store channels, VOD playlists store films, and a
    /// `both` playlist stores both — one download, split at parse
    /// time (see PlaylistEntryClassifier), so a live entry never
    /// appears as a film and a film never appears as a channel.
    /// Returns the number of channels + films stored. Throws on a
    /// network or parse failure, leaving the previously stored rows
    /// untouched; a playlist whose entries are all on the other
    /// side (a `both` playlist with only films) stores an empty
    /// channel list, not an error.
    /// `onProgress` reports the phase and counts for the Guide /
    /// On Demand progress bar; nil keeps the old silent refresh.
    /// Cancelling the calling task stops the refresh between
    /// batches and throws `refreshCancelled`, naming how many new
    /// entries were already stored.
    /// The stored rows are diffed, not replaced (see
    /// PlaylistRefreshDiff): the first refresh of a playlist is a
    /// full load, later ones only add, update and remove what
    /// changed. Use `refreshReporting` when the caller wants the
    /// added / updated / removed counts.
    @MainActor
    static func refresh(
        _ playlist: UserPlaylist,
        context: ModelContext,
        onProgress: ((PlaylistRefreshProgress) -> Void)? = nil
    ) async throws -> Int {
        try await refreshReporting(playlist, context: context, onProgress: onProgress).total
    }

    /// As `refresh`, but returns the full report — how many entries
    /// were added, updated and removed, and whether this was an
    /// incremental refresh or the playlist's first load.
    @MainActor
    static func refreshReporting(
        _ playlist: UserPlaylist,
        context: ModelContext,
        onProgress: ((PlaylistRefreshProgress) -> Void)? = nil
    ) async throws -> PlaylistRefreshReport {
        // One refresh per slug at a time (see runOncePerSlug): a
        // second caller joins the one already running instead of
        // starting — and cancelling — a second parse of the same
        // huge playlist.
        try await runOncePerSlug(playlist.slug) {
            try await performRefreshReporting(playlist, context: context, onProgress: onProgress)
        }
    }

    /// The refresh itself; see refreshReporting() for the contract.
    /// `onProgress` is throttled to at most one report per 0.25s
    /// (plus every phase change and the final count): an unthrottled
    /// report per batch re-rendered the Guide / On Demand banner
    /// and its derived lists on the main thread for every batch.
    @MainActor
    private static func performRefreshReporting(
        _ playlist: UserPlaylist,
        context: ModelContext,
        onProgress: ((PlaylistRefreshProgress) -> Void)? = nil
    ) async throws -> PlaylistRefreshReport {
        // The shared progress for this playlist is cleared when
        // its refresh ends — finished, failed or cancelled — so
        // the banner never outlives the job (see
        // PlaylistRefreshStatus).
        defer {
            PlaylistRefreshStatus.shared.clear(slug: playlist.slug)
            SourceLoadCenter.shared.finish(slug: playlist.slug)
        }
        let input = PlaylistParseInput(playlist: playlist)
        let name = playlist.name
        // Rows written so far, for the cancel message: the diff
        // sessions report their batch counts through this closure,
        // so a refresh cancelled mid-diff still says how far it
        // got. The sessions report per kind (channels / films
        // applied so far); the banner shows one cumulative count
        // against the playlist's entry total, so the bar climbs
        // through both phases instead of jumping back when the
        // films phase starts.
        var writtenSoFar = 0
        var channelsStored = 0
        var filmsStored = 0
        var lastReportAt = Date.distantPast
        var lastReportPhase: PlaylistRefreshProgress.Phase?
        let report: PlaylistRefreshDiff.ProgressReport = { phase, completed, total in
            let cumulative: Int
            switch phase {
            case .storingChannels:
                channelsStored = completed
                cumulative = channelsStored + filmsStored
                writtenSoFar = cumulative
            case .storingFilms:
                filmsStored = completed
                cumulative = channelsStored + filmsStored
                writtenSoFar = cumulative
            default:
                cumulative = completed
            }
            let now = Date()
            guard phase != lastReportPhase || cumulative >= total
                    || now.timeIntervalSince(lastReportAt) >= 0.25
            else { return }
            lastReportPhase = phase
            lastReportAt = now
            let progress = PlaylistRefreshProgress(playlistName: name, phase: phase, completed: cumulative, total: total)
            onProgress?(progress)
            PlaylistRefreshStatus.shared.update(progress, slug: playlist.slug)
            // The per-source load state (see SourceLoadStatus):
            // every phase of a playlist refresh is the channels
            // stage there, with the same cumulative counts. The
            // center throttles again before publishing, so this
            // mirror costs nothing beyond this closure's own
            // throttle.
            SourceLoadCenter.shared.report(
                slug: playlist.slug,
                progress: SourceLoadProgress(
                    stage: .loadingChannels,
                    channelsStored: cumulative,
                    channelsTotal: total))
        }
        report(.downloading, 0, 0)
        let text = try await fetchText(
            urlString: playlist.url,
            authorization: KeychainHelper.authorizationHeader(for: playlist))
        try Task.checkCancellation()
        report(.parsing, 0, 0)
        // Parse off the main thread: this is the step that froze
        // the app — tens of thousands of entries, each with its
        // own attribute and name work, on the thread that draws
        // the UI. Only Sendable values cross into the detached
        // task (the text, the snapshot, plain Bools) — never the
        // @Model row. The parse itself never blocks the UI while
        // it runs, and it is cancelled explicitly when the
        // refresh is (see parseChunkText).
        let isLive = playlist.kind.isLive
        let isVod = playlist.kind.isVod
        let isBoth = playlist.kind == .both
        // The progress total: the playlist's entry count, counted
        // in one pass up front (see countPlaylistEntries) — the
        // chunk scanner only learns it at the end of the file, and
        // the banner needs it from the first chunk. The count runs
        // in a detached task, NOT here on the main actor: it walks
        // every line of the whole file (a 100k-entry playlist is
        // hundreds of thousands of lines), and doing that
        // synchronously on the main actor blocked the UI for the
        // whole scan before the first chunk was even cut — one
        // more main-thread stall in the "Loading channels" phase,
        // in the one step that was supposed to be cheap.
        let totalEntries = await Task.detached(priority: .userInitiated) {
            PlaylistLoader.countPlaylistEntries(text)
        }.value
        try Task.checkCancellation()
        // The diff sessions load the stored rows once, up front
        // (prepare — on the sessions' own background contexts,
        // see PlaylistRefreshDiff), and apply one parsed chunk
        // at a time: a whole-array diff per chunk would delete
        // every row not seen in that chunk. Nothing is written
        // before the first chunk is parsed, so a playlist that
        // parses to nothing leaves the stored rows untouched.
        let channelSession = isLive
            ? PlaylistRefreshDiff.ChannelDiffSession(slug: playlist.slug, container: context.container, report: report)
            : nil
        if let channelSession { await channelSession.prepare() }
        let filmSession = isVod
            ? PlaylistRefreshDiff.FilmDiffSession(slug: playlist.slug, container: context.container, report: report)
            : nil
        if let filmSession { await filmSession.prepare() }
        var parsedChannels = 0
        var parsedFilms = 0
        do {
            // Stream the playlist: parse one entry-boundary chunk,
            // ingest it, release it, then read the next — the
            // whole parsed list is never held at once, and every
            // chunk save lands in SwiftData, so the Guide / On
            // Demand show each chunk as it lands.
            var chunker = PlaylistChunker(text: text, maxEntries: entriesPerChunk)
            while let chunk = chunker.next() {
                try Task.checkCancellation()
                let parsed = try await parseChunkText(
                    text: chunk, input: input,
                    parseChannels: isLive, liveOnly: isBoth,
                    parseFilms: isVod, excludeHls: isBoth)
                parsedChannels += parsed.0.count
                parsedFilms += parsed.1.count
                if let session = channelSession {
                    try await session.applyChunk(parsed.0, total: totalEntries)
                }
                if let session = filmSession {
                    try await session.applyChunk(parsed.1, total: totalEntries)
                }
            }
        } catch is CancellationError {
            throw PlaylistValidationError.refreshCancelled(stored: writtenSoFar, total: totalEntries)
        }
        guard parsedChannels > 0 || parsedFilms > 0 else {
            // A pure VOD playlist with nothing parsed has no
            // films, not no channels — say so (see
            // PlaylistValidationError.emptyVodPlaylist).
            throw playlist.kind.isVod
                ? PlaylistValidationError.emptyVodPlaylist
                : PlaylistValidationError.emptyPlaylist
        }
        let total = parsedChannels + parsedFilms
        var added = 0
        var updated = 0
        var removed = 0
        var wasIncremental = false
        do {
            // Only now, with every chunk seen, delete the keys the
            // playlist no longer carries (see the sessions'
            // finish()).
            if let session = channelSession {
                let result = try await session.finish()
                added += result.added
                updated += result.updated
                removed += result.removed
                wasIncremental = wasIncremental || result.wasIncremental
            }
            if let session = filmSession {
                let result = try await session.finish()
                added += result.added
                updated += result.updated
                removed += result.removed
                wasIncremental = wasIncremental || result.wasIncremental
            }
        } catch is CancellationError {
            throw PlaylistValidationError.refreshCancelled(stored: writtenSoFar, total: totalEntries)
        }
        playlist.lastFetchedAt = Date()
        playlist.lastFetchError = nil
        try context.save()
        // The refresh's own variants may have (re)created
        // duplicate title rows; merge them before anything
        // reads the catalog (see FilmDedupe.swift).
        if filmSession != nil {
            await PlaylistLoader.dedupeFilmsShared(context: context)
        }
        return PlaylistRefreshReport(
            playlistName: name,
            added: added,
            updated: updated,
            removed: removed,
            total: total,
            wasIncremental: wasIncremental
        )
    }

    /// Parse one playlist chunk off the main thread, and make the
    /// parse actually stop when the refresh is cancelled. The old
    /// code awaited a detached task's value and nothing ever cancelled
    /// that task: cancelling the refresh only stopped the code
    /// waiting for it, while the parse kept burning a full core to
    /// completion — and every re-trigger stacked another parser
    /// alongside it, which is how the CPU sat at 100% while the
    /// parse reported itself "cancelled". Here the parse task is
    /// cancelled explicitly when the waiting task is cancelled
    /// (withTaskCancellationHandler), and both parsers check
    /// Task.isCancelled every 256 lines, so a cancelled parse
    /// stops within a few hundred lines instead of running out
    /// the whole chunk. Only Sendable values cross into the
    /// detached task (the chunk text, the snapshot, plain Bools) —
    /// never the @Model row.
    static func parseChunkText(
        text: String,
        input: PlaylistParseInput,
        parseChannels: Bool,
        liveOnly: Bool,
        parseFilms: Bool,
        excludeHls: Bool
    ) async throws -> ([M3UParser.ParsedChannel], [VodParser.ParsedFilm]) {
        let parseTask = Task.detached(priority: .userInitiated) {
            let channels = parseChannels
                ? try M3UParser.parse(text: text, input: input, liveOnly: liveOnly)
                : []
            let films = parseFilms
                ? try VodParser.parse(text: text, input: input, excludeHls: excludeHls)
                : []
            return (channels, films)
        }
        return try await withTaskCancellationHandler {
            try await parseTask.value
        } onCancel: {
            parseTask.cancel()
        }
    }

    /// Number of #EXTINF entries in playlist text — the progress
    /// total for a streaming refresh. One pass (a prefix check
    /// per line, no allocation per entry), but over the WHOLE
    /// file, so callers run it in a detached task, never on the
    /// main actor: the chunk scanner only learns the total when
    /// it reaches the end of the file, and the banner needs it
    /// from the first chunk.
    static func countPlaylistEntries(_ text: String) -> Int {
        var count = 0
        text.enumerateLines { line, _ in
            if line.drop(while: { $0 == " " || $0 == "\t" }).hasPrefix("#EXTINF:") {
                count += 1
            }
        }
        return count
    }

    /// Splits playlist text into entry-boundary chunks of at most
    /// `maxEntries` #EXTINF entries, one chunk at a time — the
    /// next chunk is only read after the previous one has been
    /// parsed and ingested, so the refresh never holds more than
    /// one chunk's text plus one chunk's parsed entries. A chunk
    /// is cut only before an #EXTINF line, so an entry (#EXTINF
    /// … #EXTVLCOPT … URL) is never split across chunks; a
    /// #EXTGRP line just before the cut belongs to the entry that
    /// follows it, so it moves to the next chunk with it instead
    /// of being stranded at the end of this one.
    struct PlaylistChunker: IteratorProtocol {
        let text: String
        let maxEntries: Int
        private var cursor: String.Index
        private var finished = false

        init(text: String, maxEntries: Int) {
            self.text = text
            self.maxEntries = maxEntries
            self.cursor = text.startIndex
        }

        mutating func next() -> String? {
            guard !finished, cursor < text.endIndex else { return nil }
            let chunkStart = cursor
            var entries = 0
            var lineStart = cursor
            var pendingGroupStart: String.Index?
            while lineStart < text.endIndex {
                let lineEnd = text[lineStart...].firstIndex(of: "\n") ?? text.endIndex
                let line = text[lineStart..<lineEnd]
                let body = line.drop(while: { $0 == " " || $0 == "\t" })
                if body.hasPrefix("#EXTGRP:") {
                    if pendingGroupStart == nil { pendingGroupStart = lineStart }
                } else if body.hasPrefix("#EXTINF:") {
                    if entries >= maxEntries {
                        var chunkEnd = pendingGroupStart ?? lineStart
                        if chunkEnd <= chunkStart { chunkEnd = lineStart }
                        cursor = chunkEnd
                        return String(text[chunkStart..<chunkEnd])
                    }
                    entries += 1
                    pendingGroupStart = nil
                }
                lineStart = lineEnd == text.endIndex ? text.endIndex : text.index(after: lineEnd)
            }
            finished = true
            return String(text[chunkStart..<text.endIndex])
        }
    }

    /// Re-fetch every enabled live playlist. One playlist failing does
    /// not stop the others; failures are recorded on each playlist.
    /// Callers pass the already-filtered list (the Guide's live
    /// playlists for the active profile) — this does not re-check
    /// isEnabled here, because a profile can switch a playlist on
    /// whose row is off, and re-checking would silently skip it.
    /// A `both` playlist refreshed here also stores its films, and
    /// one refreshed from On Demand also stores its channels — a
    /// playlist refreshed from both tabs at once is fetched once:
    /// the second refresh joins the one already running (see
    /// runOncePerSlug) instead of parsing the same huge playlist
    /// a second time.
    /// A cancelled refresh stops the whole run instead of moving on
    /// to the next playlist: the user asked it to stop, and the
    /// next playlist would start the same long job again.
    @MainActor
    static func refreshAll(
        _ playlists: [UserPlaylist],
        context: ModelContext,
        onProgress: ((PlaylistRefreshProgress) -> Void)? = nil
    ) async {
        _ = await refreshAllReporting(playlists, context: context, onProgress: onProgress)
    }

    /// As `refreshAll`, but returns one report per playlist that
    /// refreshed successfully, and calls `onReport` with each
    /// report as it finishes, so the Guide can say how many
    /// entries were added, updated and removed.
    @MainActor
    static func refreshAllReporting(
        _ playlists: [UserPlaylist],
        context: ModelContext,
        onProgress: ((PlaylistRefreshProgress) -> Void)? = nil,
        onReport: ((PlaylistRefreshReport) -> Void)? = nil
    ) async -> [PlaylistRefreshReport] {
        var reports: [PlaylistRefreshReport] = []
        for playlist in playlists where playlist.kind.isLive {
            do {
                let report = try await refreshReporting(playlist, context: context, onProgress: onProgress)
                reports.append(report)
                onReport?(report)
            } catch let error as PlaylistValidationError {
                playlist.lastFetchError = error.localizedDescription
                try? context.save()
                if case .refreshCancelled = error { break }
            } catch is CancellationError {
                playlist.lastFetchError = "Refresh stopped — nothing was changed. Pull to refresh to try again."
                try? context.save()
                break
            } catch {
                playlist.lastFetchError = error.localizedDescription
                try? context.save()
            }
        }
        return reports
    }

    /// Delete every stored channel belonging to one playlist.
    /// Kept for Settings (delete playlist), where the list is
    /// dropped wholesale and there is no progress to show.
    @MainActor
    static func deleteChannels(for slug: String, context: ModelContext) {
        let slug = slug
        guard let stored = try? context.fetch(FetchDescriptor<GuideChannel>(
            predicate: #Predicate { $0.playlistSlug == slug }
        )) else { return }
        for channel in stored {
            context.delete(channel)
        }
    }

    /// The projection backfills, run through the single-flight
    /// coordinator: the launch preload (see AppPreload) runs
    /// them behind the profile picker, and the tabs' appearance
    /// tasks call these same entry points — whichever runs
    /// first does the work, the other JOINS it instead of
    /// starting a second pass over the same rows. After the
    /// pass, both are no-ops (the stale-row fetch finds
    /// nothing), so a tab calling in after the preload absorbed
    /// the work pays one bounded fetch, not a spike.
    ///
    /// The work itself NO LONGER runs here or on the caller's
    /// context: it lives in ProjectionBackfillStore, on a
    /// background ModelContext, diffed per field (see
    /// ProjectionBackfill.swift). These entry points only take
    /// the container from the passed context — the caller's
    /// context is never fetched from, written to, or saved.
    /// (The previous shape ran the whole pass @MainActor on
    /// the view's main context in the same task chain that
    /// paged the catalog in: 14.65 s of main thread in
    /// sqlite inserts/index maintenance in Eric's Dec 8
    /// Instruments capture.)
    @MainActor
    static func backfillChannelProjectionsShared(context: ModelContext) async {
        let container = context.container
        await BackfillCoordinator.shared.runOnce(kind: "channels") {
            _ = await ProjectionBackfillStores.store(for: container).backfillChannels()
        }
    }

    @MainActor
    static func backfillFilmProjectionsShared(context: ModelContext) async {
        let container = context.container
        await BackfillCoordinator.shared.runOnce(kind: "films") {
            _ = await ProjectionBackfillStores.store(for: container).backfillFilms()
        }
    }

    /// The film dedupe pass, shared the same way (see
    /// FilmDedupe.swift): merges duplicate title rows a
    /// refresh's variants created, on the dedupe store's
    /// background context. Runs after every film refresh and
    /// once after entry at launch (see
    /// ProfileGateView.beginEntry) — deliberately NOT inside
    /// the launch preload: it is store hygiene, not entry
    /// readiness, and a first pass over a large catalog
    /// takes far longer than the entry cap. Single-flight
    /// per container via the coordinator, like the backfills.
    ///
    /// The FUNCTION exists on both platforms — the refresh
    /// paths above are shared with the TV target and call
    /// it unconditionally — but its BODY is iOS-only: the
    /// dedupe machinery (FilmDedupe.swift) sits whole-file
    /// behind #if os(iOS), and the TV app has no film
    /// catalog (or FilmDedupeCompletion consumer) in v1,
    /// so on tvOS the pass is a no-op. (An earlier fix
    /// gated the whole function instead of its body,
    /// which left the two shared call sites above with no
    /// member to call on tvOS — Eric's "Type
    /// 'PlaylistLoader' has no member 'dedupeFilmsShared'".)
    @MainActor
    static func dedupeFilmsShared(context: ModelContext) async {
#if os(iOS)
        let container = context.container
        await BackfillCoordinator.shared.runOnce(kind: "filmDedupe") {
            let outcome = await FilmDedupeStores.store(for: container).dedupe()
            FilmDedupeCompletion.shared.record(outcome: outcome)
        }
#endif // os(iOS)
    }

    // MARK: - On Demand (Checkpoint 4)

    /// Fetch one VOD playlist's films and store them, merging with
    /// films already stored from other playlists. Returns the number
    /// of films parsed from this playlist. Throws on a network or
    /// parse failure, leaving the previously stored films untouched.
    /// `onProgress` and cancellation behave as in `refresh`. The
    /// stored films are diffed, not dropped and re-merged (see
    /// PlaylistRefreshDiff): the first refresh of a playlist is a
    /// full load, later ones only add, update and remove what
    /// changed. Use `refreshVodReporting` when the caller wants
    /// the added / updated / removed counts.
    @MainActor
    static func refreshVod(
        _ playlist: UserPlaylist,
        context: ModelContext,
        onProgress: ((PlaylistRefreshProgress) -> Void)? = nil
    ) async throws -> Int {
        try await refreshVodReporting(playlist, context: context, onProgress: onProgress).total
    }

    /// As `refreshVod`, but returns the full report — how many
    /// films were added, updated and removed, and whether this was
    /// an incremental refresh or the playlist's first load.
    @MainActor
    static func refreshVodReporting(
        _ playlist: UserPlaylist,
        context: ModelContext,
        onProgress: ((PlaylistRefreshProgress) -> Void)? = nil
    ) async throws -> PlaylistRefreshReport {
        if playlist.kind == .both {
            // One fetch, both sides: refresh() stores the channels
            // too, so the Guide picks them up without a second
            // download when On Demand loads first.
            return try await refreshReporting(playlist, context: context, onProgress: onProgress)
        }
        // One refresh per slug at a time (see runOncePerSlug).
        // NOTE: explicit `return` — unlike refreshReporting(), this
        // body is not a single expression (the `if kind == .both`
        // above), so Swift does not implicitly return the report
        // from the trailing runOncePerSlug call.
        return try await runOncePerSlug(playlist.slug) {
            try await performRefreshVodReporting(playlist, context: context, onProgress: onProgress)
        }
    }

    /// The VOD refresh itself; see refreshVodReporting() for the
    /// contract. `onProgress` is throttled as in
    /// performRefreshReporting.
    @MainActor
    private static func performRefreshVodReporting(
        _ playlist: UserPlaylist,
        context: ModelContext,
        onProgress: ((PlaylistRefreshProgress) -> Void)? = nil
    ) async throws -> PlaylistRefreshReport {
        // The shared progress for this playlist is cleared when
        // its refresh ends (see performRefreshReporting).
        defer {
            PlaylistRefreshStatus.shared.clear(slug: playlist.slug)
            SourceLoadCenter.shared.finish(slug: playlist.slug)
        }
        let input = PlaylistParseInput(playlist: playlist)
        let name = playlist.name
        var writtenSoFar = 0
        var filmsStored = 0
        var lastReportAt = Date.distantPast
        var lastReportPhase: PlaylistRefreshProgress.Phase?
        let report: PlaylistRefreshDiff.ProgressReport = { phase, completed, total in
            let cumulative: Int
            if phase == .storingFilms {
                filmsStored = completed
                cumulative = filmsStored
                writtenSoFar = cumulative
            } else {
                cumulative = completed
            }
            let now = Date()
            guard phase != lastReportPhase || cumulative >= total
                    || now.timeIntervalSince(lastReportAt) >= 0.25
            else { return }
            lastReportPhase = phase
            lastReportAt = now
            let progress = PlaylistRefreshProgress(playlistName: name, phase: phase, completed: cumulative, total: total)
            onProgress?(progress)
            PlaylistRefreshStatus.shared.update(progress, slug: playlist.slug)
            // Per-source load state, as in the live refresh (see
            // SourceLoadStatus): the channels stage carries film
            // counts for a VOD playlist — the presentation layer
            // labels them "films" for VOD rows.
            SourceLoadCenter.shared.report(
                slug: playlist.slug,
                progress: SourceLoadProgress(
                    stage: .loadingChannels,
                    channelsStored: cumulative,
                    channelsTotal: total))
        }
        report(.downloading, 0, 0)
        let text = try await fetchText(
            urlString: playlist.url,
            authorization: KeychainHelper.authorizationHeader(for: playlist))
        try Task.checkCancellation()
        report(.parsing, 0, 0)
        // Parse off the main thread, as in refresh(). The entry
        // count too (see performRefreshReporting): a full-file
        // line scan, run in a detached task instead of
        // synchronously on the main actor.
        let totalEntries = await Task.detached(priority: .userInitiated) {
            PlaylistLoader.countPlaylistEntries(text)
        }.value
        try Task.checkCancellation()
        let filmSession = PlaylistRefreshDiff.FilmDiffSession(slug: playlist.slug, container: context.container, report: report)
        await filmSession.prepare()
        var parsedFilms = 0
        do {
            // Stream the playlist (see performRefreshReporting):
            // parse one chunk, ingest it, release it, continue.
            var chunker = PlaylistChunker(text: text, maxEntries: entriesPerChunk)
            while let chunk = chunker.next() {
                try Task.checkCancellation()
                let parsed = try await parseChunkText(
                    text: chunk, input: input,
                    parseChannels: false, liveOnly: false,
                    parseFilms: true, excludeHls: false)
                parsedFilms += parsed.1.count
                try await filmSession.applyChunk(parsed.1, total: totalEntries)
            }
        } catch is CancellationError {
            throw PlaylistValidationError.refreshCancelled(stored: writtenSoFar, total: totalEntries)
        }
        guard parsedFilms > 0 else {
            throw PlaylistValidationError.emptyVodPlaylist
        }
        let total = parsedFilms
        let diff: PlaylistRefreshDiff.DiffResult
        do {
            diff = try await filmSession.finish()
        } catch is CancellationError {
            throw PlaylistValidationError.refreshCancelled(stored: writtenSoFar, total: totalEntries)
        }
        playlist.lastFetchedAt = Date()
        playlist.lastFetchError = nil
        try context.save()
        // Merge any duplicate title rows this refresh's
        // variants created (see FilmDedupe.swift).
        await PlaylistLoader.dedupeFilmsShared(context: context)
        return PlaylistRefreshReport(
            playlistName: name,
            added: diff.added,
            updated: diff.updated,
            removed: diff.removed,
            total: total,
            wasIncremental: diff.wasIncremental
        )
    }

    /// Merge parsed films into the stored catalog: a film already
    /// stored under the same key (title + year, see
    /// VodParser.mergeKey) gains the new sources and keeps its
    /// genres unioned — a film enriched with TMDB genres keeps
    /// them — while a new title is inserted. Used by refreshVod
    /// and by the Archive / API source loader, so the same title
    /// from an M3U playlist and an Archive collection is one card
    /// with both sources, MP4 preferred. Call `save()` after this
    /// when it is not followed by a refresh.
    /// One fetch of the stored catalog, keyed once: the old code
    /// fetched once per parsed film — N fetches on the main thread
    /// for an N-film playlist, which alone could stall a large VOD
    /// refresh for minutes.
    @MainActor
    static func mergeParsedFilms(_ parsed: [VodParser.ParsedFilm], context: ModelContext) {
        var byKey = storedFilmsByKey(context: context)
        for entry in parsed {
            mergeOneParsedFilm(entry, byKey: &byKey, context: context)
        }
    }

    /// The stored catalog keyed by film key, for merging one
    /// parsed list without a fetch per film.
    @MainActor
    private static func storedFilmsByKey(context: ModelContext) -> [String: VodFilm] {
        let stored = (try? context.fetch(FetchDescriptor<VodFilm>())) ?? []
        var byKey: [String: VodFilm] = [:]
        byKey.reserveCapacity(stored.count)
        for film in stored {
            byKey[film.key] = film
        }
        return byKey
    }

    /// Merge one parsed film into the stored catalog (see
    /// mergeParsedFilms). Newly inserted films join `byKey`, so a
    /// second entry for the same key in the same list merges into
    /// the row just inserted instead of inserting a duplicate.
    @MainActor
    private static func mergeOneParsedFilm(
        _ entry: VodParser.ParsedFilm,
        byKey: inout [String: VodFilm],
        context: ModelContext
    ) {
        if let existing = byKey[entry.key] {
            // Same film from another source: add the new
            // sources to it and re-pick the primary. Genres are
            // unioned, never clobbered.
            var merged = existing.sources
            for source in entry.sources
                where !merged.contains(where: { $0.url == source.url }) {
                merged.append(source)
            }
            merged.sort { $0.rank < $1.rank }
            existing.sourcesJSON = VodFilmCoding.encode(merged)
            existing.repickPrimary()
            existing.setGenres(Array(Set(existing.genres).union(entry.genres)))
            existing.fetchedAt = Date()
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
                genres: entry.genres
            )
            context.insert(film)
            byKey[entry.key] = film
        }
    }

    /// Re-fetch every enabled VOD playlist. One playlist failing does
    /// not stop the others; failures are recorded on each playlist.
    /// Callers pass the already-filtered list (see refreshAll).
    /// A cancelled refresh stops the whole run (see refreshAll).
    @MainActor
    static func refreshAllVod(
        _ playlists: [UserPlaylist],
        context: ModelContext,
        onProgress: ((PlaylistRefreshProgress) -> Void)? = nil
    ) async {
        _ = await refreshAllVodReporting(playlists, context: context, onProgress: onProgress)
    }

    /// As `refreshAllVod`, but returns one report per playlist
    /// that refreshed successfully, and calls `onReport` with
    /// each report as it finishes, so On Demand can say how many
    /// titles were added, updated and removed.
    @MainActor
    static func refreshAllVodReporting(
        _ playlists: [UserPlaylist],
        context: ModelContext,
        onProgress: ((PlaylistRefreshProgress) -> Void)? = nil,
        onReport: ((PlaylistRefreshReport) -> Void)? = nil
    ) async -> [PlaylistRefreshReport] {
        var reports: [PlaylistRefreshReport] = []
        for playlist in playlists where playlist.kind.isVod {
            do {
                let report = try await refreshVodReporting(playlist, context: context, onProgress: onProgress)
                reports.append(report)
                onReport?(report)
            } catch let error as PlaylistValidationError {
                playlist.lastFetchError = error.localizedDescription
                try? context.save()
                if case .refreshCancelled = error { break }
            } catch is CancellationError {
                playlist.lastFetchError = "Refresh stopped — nothing was changed. Pull to refresh to try again."
                try? context.save()
                break
            } catch {
                playlist.lastFetchError = error.localizedDescription
                try? context.save()
            }
        }
        return reports
    }

    /// Drop one playlist's sources from every stored film. A film
    /// that keeps a source from another playlist survives, with its
    /// primary re-picked; a film with no sources left is deleted.
    /// Call `save()` after this when it is not followed by a refresh.
    /// Kept for Settings (delete playlist / source).
    @MainActor
    static func deleteFilms(for slug: String, context: ModelContext) {
        guard let stored = try? context.fetch(FetchDescriptor<VodFilm>()) else { return }
        for film in stored {
            let remaining = film.sources.filter { $0.playlistSlug != slug }
            if remaining.isEmpty {
                context.delete(film)
            } else if remaining.count != film.sources.count {
                film.sourcesJSON = VodFilmCoding.encode(remaining)
                film.repickPrimary()
            }
        }
    }

    /// Download a playlist and check it is a real #EXTM3U file, using
    /// the same rule as Add Playlist validation (HTTP 200 + #EXTM3U).
    /// `authorization` is the playlist's `Authorization` header value
    /// (nil for a public playlist) — without it an authenticated
    /// playlist answers 401 and the refresh records that as its
    /// last fetch error, instead of wiping the stored channels.
    static func fetchText(urlString: String, authorization: String? = nil) async throws -> String {
        // XtreamURL builds the request (see M3UValidator.validate):
        // an Xtream get.php URL keeps its query intact and gets no
        // Basic header when its credentials are already in the
        // query; a plain URL keeps the app's User-Agent and the
        // header. The errors below name the host and the cause —
        // a bare "status 403" / TLS one-liner names nothing.
        guard let request = XtreamURL.request(urlString: urlString, authorization: authorization, timeout: 30),
              let url = request.url
        else {
            throw PlaylistValidationError.invalidURL
        }
        if XtreamURL.isPlayerAPI(url) {
            throw PlaylistValidationError.notXtreamAPI
        }
        let step = "Refreshing this playlist"
        let host = XtreamURL.hostDescription(url)
        // A bare Xtream server address with no usable Basic sign-in:
        // see M3UValidator.validate — do not fetch the bare domain.
        if XtreamURL.isBareServer(url) {
            throw PlaylistValidationError.bareXtreamServerNeedsSignIn(host: host, step: step)
        }
        let (data, response): (Data, URLResponse)
        do {
            // AuthenticatedFetch, not URLSession.shared: its delegate
            // re-adds Authorization on a same-host redirect, which
            // URLSession.shared strips (see AuthenticatedFetch.swift).
            // dataWithCloudflareRetry: a Cloudflare block page gets
            // one identical retry, logged to the proxy log.
            (data, response) = try await AuthenticatedFetch.dataWithCloudflareRetry(for: request)
        } catch {
            throw PlaylistValidationError.requestFailed(
                underlying: error, host: host, step: step,
                advice: XtreamURL.transportAdvice(for: error, url: url))
        }
        guard let http = response as? HTTPURLResponse else {
            throw PlaylistValidationError.requestFailed(
                underlying: URLError(.badServerResponse), host: host, step: step,
                advice: "The server at \(host) did not answer with a playlist.")
        }
        guard http.statusCode == 200 else {
            let redirectedTo = AuthenticatedFetch.redirectedCrossHost(request: request, response: response)
            let authSent = request.value(forHTTPHeaderField: "Authorization") != nil
            // Whether the get.php URL being refreshed was built by
            // the app from a bare server address + the saved
            // sign-in (see XtreamURL.statusDetail): the user never
            // typed that URL, so the 403 advice must not tell
            // them to check credentials "in the playlist URL
            // itself". A Cloudflare block page overrides both —
            // Cloudflare answered before the panel saw anything.
            let constructedFromBareServer = URL(string: urlString.trimmingCharacters(in: .whitespacesAndNewlines))
                .map(XtreamURL.isBareServer) ?? false
            let advice = XtreamURL.cloudflareBlockDetail(host: host, data: data)
                ?? XtreamURL.statusDetail(code: http.statusCode, url: url, authSent: authSent, redirectedTo: redirectedTo, constructedFromBareServer: constructedFromBareServer)
            throw PlaylistValidationError.badStatus(
                code: http.statusCode, host: host, step: step,
                advice: advice)
        }
        guard let text = String(data: data, encoding: .utf8),
              text.contains("#EXTM3U")
        else {
            throw PlaylistValidationError.notAPlaylist
        }
        return text
    }
}

#if os(iOS)
/// Completion signal for the film dedupe pass (see
/// FilmDedupe.swift): how many passes have completed WITH
/// store changes. The pass runs post-entry and after every
/// film refresh, on its background actor, and until this
/// signal existed nothing told the views it had landed —
/// On Demand holds its catalog in @State, paged BEFORE the
/// post-entry pass finished, so the duplicates the pass had
/// just merged stayed on screen for the whole visit (the
/// held rows were deleted under it besides). On Demand
/// observes this count and treats a bump as a load
/// boundary: one re-page, one rebuild, rails included (see
/// RailFreeze). A pass that changed nothing does not bump
/// the count — no reload is owed for a no-op. Follows the
/// PlaylistRefreshStatus pattern: a shared ObservableObject
/// the views observe with @StateObject.
@MainActor
final class FilmDedupeCompletion: ObservableObject {
    static let shared = FilmDedupeCompletion()

    @Published private(set) var changedPasses = 0

    /// Record one finished pass. Only a pass that actually
    /// merged entries counts: entriesMerged covers merges
    /// and lone-row re-keys, both of which rewrite the
    /// store the catalog reads.
    func record(outcome: FilmDedupeOutcome) {
        if outcome.entriesMerged > 0 { changedPasses += 1 }
    }
}
#endif // os(iOS)

/// Single-flight coordinator for the projection backfills:
/// one run per kind at a time, app-wide. A second caller while
/// a run is in flight awaits the SAME run; a caller after it
/// finished starts a fresh one (which finds no stale rows and
/// returns). This is what lets the launch preload and the tabs
/// share the backfills without ever running them twice at
/// once — and without a "done" flag that could go stale when
/// new stale rows arrive (a refresh storing pre-projection
/// rows is rewritten by the diff anyway; the fetch is the
/// test, not a boolean).
@MainActor
final class BackfillCoordinator {
    static let shared = BackfillCoordinator()

    private var tasks: [String: Task<Void, Never>] = [:]

    func runOnce(kind: String, _ work: @escaping @MainActor () async -> Void) async {
        if let inFlight = tasks[kind] {
            await inFlight.value
            return
        }
        let task = Task { await work() }
        tasks[kind] = task
        await task.value
        tasks[kind] = nil
    }
}

/// App-wide state for playlist refreshes in flight, shared by the
/// Guide and On Demand. A refresh runs in its own job, not in the
/// view that started it (see PlaylistLoader.runOncePerSlug), so its
/// progress must not live in that view's @State: the banner would
/// die with the view when the user switches tabs, even though the
/// refresh keeps going. The loader publishes every throttled
/// progress report here, keyed by playlist slug, and clears it
/// when that playlist's refresh ends — so whichever tab the user
/// is on shows the refresh that is actually running, with a
/// Cancel that stops the loader job itself (see
/// PlaylistLoader.cancelRefresh). Follows the VpnMonitor /
/// ICloudSettingsSync pattern: a shared ObservableObject the
/// views observe with @StateObject.
@MainActor
final class PlaylistRefreshStatus: ObservableObject {
    static let shared = PlaylistRefreshStatus()

    /// Latest throttled progress per playlist slug, while that
    /// playlist's refresh runs. Empty when nothing is refreshing.
    @Published private(set) var progressBySlug: [String: PlaylistLoader.PlaylistRefreshProgress] = [:]

    /// The progress to show for these playlists, if any of them
    /// is refreshing — the first match, in the caller's order.
    func progress(for slugs: [String]) -> PlaylistLoader.PlaylistRefreshProgress? {
        slugs.compactMap { progressBySlug[$0] }.first
    }

    func update(_ progress: PlaylistLoader.PlaylistRefreshProgress, slug: String) {
        progressBySlug[slug] = progress
    }

    func clear(slug: String) {
        progressBySlug[slug] = nil
    }
}
