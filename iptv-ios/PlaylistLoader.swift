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

import Foundation
import SwiftData

enum PlaylistLoader {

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
    @MainActor
    static func refresh(_ playlist: UserPlaylist, context: ModelContext) async throws -> Int {
        let text = try await fetchText(
            urlString: playlist.url,
            authorization: KeychainHelper.authorizationHeader(for: playlist))
        let isBoth = playlist.kind == .both
        let channels = playlist.kind.isLive
            ? M3UParser.parse(text: text, playlist: playlist, liveOnly: isBoth)
            : []
        let films = playlist.kind.isVod
            ? VodParser.parse(text: text, playlist: playlist, excludeHls: isBoth)
            : []
        guard !channels.isEmpty || !films.isEmpty else {
            // A pure VOD playlist with nothing parsed has no
            // films, not no channels — say so (see
            // PlaylistValidationError.emptyVodPlaylist).
            throw playlist.kind.isVod
                ? PlaylistValidationError.emptyVodPlaylist
                : PlaylistValidationError.emptyPlaylist
        }
        if playlist.kind.isLive {
            deleteChannels(for: playlist.slug, context: context)
            for entry in channels {
                context.insert(GuideChannel(
                    key: entry.key,
                    playlistSlug: playlist.slug,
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
        }
        if playlist.kind.isVod {
            // Drop this playlist's sources first, so a re-fetch
            // never duplicates them; films that keep another source
            // survive.
            deleteFilms(for: playlist.slug, context: context)
            mergeParsedFilms(films, context: context)
        }
        playlist.lastFetchedAt = Date()
        playlist.lastFetchError = nil
        try context.save()
        return channels.count + films.count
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
    @MainActor
    static func refreshAll(_ playlists: [UserPlaylist], context: ModelContext) async {
        for playlist in playlists where playlist.kind.isLive {
            do {
                _ = try await refresh(playlist, context: context)
            } catch {
                playlist.lastFetchError = error.localizedDescription
                try? context.save()
            }
        }
    }

    /// Delete every stored channel belonging to one playlist.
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
    @MainActor
    static func refreshVod(_ playlist: UserPlaylist, context: ModelContext) async throws -> Int {
        if playlist.kind == .both {
            // One fetch, both sides: refresh() stores the channels
            // too, so the Guide picks them up without a second
            // download when On Demand loads first.
            return try await refresh(playlist, context: context)
        }
        let text = try await fetchText(
            urlString: playlist.url,
            authorization: KeychainHelper.authorizationHeader(for: playlist))
        let parsed = VodParser.parse(text: text, playlist: playlist)
        guard !parsed.isEmpty else {
            throw PlaylistValidationError.emptyVodPlaylist
        }
        // Drop this playlist's sources first, so a re-fetch never
        // duplicates them; films that keep another source survive.
        deleteFilms(for: playlist.slug, context: context)
        mergeParsedFilms(parsed, context: context)
        playlist.lastFetchedAt = Date()
        playlist.lastFetchError = nil
        try context.save()
        return parsed.count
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
    @MainActor
    static func mergeParsedFilms(_ parsed: [VodParser.ParsedFilm], context: ModelContext) {
        for entry in parsed {
            let key = entry.key
            if let existing = try? context.fetch(FetchDescriptor<VodFilm>(
                predicate: #Predicate { $0.key == key }
            )).first {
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
                context.insert(VodFilm(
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
                ))
            }
        }
    }

    /// Re-fetch every enabled VOD playlist. One playlist failing does
    /// not stop the others; failures are recorded on each playlist.
    /// Callers pass the already-filtered list (see refreshAll).
    @MainActor
    static func refreshAllVod(_ playlists: [UserPlaylist], context: ModelContext) async {
        for playlist in playlists where playlist.kind.isVod {
            do {
                _ = try await refreshVod(playlist, context: context)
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
