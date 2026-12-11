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
        case .refreshCancelled(let stored, let total):
            return "Refresh stopped part-way — \(stored.formatted()) of \(total.formatted()) new entries were saved. Pull to refresh to finish; the list may be incomplete until then."
        case .notXtreamAPI:
            return "That is an Xtream API URL (player_api.php), not a playlist — it returns JSON, not #EXTM3U. Use the get.php playlist URL instead: …/get.php?username=…&password=…&type=m3u_plus&output=m3u8, with the username and password in the address."
        case .bareXtreamServerNeedsSignIn(let host, let step):
            return "\(step) — \(host): that is an Xtream server address, not a playlist — add the username and password in the playlist's sign-in, and the app will fetch get.php from this server with them. The bare address alone cannot be fetched as a playlist."
        }
    }
}

/// The validation scan as a pure byte state machine
/// (Dec 11, 2026, Eric: "The AppleTv app freezes when
/// you add new source"). Validation used to download
/// the WHOLE playlist into Data, build a whole String
/// beside it, then components(separatedBy:) it into an
/// array of every line - on the main actor, because
/// neither this file nor the forms' Task opted out of
/// the project's MainActor default. A panel playlist is
/// tens of megabytes; on the A8 Apple TV that is a
/// frozen remote for as long as the scan takes, with
/// three whole-file copies against 2 GB. Ingest learned
/// this on Dec 10 (a payload is a file, never whole
/// Data beside a whole String); validation was the one
/// fetch that still did it, in front of the duty-cycled
/// machinery, so the freeze happened before any of
/// that could help.
///
/// Now the payload is a downloaded file, read in bounded
/// chunks off the main actor, and this machine answers
/// the only two questions validation asks: is #EXTM3U
/// in it, and how many lines start with #EXTINF. Chunk
/// boundaries are invisible to it (a marker split
/// across chunks still matches), pinned by tests.
nonisolated struct PlaylistValidationScanV2: Equatable, Sendable {
    private(set) var sawHeader = false
    private(set) var entries = 0
    private var headerMatched = 0
    private var atLineStart = true
    private var entryMatched = 0

    private static let header = Array("#EXTM3U".utf8)
    private static let entry = Array("#EXTINF".utf8)

    mutating func consume(_ chunk: Data) {
        for byte in chunk {
            // #EXTM3U anywhere (the old contains() rule).
            // "#" occurs only at the marker's start, so a
            // mismatch restarts at one or zero, exactly.
            if !sawHeader {
                if byte == Self.header[headerMatched] {
                    headerMatched += 1
                    if headerMatched == Self.header.count {
                        sawHeader = true
                        headerMatched = 0
                    }
                } else {
                    headerMatched = byte == Self.header[0] ? 1 : 0
                }
            }
            if byte == UInt8(ascii: "\n") {
                atLineStart = true
                entryMatched = 0
                continue
            }
            guard atLineStart else { continue }
            if byte == Self.entry[entryMatched] {
                entryMatched += 1
                if entryMatched == Self.entry.count {
                    entries += 1
                    atLineStart = false
                    entryMatched = 0
                }
            } else {
                atLineStart = false
                entryMatched = 0
            }
        }
    }
}

enum M3UValidator {
    /// Bounded read size for the validation scan: big
    /// enough that a panel file is hundreds of reads,
    /// small enough to be nothing on the A8.
    nonisolated static let scanChunkBytes = 256 * 1024

    /// Fetches the URL and checks it is a real #EXTM3U playlist.
    /// Returns the number of entries (#EXTINF lines) found.
    /// `authorization` is the `Authorization` header value to send
    /// (nil for a public playlist) — an authenticated playlist
    /// answers 401 without it, so Add Playlist passes the
    /// credentials the user just typed before the playlist exists.
    ///
    /// @concurrent + a downloaded file + a chunked scan
    /// (Dec 11, 2026 freeze, see PlaylistValidationScanV2):
    /// no synchronous segment of this runs on the main
    /// actor, the payload never exists in memory whole,
    /// and cancellation is honoured between chunks, so
    /// closing the form stops the check instead of
    /// adding a source behind the user's back.
    @concurrent
    nonisolated static func validate(urlString: String, authorization: String? = nil) async throws -> Int {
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
        let downloaded: (file: URL, response: URLResponse)
        do {
            downloaded = try await downloadWithCloudflareRetry(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw PlaylistValidationError.requestFailed(
                underlying: error, host: host, step: step,
                advice: XtreamURL.transportAdvice(for: error, url: url))
        }
        defer { try? FileManager.default.removeItem(at: downloaded.file) }
        guard let http = downloaded.response as? HTTPURLResponse else {
            throw PlaylistValidationError.requestFailed(
                underlying: URLError(.badServerResponse), host: host, step: step,
                advice: "The server at \(host) did not answer with a playlist.")
        }
        guard http.statusCode == 200 else {
            let redirectedTo = AuthenticatedFetch.redirectedCrossHost(request: request, response: downloaded.response)
            let authSent = request.value(forHTTPHeaderField: "Authorization") != nil
            // Whether the get.php URL being checked was built by
            // the app from a bare server address + the saved
            // sign-in (see XtreamURL.statusDetail): the user never
            // typed that URL, so the 403 advice must not tell
            // them to check credentials "in the playlist URL
            // itself". A Cloudflare block page overrides both —
            // Cloudflare answered before the panel saw anything.
            // Only the head is read for that check: an error
            // body earns no whole-file read either.
            let constructedFromBareServer = URL(string: urlString.trimmingCharacters(in: .whitespacesAndNewlines))
                .map(XtreamURL.isBareServer) ?? false
            let advice = XtreamURL.cloudflareBlockDetail(
                host: host, data: head(of: downloaded.file))
                ?? XtreamURL.statusDetail(code: http.statusCode, url: url, authSent: authSent, redirectedTo: redirectedTo, constructedFromBareServer: constructedFromBareServer)
            throw PlaylistValidationError.badStatus(
                code: http.statusCode, host: host, step: step,
                advice: advice)
        }
        var scan = PlaylistValidationScanV2()
        let handle = try FileHandle(forReadingFrom: downloaded.file)
        defer { try? handle.close() }
        while let chunk = try handle.read(upToCount: scanChunkBytes),
              !chunk.isEmpty {
            try Task.checkCancellation()
            scan.consume(chunk)
        }
        guard scan.sawHeader else {
            throw PlaylistValidationError.notAPlaylist
        }
        guard scan.entries > 0 else { throw PlaylistValidationError.emptyPlaylist }
        return scan.entries
    }

    /// AuthenticatedFetch.dataWithCloudflareRetry's one
    /// identical retry, for a downloaded file: a 403
    /// whose head is the Cloudflare block page is asked
    /// once more after a short pause, both attempts in
    /// the proxy log. Same request, same headers, no UA
    /// rotation - only the body's home changed.
    @concurrent
    private nonisolated static func downloadWithCloudflareRetry(
        for request: URLRequest
    ) async throws -> (file: URL, response: URLResponse) {
        let first = try await AuthenticatedFetch.download(for: request)
        guard let http = first.1 as? HTTPURLResponse,
              http.statusCode == 403,
              let url = request.url,
              XtreamURL.isCloudflareBlockPage(head(of: first.0))
        else { return (file: first.0, response: first.1) }
        ProxyLog.shared.appendUpstream(
            url: url, status: http.statusCode, bytes: fileSize(first.0),
            note: "Cloudflare block page (403) — retrying once")
        try? FileManager.default.removeItem(at: first.0)
        try await Task.sleep(nanoseconds: 1_000_000_000)
        let retried: (URL, URLResponse)
        do {
            retried = try await AuthenticatedFetch.download(for: request)
        } catch {
            ProxyLog.shared.appendUpstream(
                url: url, status: nil, bytes: 0,
                note: "Cloudflare retry failed before answering")
            throw error
        }
        if let retriedHTTP = retried.1 as? HTTPURLResponse {
            let note = retriedHTTP.statusCode == 403
                && XtreamURL.isCloudflareBlockPage(head(of: retried.0))
                ? "Cloudflare block page (403) again after retry"
                : "Cloudflare retry answered \(retriedHTTP.statusCode)"
            ProxyLog.shared.appendUpstream(
                url: url, status: retriedHTTP.statusCode,
                bytes: fileSize(retried.0), note: note)
        }
        return (file: retried.0, response: retried.1)
    }

    private nonisolated static func head(of file: URL) -> Data {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return Data() }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: 8192)) ?? Data()
    }

    private nonisolated static func fileSize(_ file: URL) -> Int {
        (try? FileManager.default.attributesOfItem(
            atPath: file.path)[.size] as? NSNumber)?.intValue ?? 0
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
    /// Manual Referer / User-Agent overrides (Dec 10,
    /// 2026). Optional, so a config written before they
    /// existed decodes with nils and imports with none.
    var refererOverride: String?
    var userAgentOverride: String?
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
