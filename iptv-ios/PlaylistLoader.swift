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
    /// One save of the whole playlist was the memory spike; 500
    /// keeps each transaction small while keeping the number of
    /// @Query re-renders (one per save) low enough to stay smooth.
    static let ingestBatchSize = 500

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
    @MainActor
    static func refresh(
        _ playlist: UserPlaylist,
        context: ModelContext,
        onProgress: ((PlaylistRefreshProgress) -> Void)? = nil
    ) async throws -> Int {
        let input = PlaylistParseInput(playlist: playlist)
        let name = playlist.name
        let report: (PlaylistRefreshProgress.Phase, Int, Int) -> Void = { phase, completed, total in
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
        // @Model row. A detached task does not inherit
        // cancellation, so a cancel during the parse only takes
        // effect when it returns (checked below, before any
        // stored row is touched); the parse itself never blocks
        // the UI while it runs.
        let isLive = playlist.kind.isLive
        let isVod = playlist.kind.isVod
        let isBoth = playlist.kind == .both
        let parsed = try await Task.detached(priority: .userInitiated) {
            let channels = isLive
                ? try M3UParser.parse(text: text, input: input, liveOnly: isBoth, limit: maxEntriesPerRefresh)
                : []
            let films = isVod
                ? try VodParser.parse(text: text, input: input, excludeHls: isBoth, limit: maxEntriesPerRefresh)
                : []
            return (channels, films)
        }.value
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
        var stored = 0
        do {
            if isLive {
                try await deleteChannelsBatched(for: playlist.slug, context: context, report: report)
                stored += try await insertChannelsBatched(channels, slug: playlist.slug, context: context, report: report)
            }
            if isVod {
                // Drop this playlist's sources first, so a re-fetch
                // never duplicates them; films that keep another source
                // survive.
                try await deleteFilmsBatched(for: playlist.slug, context: context, report: report)
                stored += try await mergeParsedFilmsBatched(films, context: context, report: report)
            }
        } catch is CancellationError {
            throw PlaylistValidationError.refreshCancelled(stored: stored, total: total)
        }
        playlist.lastFetchedAt = Date()
        playlist.lastFetchError = nil
        try context.save()
        return total
    }

    /// Re-fetch every enabled live playlist. One playlist failing does
    /// not stop the others; failures are recorded on each playlist.
    /// Callers pass the already-filtered list (the Guide's live
    /// playlists for the active profile) — this does not re-check
    /// isEnabled here, because a profile can switch a playlist on
    /// whose row is off, and re-checking would silently skip it.
    /// A `both` playlist refreshed here also stores its films, and
    /// one refreshed from On Demand also stores its channels — a
    /// playlist refreshed from both tabs in one session is fetched
    /// twice, once per tab, which is the same as any playlist
    /// refreshed from two places today.
    /// A cancelled refresh stops the whole run instead of moving on
    /// to the next playlist: the user asked it to stop, and the
    /// next playlist would start the same long job again.
    @MainActor
    static func refreshAll(
        _ playlists: [UserPlaylist],
        context: ModelContext,
        onProgress: ((PlaylistRefreshProgress) -> Void)? = nil
    ) async {
        for playlist in playlists where playlist.kind.isLive {
            do {
                _ = try await refresh(playlist, context: context, onProgress: onProgress)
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
    }

    /// Delete every stored channel belonging to one playlist.
    /// Kept for Settings (delete playlist), where the list is
    /// dropped wholesale and there is no progress to show — the
    /// refresh path uses `deleteChannelsBatched` instead.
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

    /// Delete one playlist's stored channels in batches, saving
    /// and yielding between them so a 30,000-row playlist does
    /// not delete in one main-thread transaction. Returns how
    /// many rows were deleted. The refresh parses first, so a
    /// failed download or parse never reaches this — a failure
    /// before it leaves the old rows untouched, as before.
    @MainActor
    private static func deleteChannelsBatched(
        for slug: String,
        context: ModelContext,
        report: (PlaylistRefreshProgress.Phase, Int, Int) -> Void
    ) async throws -> Int {
        guard let stored = try? context.fetch(FetchDescriptor<GuideChannel>(
            predicate: #Predicate { $0.playlistSlug == slug }
        )) else { return 0 }
        guard !stored.isEmpty else { return 0 }
        var deleted = 0
        for start in stride(from: 0, to: stored.count, by: ingestBatchSize) {
            try Task.checkCancellation()
            let end = min(start + ingestBatchSize, stored.count)
            for channel in stored[start..<end] {
                context.delete(channel)
            }
            try context.save()
            deleted = end
            report(.clearing, deleted, stored.count)
            await Task.yield()
        }
        return deleted
    }

    /// Insert parsed channels in batches, saving and yielding
    /// between them. Returns how many were inserted.
    @MainActor
    private static func insertChannelsBatched(
        _ entries: [M3UParser.ParsedChannel],
        slug: String,
        context: ModelContext,
        report: (PlaylistRefreshProgress.Phase, Int, Int) -> Void
    ) async throws -> Int {
        var done = 0
        for start in stride(from: 0, to: entries.count, by: ingestBatchSize) {
            try Task.checkCancellation()
            let end = min(start + ingestBatchSize, entries.count)
            for entry in entries[start..<end] {
                context.insert(GuideChannel(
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
                    origins: entry.origins
                ))
            }
            try context.save()
            done = end
            report(.storingChannels, done, entries.count)
            await Task.yield()
        }
        return done
    }

    // MARK: - On Demand (Checkpoint 4)

    /// Fetch one VOD playlist's films and store them, merging with
    /// films already stored from other playlists. Returns the number
    /// of films parsed from this playlist. Throws on a network or
    /// parse failure, leaving the previously stored films untouched.
    /// `onProgress` and cancellation behave as in `refresh`.
    @MainActor
    static func refreshVod(
        _ playlist: UserPlaylist,
        context: ModelContext,
        onProgress: ((PlaylistRefreshProgress) -> Void)? = nil
    ) async throws -> Int {
        if playlist.kind == .both {
            // One fetch, both sides: refresh() stores the channels
            // too, so the Guide picks them up without a second
            // download when On Demand loads first.
            return try await refresh(playlist, context: context, onProgress: onProgress)
        }
        let input = PlaylistParseInput(playlist: playlist)
        let name = playlist.name
        let report: (PlaylistRefreshProgress.Phase, Int, Int) -> Void = { phase, completed, total in
            onProgress?(PlaylistRefreshProgress(playlistName: name, phase: phase, completed: completed, total: total))
        }
        report(.downloading, 0, 0)
        let text = try await fetchText(
            urlString: playlist.url,
            authorization: KeychainHelper.authorizationHeader(for: playlist))
        try Task.checkCancellation()
        report(.parsing, 0, 0)
        // Parse off the main thread, as in refresh().
        let parsed = try await Task.detached(priority: .userInitiated) {
            try VodParser.parse(text: text, input: input, limit: maxEntriesPerRefresh)
        }.value
        try Task.checkCancellation()
        guard !parsed.isEmpty else {
            throw PlaylistValidationError.emptyVodPlaylist
        }
        let total = parsed.count
        var stored = 0
        do {
            // Drop this playlist's sources first, so a re-fetch never
            // duplicates them; films that keep another source survive.
            try await deleteFilmsBatched(for: playlist.slug, context: context, report: report)
            stored += try await mergeParsedFilmsBatched(parsed, context: context, report: report)
        } catch is CancellationError {
            throw PlaylistValidationError.refreshCancelled(stored: stored, total: total)
        }
        playlist.lastFetchedAt = Date()
        playlist.lastFetchError = nil
        try context.save()
        return total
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

    /// Merge parsed films in batches, saving and yielding between
    /// them. Returns how many parsed films were processed.
    @MainActor
    private static func mergeParsedFilmsBatched(
        _ parsed: [VodParser.ParsedFilm],
        context: ModelContext,
        report: (PlaylistRefreshProgress.Phase, Int, Int) -> Void
    ) async throws -> Int {
        var byKey = storedFilmsByKey(context: context)
        var done = 0
        for start in stride(from: 0, to: parsed.count, by: ingestBatchSize) {
            try Task.checkCancellation()
            let end = min(start + ingestBatchSize, parsed.count)
            for entry in parsed[start..<end] {
                mergeOneParsedFilm(entry, byKey: &byKey, context: context)
            }
            try context.save()
            done = end
            report(.storingFilms, done, parsed.count)
            await Task.yield()
        }
        return done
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
        for playlist in playlists where playlist.kind.isVod {
            do {
                _ = try await refreshVod(playlist, context: context, onProgress: onProgress)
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
    }

    /// Drop one playlist's sources from every stored film. A film
    /// that keeps a source from another playlist survives, with its
    /// primary re-picked; a film with no sources left is deleted.
    /// Call `save()` after this when it is not followed by a refresh.
    /// Kept for Settings (delete playlist / source) — the refresh
    /// path uses `deleteFilmsBatched` instead.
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

    /// Drop one playlist's sources from every stored film, in
    /// batches with a save and a yield between them. Returns how
    /// many stored films were visited.
    @MainActor
    private static func deleteFilmsBatched(
        for slug: String,
        context: ModelContext,
        report: (PlaylistRefreshProgress.Phase, Int, Int) -> Void
    ) async throws -> Int {
        guard let stored = try? context.fetch(FetchDescriptor<VodFilm>()) else { return 0 }
        guard !stored.isEmpty else { return 0 }
        var done = 0
        for start in stride(from: 0, to: stored.count, by: ingestBatchSize) {
            try Task.checkCancellation()
            let end = min(start + ingestBatchSize, stored.count)
            for film in stored[start..<end] {
                let remaining = film.sources.filter { $0.playlistSlug != slug }
                if remaining.isEmpty {
                    context.delete(film)
                } else if remaining.count != film.sources.count {
                    film.sourcesJSON = VodFilmCoding.encode(remaining)
                    film.repickPrimary()
                }
            }
            try context.save()
            done = end
            report(.clearing, done, stored.count)
            await Task.yield()
        }
        return done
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
