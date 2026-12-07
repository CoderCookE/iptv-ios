// M3UValidator.swift
//
// Validates a playlist URL the user pastes in, and imports a config file
// in the web app's config/playlists.json format. Validation is the same
// rule the web app's Add Playlist uses: the URL must answer HTTP 200 and
// the body must be a valid #EXTM3U playlist.

import Foundation

enum PlaylistValidationError: LocalizedError {
    case invalidURL
    /// A transport failure fetching the playlist. `host` is
    /// `host[:port]` only — never the full URL, so no password can
    /// leak into the message. `step` is what was being done
    /// ("Checking this playlist" / "Refreshing this playlist").
    /// `advice` is the plain-language cause and next step (see
    /// XtreamURL.transportAdvice) — a bare
    /// "A TLS error caused the secure connection to fail" names
    /// nothing, so the advice replaces it.
    case requestFailed(underlying: Error, host: String, step: String, advice: String)
    /// A non-200 answer. `advice` is the plain-language cause and
    /// next step (see XtreamURL.statusDetail) — a bare "status 403
    /// instead of 200" names no host and no cause.
    case badStatus(code: Int, host: String, step: String, advice: String)
    case notAPlaylist
    case emptyPlaylist
    /// A VOD playlist that loaded but parsed to no playable films.
    /// Separate from `emptyPlaylist` (a live playlist with no
    /// channels) so a VOD load failure never tells the user the
    /// playlist "has no channels in it" — that sent Eric looking
    /// for a channel problem when the film list was simply empty.
    case emptyVodPlaylist
    /// A playlist over PlaylistLoader.maxEntriesPerRefresh entries:
    /// the refresh stopped at `count` instead of growing without
    /// bound and freezing. The previously stored channels and
    /// films are untouched — the parse runs before any stored row
    /// is deleted.
    case playlistTooLarge(count: Int, limit: Int)
    /// A refresh the user cancelled (or that was superseded by a
    /// newer refresh) part-way through ingest: `stored` of
    /// `total` new entries were already saved. The list may be
    /// incomplete until the next refresh finishes.
    case refreshCancelled(stored: Int, total: Int)
    /// An Xtream API URL (`player_api.php`) returns JSON, not a
    /// playlist — it can never validate as #EXTM3U. Point at the
    /// `get.php` playlist URL instead of a bare "not a playlist".
    case notXtreamAPI
    /// A bare Xtream server address (`https://panel.example.com`,
    /// no path) with no usable Basic sign-in: the app cannot build
    /// the `get.php` playlist URL without a username and password,
    /// and the bare address itself is not a playlist (fetching it
    /// returns the panel's landing page or 403). Thrown instead of
    /// fetching the bare domain.
    case bareXtreamServerNeedsSignIn(host: String, step: String)

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "That doesn't look like a playlist URL. It should start with http:// or https:// and end in .m3u or .m3u8."
        case .requestFailed(_, let host, let step, let advice):
            return "\(step) — \(host): \(advice)"
        case .badStatus(let code, let host, let step, let advice):
            return "\(step) — \(host): the server answered with status \(code) instead of 200. \(advice)"
        case .notAPlaylist:
            return "That URL didn't return a playlist — the file must start with #EXTM3U."
        case .emptyPlaylist:
            return "That playlist is valid but has no channels in it."
        case .emptyVodPlaylist:
            return "That playlist loaded but has no playable films in it."
        case .playlistTooLarge(let count, let limit):
            return "That playlist has more than \(limit) entries — the refresh stopped after \(count.formatted()) instead of freezing, and the channels and films already stored are untouched. Use a smaller playlist, or split it, to load it here."
        case .refreshCancelled(let stored, let total):
            return "Refresh stopped part-way — \(stored.formatted()) of \(total.formatted()) new entries were saved. Pull to refresh to finish; the list may be incomplete until then."
        case .notXtreamAPI:
            return "That is an Xtream API URL (player_api.php), not a playlist — it returns JSON, not #EXTM3U. Use the get.php playlist URL instead: …/get.php?username=…&password=…&type=m3u_plus&output=m3u8, with the username and password in the address."
        case .bareXtreamServerNeedsSignIn(let host, let step):
            return "\(step) — \(host): that is an Xtream server address, not a playlist — add the username and password in the playlist's sign-in, and the app will fetch get.php from this server with them. The bare address alone cannot be fetched as a playlist."
        }
    }
}

enum M3UValidator {
    /// Fetches the URL and checks it is a real #EXTM3U playlist.
    /// Returns the number of entries (#EXTINF lines) found.
    /// `authorization` is the `Authorization` header value to send
    /// (nil for a public playlist) — an authenticated playlist
    /// answers 401 without it, so Add Playlist passes the
    /// credentials the user just typed before the playlist exists.
    static func validate(urlString: String, authorization: String? = nil) async throws -> Int {
        // XtreamURL builds the request: an Xtream get.php URL keeps
        // its query intact (re-encoded, so a password containing
        // `&` / `=` / `+` does not split it) and gets no Basic
        // header when its credentials are already in the query.
        // A plain URL keeps the app's User-Agent and the header.
        guard let request = XtreamURL.request(urlString: urlString, authorization: authorization, timeout: 20),
              let url = request.url
        else {
            throw PlaylistValidationError.invalidURL
        }
        if XtreamURL.isPlayerAPI(url) {
            throw PlaylistValidationError.notXtreamAPI
        }
        let step = "Checking this playlist"
        let host = XtreamURL.hostDescription(url)
        // A bare Xtream server address with no usable Basic sign-in:
        // XtreamURL.request could not build a get.php URL from it
        // (it needs the username/password), so do not fetch the bare
        // domain — it is not a playlist and answers 403. When a
        // Basic sign-in was supplied, request() already built the
        // get.php URL, so `url` is get.php here and this never fires.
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
            // Whether the get.php URL being checked was built by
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
        let entries = text.components(separatedBy: "\n").filter { $0.hasPrefix("#EXTINF") }.count
        guard entries > 0 else { throw PlaylistValidationError.emptyPlaylist }
        return entries
    }
}

/// One playlist entry in a config file, matching the web app's
/// config/playlists.json shape. Imported entries are the *user's own*
/// playlists — the iOS app ships with no config file of its own.
///
/// `kind` is "live" (HLS channels for the Guide), "vod" (direct
/// film files for On Demand), or "both" (a playlist holding both:
/// entries are split at import/load time — direct video files
/// become films, HLS streams and other entries become channels;
/// .m3u8 entries are always channels in a `both` playlist).
/// Unknown kinds fall back to "live" on import.
/// `auth` is optional: when present, its credentials are moved to
/// the Keychain on import and never stored in SwiftData. The config
/// file itself is plain text the user copies onto the phone, so
/// credentials in it are plain text there — the app says so in
/// Settings and in the README, and the file should be deleted from
/// the phone after import.
struct WebConfigPlaylist: Decodable {
    var id: String
    var name: String
    var url: String
    var kind: String?
    var enabled: Bool?
    var country: String?
    var category: String?
    var epgUrl: String?
    var epgLabel: String?
    var auth: WebConfigAuth?
}

/// Optional auth for one config-file playlist entry. `kind` is
/// "basic" (username + password) or "bearer" (token, or a full
/// "Scheme value" Authorization header). Unknown kinds are ignored
/// on import — the playlist is still added, without auth.
struct WebConfigAuth: Decodable {
    var kind: String?
    var username: String?
    var password: String?
    var token: String?
}

/// One entry of a config file's `onDemandSources` array
/// (version 2), matching the web app's config/playlists.json frozen
/// schema exactly — field names are the config's, do not rename
/// them. Common fields on every entry: id, type ("m3u" |
/// "archive_collection" | "archive_api"), name, enabled,
/// mediaType, licenseFilter, licenseFilterQuery (the exact Solr
/// clause, or null) and notes. `m3u` adds playlistId (the id of the
/// entry in `playlists` — the URL lives only there);
/// `archive_collection` adds collection and kind; `archive_api`
/// adds apiBaseUrl and seedQueries.
struct WebConfigSource: Decodable {
    var id: String
    var type: String
    var name: String
    var enabled: Bool?
    var mediaType: String?
    var licenseFilter: String?
    var licenseFilterQuery: String?
    var notes: String?
    var playlistId: String?
    var collection: String?
    var kind: String?
    var apiBaseUrl: String?
    var seedQueries: [String]?
}

struct WebConfigFile: Decodable {
    var version: Int?
    var playlists: [WebConfigPlaylist]
    var onDemandSources: [WebConfigSource]?
}
