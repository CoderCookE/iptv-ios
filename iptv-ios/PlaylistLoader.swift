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
// the end, same toggles and filters. A playlist over
// `maxEntriesPerRefresh` entries stops with a plain error naming
// the count it reached, instead of freezing.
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
// that are fixed here (see runOncePerSlug / parsePlaylistText):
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

    /// Most entries parsed from one playlist in one refresh. A
    /// full Xtream playlist is tens of thousands; 100,000 leaves
    /// that room and still bounds the parse + ingest to something
    /// a phone finishes. Past it the refresh stops with
    /// `playlistTooLarge` instead of growing without bound.
    static let maxEntriesPerRefresh = 100_000

    /// Rows written per SwiftData save while ingesting a refresh.
    /// One save of the whole playlist was the memory spike — but
    /// 500 was too small the other way: every save re-renders the
    /// Guide / On Demand, each recomputing its groupings over
    /// every stored channel and programme, so a 50,000-entry
    /// playlist paid for ~100 full re-renders on the main thread
    /// and the CPU sat at 100% for the whole ingest. 5,000 keeps
    /// each transaction bounded while cutting that to ~10. The
    /// diff ingest (PlaylistRefreshDiff) batches on this too.
    static let ingestBatchSize = 5000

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
    /// parsePlaylistText) and the diff at the next batch.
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
        let input = PlaylistParseInput(playlist: playlist)
        let name = playlist.name
        // Rows written so far, for the cancel message: the diff
        // reports its batch counts through this closure, so a
        // refresh cancelled mid-diff still says how far it got.
        var writtenSoFar = 0
        var lastReportAt = Date.distantPast
        var lastReportPhase: PlaylistRefreshProgress.Phase?
        let report: (PlaylistRefreshProgress.Phase, Int, Int) -> Void = { phase, completed, total in
            if phase == .storingChannels || phase == .storingFilms {
                writtenSoFar = completed
            }
            let now = Date()
            guard phase != lastReportPhase || completed >= total
                    || now.timeIntervalSince(lastReportAt) >= 0.25
            else { return }
            lastReportPhase = phase
            lastReportAt = now
            onProgress?(PlaylistRefreshProgress(playlistName: name, phase: phase, completed: completed, total: total))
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
        // refresh is (see parsePlaylistText).
        let isLive = playlist.kind.isLive
        let isVod = playlist.kind.isVod
        let isBoth = playlist.kind == .both
        let parsed = try await parsePlaylistText(
            text: text, input: input,
            parseChannels: isLive, liveOnly: isBoth,
            parseFilms: isVod, excludeHls: isBoth)
        try Task.checkCancellation()
        let channels = parsed.0
        let films = parsed.1
        guard !channels.isEmpty || !films.isEmpty else {
            // A pure VOD playlist with nothing parsed has no
            // films, not no channels — say so (see
            // PlaylistValidationError.emptyVodPlaylist).
            throw playlist.kind.isVod
                ? PlaylistValidationError.emptyVodPlaylist
                : PlaylistValidationError.emptyPlaylist
        }
        let total = channels.count + films.count
        var added = 0
        var updated = 0
        var removed = 0
        var wasIncremental = false
        do {
            if isLive {
                let result = try await PlaylistRefreshDiff.applyChannels(
                    channels, slug: playlist.slug, context: context, report: report)
                added += result.added
                updated += result.updated
                removed += result.removed
                wasIncremental = wasIncremental || result.wasIncremental
            }
            if isVod {
                let result = try await PlaylistRefreshDiff.applyFilms(
                    films, slug: playlist.slug, context: context, report: report)
                added += result.added
                updated += result.updated
                removed += result.removed
                wasIncremental = wasIncremental || result.wasIncremental
            }
        } catch is CancellationError {
            throw PlaylistValidationError.refreshCancelled(stored: writtenSoFar, total: total)
        }
        playlist.lastFetchedAt = Date()
        playlist.lastFetchError = nil
        try context.save()
        return PlaylistRefreshReport(
            playlistName: name,
            added: added,
            updated: updated,
            removed: removed,
            total: total,
            wasIncremental: wasIncremental
        )
    }

    /// Parse playlist text off the main thread, and make the parse
    /// actually stop when the refresh is cancelled. The old code
    /// awaited a detached task's value and nothing ever cancelled
    /// that task: cancelling the refresh only stopped the code
    /// waiting for it, while the parse kept burning a full core to
    /// completion — and every re-trigger stacked another parser
    /// alongside it, which is how the CPU sat at 100% while the
    /// parse reported itself "cancelled". Here the parse task is
    /// cancelled explicitly when the waiting task is cancelled
    /// (withTaskCancellationHandler), and both parsers check
    /// Task.isCancelled every 256 lines, so a cancelled parse
    /// stops within a few hundred lines instead of running out
    /// the whole file. Only Sendable values cross into the
    /// detached task (the text, the snapshot, plain Bools) —
    /// never the @Model row.
    static func parsePlaylistText(
        text: String,
        input: PlaylistParseInput,
        parseChannels: Bool,
        liveOnly: Bool,
        parseFilms: Bool,
        excludeHls: Bool
    ) async throws -> ([M3UParser.ParsedChannel], [VodParser.ParsedFilm]) {
        let parseTask = Task.detached(priority: .userInitiated) {
            let channels = parseChannels
                ? try M3UParser.parse(text: text, input: input, liveOnly: liveOnly, limit: maxEntriesPerRefresh)
                : []
            let films = parseFilms
                ? try VodParser.parse(text: text, input: input, excludeHls: excludeHls, limit: maxEntriesPerRefresh)
                : []
            return (channels, films)
        }
        return try await withTaskCancellationHandler {
            try await parseTask.value
        } onCancel: {
            parseTask.cancel()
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
        let input = PlaylistParseInput(playlist: playlist)
        let name = playlist.name
        var writtenSoFar = 0
        var lastReportAt = Date.distantPast
        var lastReportPhase: PlaylistRefreshProgress.Phase?
        let report: (PlaylistRefreshProgress.Phase, Int, Int) -> Void = { phase, completed, total in
            if phase == .storingFilms {
                writtenSoFar = completed
            }
            let now = Date()
            guard phase != lastReportPhase || completed >= total
                    || now.timeIntervalSince(lastReportAt) >= 0.25
            else { return }
            lastReportPhase = phase
            lastReportAt = now
            onProgress?(PlaylistRefreshProgress(playlistName: name, phase: phase, completed: completed, total: total))
        }
        report(.downloading, 0, 0)
        let text = try await fetchText(
            urlString: playlist.url,
            authorization: KeychainHelper.authorizationHeader(for: playlist))
        try Task.checkCancellation()
        report(.parsing, 0, 0)
        // Parse off the main thread, as in refresh().
        let parsed = try await parsePlaylistText(
            text: text, input: input,
            parseChannels: false, liveOnly: false,
            parseFilms: true, excludeHls: false)
        try Task.checkCancellation()
        let films = parsed.1
        guard !films.isEmpty else {
            throw PlaylistValidationError.emptyVodPlaylist
        }
        let total = films.count
        let diff: PlaylistRefreshDiff.DiffResult
        do {
            diff = try await PlaylistRefreshDiff.applyFilms(
                films, slug: playlist.slug, context: context, report: report)
        } catch is CancellationError {
            throw PlaylistValidationError.refreshCancelled(stored: writtenSoFar, total: total)
        }
        playlist.lastFetchedAt = Date()
        playlist.lastFetchError = nil
        try context.save()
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
