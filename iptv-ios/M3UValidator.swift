// M3UValidator.swift
//
// Validates a playlist URL the user pastes in, and imports a config file
// in the web app's config/playlists.json format. Validation is the same
// rule the web app's Add Playlist uses: the URL must answer HTTP 200 and
// the body must be a valid #EXTM3U playlist.

import Foundation

enum PlaylistValidationError: LocalizedError {
    case invalidURL
    case requestFailed(underlying: Error)
    case badStatus(Int)
    case notAPlaylist
    case emptyPlaylist
    /// A VOD playlist that loaded but parsed to no playable films.
    /// Separate from `emptyPlaylist` (a live playlist with no
    /// channels) so a VOD load failure never tells the user the
    /// playlist "has no channels in it" — that sent Eric looking
    /// for a channel problem when the film list was simply empty.
    case emptyVodPlaylist

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "That doesn't look like a playlist URL. It should start with http:// or https:// and end in .m3u or .m3u8."
        case .requestFailed(let underlying):
            return "Couldn't fetch that URL: \(underlying.localizedDescription)"
        case .badStatus(let code):
            return "The server answered with status \(code) instead of 200."
        case .notAPlaylist:
            return "That URL didn't return a playlist — the file must start with #EXTM3U."
        case .emptyPlaylist:
            return "That playlist is valid but has no channels in it."
        case .emptyVodPlaylist:
            return "That playlist loaded but has no playable films in it."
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
        guard let url = URL(string: urlString.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https"
        else {
            throw PlaylistValidationError.invalidURL
        }
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue("IPTV-iOS/1.0", forHTTPHeaderField: "User-Agent")
        if let authorization, !authorization.isEmpty {
            request.setValue(authorization, forHTTPHeaderField: "Authorization")
        }
        let (data, response): (Data, URLResponse)
        do {
            // AuthenticatedFetch, not URLSession.shared: its delegate
            // re-adds Authorization on a same-host redirect, which
            // URLSession.shared strips (see AuthenticatedFetch.swift).
            (data, response) = try await AuthenticatedFetch.data(for: request)
        } catch {
            throw PlaylistValidationError.requestFailed(underlying: error)
        }
        guard let http = response as? HTTPURLResponse else {
            throw PlaylistValidationError.requestFailed(underlying: URLError(.badServerResponse))
        }
        guard http.statusCode == 200 else {
            throw PlaylistValidationError.badStatus(http.statusCode)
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
