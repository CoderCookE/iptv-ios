// ImportedVideoServiceV2.swift
//
// Milestone 9 (M9e) of the rebuild (docs/REBUILD.md
// B.7): YouTube & Vimeo imports on the v2 layer —
// v1's ImportedVideoService / ImportedVideo, ported
// with the rebuild's rules applied:
//
//   - The store work (insert / delete) lives in
//     ImportedVideoImportService, an actor with its
//     own context and an executor probe (B.3). The
//     metadata fetch and the stream resolver are pure
//     network statics — they touch no store.
//   - Videos cross to views as ImportedVideoValueV2
//     values (B.2's currency), never as @Model rows.
//   - The resolver returns the stream's mimeType with
//     its URL, and ImportedPlaybackRoutingV2 decides
//     AVPlayer vs VLC from the mimeType's codecs —
//     B.5's chain: resolve → AVPlayer → VLC when a
//     resolved stream exists but is AVPlayer-
//     incompatible → the embed only when resolution
//     itself failed (the player model's call, M9e's
//     ImportedVideoPlayerV2).
//   - Everything else is v1's behaviour verbatim: the
//     URL classification, the oEmbed + playlist-page
//     metadata (no API key, no sign-in), the player
//     API client profiles with the full browser header
//     set, itag 22/18 preference, ciphered formats
//     skipped (no signature deciphering), Vimeo's
//     progressive-then-HLS pick with the DRM variant
//     refused, and the honest error wording. A resolved
//     URL is used once and never stored.
//
// The platform enum is ImportedVideoPlatform, defined
// below: it lived in v1's ImportedVideo.swift through
// M9, and moved here verbatim at the M10 cutover in
// the same commit that tombstoned v1's file (M9
// amendment item 6 — never delete first, never
// duplicate), so the enum was never homeless and never
// defined twice.

import Foundation
import SwiftData

// MARK: - Platform

/// Which platform an imported video came from.
/// (Verbatim from v1's ImportedVideo.swift — the M10j
/// move changed only where it lives.)
enum ImportedVideoPlatform: String, Codable, CaseIterable {
    case youtube
    case vimeo

    var label: String {
        switch self {
        case .youtube: return "YouTube"
        case .vimeo: return "Vimeo"
        }
    }
}

// MARK: - Values

/// One imported video as a value: the row's fields,
/// copied out for views and the player. `key` is
/// "yt|<videoId>" / "vimeo|<videoId>" — also its
/// resume key (ResumePositionV2's imported rows carry
/// the same keys, which is how Continue Watching finds
/// it again).
struct ImportedVideoValueV2: Equatable, Sendable, Identifiable {
    var key: String
    var platform: ImportedVideoPlatform
    var videoId: String
    var title: String
    var posterURL: String
    var durationSec: Int
    var watchURL: String
    var playlistKey: String
    var playlistTitle: String
    var importedAt: Date
    var importedByProfileId: String = ""

    var id: String { key }
    var groupKey: String {
        ImportedEnablementV2.groupKey(playlistKey: playlistKey, videoKey: key)
    }

    /// "Single videos" when this video came in on its
    /// own, else the playlist it came from — for
    /// grouping in Settings (v1's groupTitle).
    var groupTitle: String {
        playlistTitle.isEmpty ? "Single videos" : playlistTitle
    }

    init(_ row: ImportedVideoV2) {
        key = row.key
        platform = row.platform
        videoId = row.videoId
        title = row.title
        posterURL = row.posterURL
        durationSec = row.durationSec
        watchURL = row.watchURL
        playlistKey = row.playlistKey
        playlistTitle = row.playlistTitle
        importedAt = row.importedAt
        importedByProfileId = row.importedByProfileId
    }

    init(
        platform: ImportedVideoPlatform, videoId: String, title: String,
        posterURL: String = "", durationSec: Int = 0, watchURL: String,
        playlistKey: String = "", playlistTitle: String = "",
        importedAt: Date = Date()
    ) {
        self.key = "\(platform == .youtube ? "yt" : "vimeo")|\(videoId)"
        self.platform = platform
        self.videoId = videoId
        self.title = title
        self.posterURL = posterURL
        self.durationSec = durationSec
        self.watchURL = watchURL
        self.playlistKey = playlistKey
        self.playlistTitle = playlistTitle
        self.importedAt = importedAt
    }
}

/// What a pasted URL points at (v1's ImportTarget).
enum ImportTargetV2: Equatable {
    case youtubeVideo(id: String)
    case youtubePlaylist(listId: String)
    case youtubeChannel(urlString: String)
    case vimeoVideo(id: String)
    case unsupported
}

/// What one import produced (v1's ImportResult).
struct ImportResultV2: Equatable, Sendable {
    /// Videos newly added (already-imported ones are skipped).
    var added: Int
    /// Videos found in total (including ones already imported).
    var found: Int
    /// The playlist's title, when a playlist was imported.
    var playlistTitle: String
}

// Equatable so a test can name the exact failure it
// expects (#expect(throws:) requires it; CI, Dec 11,
// 2026). The String payloads are the detail shown to the
// user, so two failures are equal only when they would
// read the same - which is the honest comparison here.
enum ImportedVideoErrorV2: LocalizedError, Equatable {
    case unsupportedURL
    case network(String)
    case platform(String)

    var errorDescription: String? {
        switch self {
        case .unsupportedURL:
            return "That link isn't a YouTube or Vimeo video, playlist, or channel."
        case .network(let detail):
            return detail
        case .platform(let detail):
            return detail
        }
    }
}

// MARK: - Playback routing (B.5)

/// Which engine a resolved imported stream plays in.
enum ImportedPlaybackEngineV2: Equatable, Sendable {
    case avPlayer
    case vlc
}

/// B.5's routing for imported videos, decided from the
/// resolved stream's mimeType: AVPlayer takes HLS and
/// MP4 whose codecs it can decode (avc1/hvc1 video,
/// mp4a audio — or no codecs declared, which is how
/// Vimeo's progressive MP4s arrive); a resolved stream
/// AVPlayer cannot decode (VP9/AV1 in MP4, WEBM, …)
/// goes to VLC. An unknown or empty mimeType tries
/// AVPlayer first, as v1 did — its failure is honest,
/// never silent.
enum ImportedPlaybackRoutingV2 {

    static func engine(forMimeType mimeType: String) -> ImportedPlaybackEngineV2 {
        let parts = mimeType
            .split(separator: ";")
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        let type = parts.first ?? ""
        if type.contains("mpegurl") { return .avPlayer }
        if type == "video/mp4" || type == "video/quicktime" {
            let codecs = codecList(in: parts)
            guard !codecs.isEmpty else { return .avPlayer }
            let videoOK = codecs.first.map {
                $0.hasPrefix("avc1") || $0.hasPrefix("hvc1") || $0.hasPrefix("hev1")
            } ?? true
            let audioOK = codecs.dropFirst().allSatisfy {
                $0.hasPrefix("mp4a") || $0.hasPrefix("ac-3") || $0.hasPrefix("ec-3")
            }
            return videoOK && audioOK ? .avPlayer : .vlc
        }
        if type.hasPrefix("video/") || type.hasPrefix("audio/") { return .vlc }
        return .avPlayer
    }

    private static func codecList(in parts: [String]) -> [String] {
        for part in parts.dropFirst() where part.hasPrefix("codecs=") {
            let raw = part.dropFirst("codecs=".count)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            return raw.split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }
        }
        return []
    }
}

/// A resolved direct stream: its URL (used once,
/// never stored — direct stream URLs expire) and the
/// mimeType the platform declared for it.
struct ResolvedImportStreamV2: Sendable {
    var url: URL
    var mimeType: String
}

// MARK: - Metadata (classify + fetch)

/// One video's metadata, before it is stored (v1's
/// ImportedVideoDraft).
struct ImportedVideoDraftV2: Equatable, Sendable {
    var platform: ImportedVideoPlatform
    var videoId: String
    var title: String
    var posterURL: String
    var durationSec: Int
    var watchURL: String
}

/// Classifying a pasted URL and fetching metadata for
/// it — the platforms' public oEmbed endpoints and,
/// for playlists/channels, the public playlist page.
/// No API key, no sign-in (v1's design, verbatim).
/// Pure network: this enum touches no store.
enum ImportedVideoMetadataV2 {

    /// The browser User-Agent the web app uses for
    /// oEmbed and page fetches. The player-API calls
    /// use their own per-client agents.
    static let browserUserAgent =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36"

    /// What a real Safari on an iPhone sends as its
    /// User-Agent. Used for the YouTube playback-data
    /// requests, so they look like a browser on this
    /// device rather than a bare API client.
    static let iosSafariUserAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1"

    /// Language header a real browser sends. No cookies
    /// are sent.
    static let browserAcceptLanguage = "en-US,en;q=0.9"

    /// Apply a full real-browser header set to a
    /// YouTube request (v1's applyBrowserHeaders,
    /// verbatim).
    static func applyBrowserHeaders(
        to request: inout URLRequest, userAgent: String,
        accept: String, referer: String, origin: String?,
        secFetchDest: String, secFetchMode: String = "cors",
        secFetchSite: String = "same-origin",
        clientName: String? = nil, clientVersion: String? = nil
    ) {
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(accept, forHTTPHeaderField: "Accept")
        request.setValue(browserAcceptLanguage, forHTTPHeaderField: "Accept-Language")
        if !referer.isEmpty {
            request.setValue(referer, forHTTPHeaderField: "Referer")
        }
        if let origin {
            request.setValue(origin, forHTTPHeaderField: "Origin")
        }
        if !secFetchDest.isEmpty {
            request.setValue(secFetchDest, forHTTPHeaderField: "Sec-Fetch-Dest")
            request.setValue(secFetchMode, forHTTPHeaderField: "Sec-Fetch-Mode")
            request.setValue(secFetchSite, forHTTPHeaderField: "Sec-Fetch-Site")
        }
        if let clientName {
            request.setValue(clientName, forHTTPHeaderField: "X-YouTube-Client-Name")
        }
        if let clientVersion {
            request.setValue(clientVersion, forHTTPHeaderField: "X-YouTube-Client-Version")
        }
    }

    // MARK: Classifying a pasted URL

    static func classify(urlString: String) -> ImportTargetV2 {
        guard let url = URL(string: urlString.trimmingCharacters(in: .whitespacesAndNewlines)),
              let host = url.host?.lowercased()
        else { return .unsupported }
        let pathSegments = url.pathComponents.filter { $0 != "/" }
        if host == "youtu.be" {
            if let id = pathSegments.first, !id.isEmpty { return .youtubeVideo(id: id) }
            return .unsupported
        }
        if host.hasSuffix("youtube.com") || host.hasSuffix("youtube-nocookie.com") {
            if let listId = url.queryValueV2(named: "list"), !listId.isEmpty {
                // A watch URL with a list= parameter is a
                // playlist when it has no video id of its own.
                if extractYouTubeId(from: url).isEmpty {
                    return .youtubePlaylist(listId: listId)
                }
            }
            let id = extractYouTubeId(from: url)
            if !id.isEmpty {
                return .youtubeVideo(id: id)
            }
            if let first = pathSegments.first,
               first == "playlist", let listId = url.queryValueV2(named: "list"), !listId.isEmpty {
                return .youtubePlaylist(listId: listId)
            }
            if let first = pathSegments.first,
               first == "channel" || first.hasPrefix("@") || first == "c" || first == "user" {
                return .youtubeChannel(urlString: urlString)
            }
            return .unsupported
        }
        if host.hasSuffix("vimeo.com") || host == "player.vimeo.com" {
            // Single video: the first numeric path segment.
            // Vimeo collections (albums, showcases, channels)
            // need a Vimeo API key to list, so they are not
            // importable here.
            if let first = pathSegments.first, Int(first) != nil {
                return .vimeoVideo(id: first)
            }
            if pathSegments.first == "video", let second = pathSegments.dropFirst().first, Int(second) != nil {
                return .vimeoVideo(id: second)
            }
            return .unsupported
        }
        return .unsupported
    }

    /// A YouTube video id from a watch / shorts / embed /
    /// live / youtu.be URL.
    static func extractYouTubeId(from url: URL) -> String {
        if url.host?.lowercased() == "youtu.be" {
            return url.pathComponents.filter { $0 != "/" }.first ?? ""
        }
        if let v = url.queryValueV2(named: "v"), !v.isEmpty { return v }
        let segments = url.pathComponents.filter { $0 != "/" }
        if let first = segments.first,
           (first == "shorts" || first == "embed" || first == "live" || first == "v"),
           segments.count > 1 {
            return segments[1]
        }
        return ""
    }

    // MARK: Fetching drafts for a target

    /// The drafts a target resolves to, plus the
    /// playlist identity for playlist/channel imports.
    struct FetchedImportV2: Sendable {
        var drafts: [ImportedVideoDraftV2]
        var playlistKey: String
        var playlistTitle: String
    }

    static func fetch(target: ImportTargetV2, pastedURL: String) async throws -> FetchedImportV2 {
        switch target {
        case .unsupported:
            throw ImportedVideoErrorV2.unsupportedURL
        case .youtubeVideo(let id):
            let draft = try await fetchYouTubeOembed(videoId: id, pastedURL: pastedURL)
            return FetchedImportV2(drafts: [draft], playlistKey: "", playlistTitle: "")
        case .youtubePlaylist(let listId):
            let result = try await fetchYouTubePlaylist(listId: listId)
            return FetchedImportV2(
                drafts: result.videos, playlistKey: result.playlistKey,
                playlistTitle: result.title)
        case .youtubeChannel(let channelURL):
            let result = try await fetchYouTubeChannelUploads(channelURL: channelURL)
            return FetchedImportV2(
                drafts: result.videos, playlistKey: result.playlistKey,
                playlistTitle: result.title)
        case .vimeoVideo(let id):
            let draft = try await fetchVimeoOembed(videoId: id, pastedURL: pastedURL)
            return FetchedImportV2(drafts: [draft], playlistKey: "", playlistTitle: "")
        }
    }

    // MARK: oEmbed

    private static func fetchYouTubeOembed(videoId: String, pastedURL: String) async throws -> ImportedVideoDraftV2 {
        let watch = "https://www.youtube.com/watch?v=\(videoId)"
        let urlString = "https://www.youtube.com/oembed?url=\(watch.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? watch)&format=json"
        guard let url = URL(string: urlString) else { throw ImportedVideoErrorV2.unsupportedURL }
        let (status, json) = try await fetchJSON(url: url)
        guard status == 200, let json else {
            if status == 404 {
                throw ImportedVideoErrorV2.platform("YouTube says that video doesn't exist — it may have been deleted.")
            }
            if status == 401 || status == 403 {
                throw ImportedVideoErrorV2.platform("YouTube won't share that video's details — it's private or restricted.")
            }
            throw ImportedVideoErrorV2.platform("YouTube answered \(status) when asked for that video's details.")
        }
        let title = (json["title"] as? String) ?? "Untitled YouTube video"
        let poster = (json["thumbnail_url"] as? String) ?? ""
        return ImportedVideoDraftV2(platform: .youtube, videoId: videoId, title: title,
                                    posterURL: poster, durationSec: 0, watchURL: pastedURL)
    }

    private static func fetchVimeoOembed(videoId: String, pastedURL: String) async throws -> ImportedVideoDraftV2 {
        let urlString = "https://vimeo.com/api/oembed.json?url=https%3A%2F%2Fvimeo.com%2F\(videoId)"
        guard let url = URL(string: urlString) else { throw ImportedVideoErrorV2.unsupportedURL }
        let (status, json) = try await fetchJSON(url: url)
        guard status == 200, let json else {
            if status == 404 {
                throw ImportedVideoErrorV2.platform("Vimeo says that video doesn't exist — it may have been deleted.")
            }
            if status == 403 {
                throw ImportedVideoErrorV2.platform("Vimeo won't share that video's details — it's private or restricted.")
            }
            throw ImportedVideoErrorV2.platform("Vimeo answered \(status) when asked for that video's details.")
        }
        let title = (json["title"] as? String) ?? "Untitled Vimeo video"
        let poster = (json["thumbnail_url"] as? String) ?? ""
        let duration = (json["duration"] as? Int) ?? 0
        return ImportedVideoDraftV2(platform: .vimeo, videoId: videoId, title: title,
                                    posterURL: poster, durationSec: duration, watchURL: pastedURL)
    }

    // MARK: YouTube playlists and channels

    private struct PlaylistFetch {
        var videos: [ImportedVideoDraftV2]
        var title: String
        var playlistKey: String
    }

    private static func fetchYouTubePlaylist(listId: String) async throws -> PlaylistFetch {
        guard let url = URL(string: "https://www.youtube.com/playlist?list=\(listId)") else {
            throw ImportedVideoErrorV2.unsupportedURL
        }
        let html: String
        do {
            html = try await fetchHTML(url: url)
        } catch {
            throw ImportedVideoErrorV2.network("Couldn't reach YouTube (\(describe(error))).")
        }
        guard let data = extractInitialData(from: html) else {
            throw ImportedVideoErrorV2.platform("YouTube wouldn't serve this playlist's videos to this device — it asks the device to sign in to confirm it isn't a bot, and this app doesn't sign in to YouTube. Pasting individual video URLs imports them one at a time.")
        }
        var videos: [ImportedVideoDraftV2] = []
        var seen = Set<String>()
        walkJSON(data) { node in
            guard let renderer = node["playlistVideoRenderer"] as? [String: Any],
                  let id = renderer["videoId"] as? String, !id.isEmpty,
                  !seen.contains(id) else { return }
            seen.insert(id)
            var title = "Untitled YouTube video"
            if let titleObj = renderer["title"] as? [String: Any] {
                if let runs = titleObj["runs"] as? [[String: Any]] {
                    title = runs.compactMap { $0["text"] as? String }.joined()
                } else if let simple = titleObj["simpleText"] as? String {
                    title = simple
                }
            }
            var poster = ""
            if let thumbs = (renderer["thumbnail"] as? [String: Any])?["thumbnails"] as? [[String: Any]],
               let last = thumbs.last, let thumbURL = last["url"] as? String {
                poster = thumbURL
            }
            let duration = (renderer["lengthSeconds"] as? Int)
                ?? Int((renderer["lengthSeconds"] as? String) ?? "") ?? 0
            videos.append(ImportedVideoDraftV2(platform: .youtube, videoId: id, title: title,
                                               posterURL: poster, durationSec: duration,
                                               watchURL: "https://www.youtube.com/watch?v=\(id)"))
        }
        guard !videos.isEmpty else {
            throw ImportedVideoErrorV2.platform("YouTube wouldn't serve this playlist's videos to this device — it asks the device to sign in to confirm it isn't a bot, and this app doesn't sign in to YouTube. Pasting individual video URLs imports them one at a time.")
        }
        let title = html.firstMatchV2(of: "<meta property=\"og:title\" content=\"([^\"]*)\"") ?? "YouTube playlist"
        return PlaylistFetch(videos: Array(videos.prefix(100)), title: title, playlistKey: "ytpl|\(listId)")
    }

    private static func fetchYouTubeChannelUploads(channelURL: String) async throws -> PlaylistFetch {
        guard let url = URL(string: channelURL) else { throw ImportedVideoErrorV2.unsupportedURL }
        let html: String
        do {
            html = try await fetchHTML(url: url)
        } catch {
            throw ImportedVideoErrorV2.network("Couldn't reach YouTube (\(describe(error))).")
        }
        guard let uploadsListId = html.firstMatchV2(of: "\"(?:playlistId|list)\":\"(UU[A-Za-z0-9_-]{10,})\"") else {
            throw ImportedVideoErrorV2.platform("YouTube wouldn't serve this channel's uploads list to this device — it asks the device to sign in to confirm it isn't a bot, and this app doesn't sign in to YouTube. Pasting the channel's playlist URL or individual video URLs works where YouTube allows it.")
        }
        return try await fetchYouTubePlaylist(listId: uploadsListId)
    }

    /// The ytInitialData JSON blob from a YouTube page,
    /// if present.
    private static func extractInitialData(from html: String) -> Any? {
        let patterns = [
            "var ytInitialData = (\\{.*?\\});</script>",
            "window\\[\"ytInitialData\"\\] = (\\{.*?\\});",
        ]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]),
                  let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
                  match.numberOfRanges > 1,
                  let range = Range(match.range(at: 1), in: html),
                  let data = String(html[range]).data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data)
            else { continue }
            return json
        }
        return nil
    }

    /// Visit every dictionary in a parsed JSON tree,
    /// depth-first.
    private static func walkJSON(_ node: Any, visit: ([String: Any]) -> Void) {
        if let dict = node as? [String: Any] {
            visit(dict)
            for value in dict.values { walkJSON(value, visit: visit) }
        } else if let array = node as? [Any] {
            for value in array { walkJSON(value, visit: visit) }
        }
    }

    // MARK: Small fetch helpers

    /// GET a JSON document with the browser header set.
    /// Returns the HTTP status and the parsed JSON, or
    /// (status, nil) when the body isn't JSON. Throws
    /// only when the host can't be reached.
    static func fetchJSON(url: URL) async throws -> (Int, [String: Any]?) {
        var request = URLRequest(url: url, timeoutInterval: 20)
        let isYouTube = url.host?.hasSuffix("youtube.com") == true
        applyBrowserHeaders(to: &request, userAgent: browserUserAgent, accept: "application/json",
                            referer: isYouTube ? "https://www.youtube.com/" : "",
                            origin: isYouTube ? "https://www.youtube.com" : nil,
                            secFetchDest: "empty", secFetchSite: isYouTube ? "same-origin" : "cross-site")
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { return (status, nil) }
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        return (status, json)
    }

    /// GET an HTML page with the browser header set.
    /// Throws when the host can't be reached; a non-200
    /// status is an error too.
    private static func fetchHTML(url: URL) async throws -> String {
        var request = URLRequest(url: url, timeoutInterval: 25)
        let isYouTube = url.host?.hasSuffix("youtube.com") == true
        applyBrowserHeaders(to: &request, userAgent: browserUserAgent, accept: "text/html",
                            referer: isYouTube ? "https://www.youtube.com/" : "",
                            origin: isYouTube ? "https://www.youtube.com" : nil,
                            secFetchDest: "document", secFetchMode: "navigate",
                            secFetchSite: isYouTube ? "same-origin" : "cross-site")
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        ProxyLog.shared.appendUpstream(method: "GET", url: url, status: status, bytes: data.count,
                                       note: "browser headers")
        guard (200..<300).contains(status) else {
            throw ImportedVideoErrorV2.network("YouTube answered \(status) when this device asked for that page.")
        }
        return String(decoding: data, as: UTF8.self)
    }

    static func describe(_ error: Error) -> String {
        (error as NSError).localizedDescription
    }
}

// MARK: - Small helpers

private extension URL {
    /// Value of one query parameter, or nil. (Named
    /// distinctly from v1's helper: both files live in
    /// this module until M10.)
    func queryValueV2(named name: String) -> String? {
        URLComponents(url: self, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == name })?.value
    }
}

private extension String {
    /// First capture group of the first match, or nil.
    func firstMatchV2(of pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []),
              let match = regex.firstMatch(in: self, range: NSRange(startIndex..., in: self)),
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: self)
        else { return nil }
        return String(self[range])
    }
}

// MARK: - Resolving a direct stream

/// Resolving an imported video to a direct stream at
/// play time (v1's resolveStream, returning the
/// mimeType B.5's routing needs). The URL is returned,
/// never stored — direct stream URLs expire, so every
/// Play re-resolves. Throws an honest error when the
/// platform won't give this device a stream; for
/// YouTube that failure is the player model's cue to
/// offer the embed (B.5), never a silent substitution.
enum ImportedStreamResolverV2 {

    /// YouTube's public innertube key for the
    /// embedded-player client. This is a public client
    /// key, published in YouTube's own web player and
    /// used by the web app — it is not a secret and not
    /// the user's TMDB key. It identifies the client,
    /// not a user.
    static let youtubeInnertubeKey = "AIzaSyAO_FJ2SlqU8Q4STEHLGCilw_Y9_11qcW8"

    static func resolve(video: ImportedVideoValueV2) async throws -> ResolvedImportStreamV2 {
        switch video.platform {
        case .vimeo:
            return try await resolveVimeoStream(videoId: video.videoId)
        case .youtube:
            return try await resolveYouTubeStream(videoId: video.videoId)
        }
    }

    /// Vimeo's public player config carries the direct
    /// streams: the best progressive MP4 (≤1280 wide
    /// when there is one), else the HLS CDN playlist.
    /// Both are H.264+AAC, so the native player plays
    /// them through the proxy with no transcode.
    private static func resolveVimeoStream(videoId: String) async throws -> ResolvedImportStreamV2 {
        guard let url = URL(string: "https://player.vimeo.com/video/\(videoId)/config") else {
            throw ImportedVideoErrorV2.unsupportedURL
        }
        let (status, json) = try await ImportedVideoMetadataV2.fetchJSON(url: url)
        guard status == 200, let json else {
            throw ImportedVideoErrorV2.platform("Vimeo answered \(status) when this device asked for the video's streams — the video may be private or restricted.")
        }
        let files = ((json["request"] as? [String: Any])?["files"] as? [String: Any]) ?? [:]
        let progressive = (files["progressive"] as? [[String: Any]] ?? [])
            .compactMap { dict -> (url: String, width: Int)? in
                guard let streamURL = dict["url"] as? String, !streamURL.isEmpty else { return nil }
                return (streamURL, (dict["width"] as? Int) ?? 0)
            }
            .sorted { $0.width > $1.width }
        if let best = progressive.first(where: { $0.width <= 1280 }) ?? progressive.first,
           let streamURL = URL(string: best.url) {
            return ResolvedImportStreamV2(url: streamURL, mimeType: "video/mp4")
        }
        let cdns = ((files["hls"] as? [String: Any])?["cdns"] as? [String: [String: Any]]) ?? [:]
        let hlsURLs = cdns.values.compactMap { $0["url"] as? String }.filter { !$0.isEmpty }
        // Vimeo's default CDN may serve a DRM'd variant
        // (its playlist path carries /drm/ and an skd://
        // key, which no proxy can relay) while another
        // CDN serves the same video unencrypted — always
        // prefer a non-DRM URL; a DRM-only video gets an
        // honest error.
        if let clean = hlsURLs.first(where: { !$0.contains("/drm/") }),
           let streamURL = URL(string: clean) {
            return ResolvedImportStreamV2(url: streamURL, mimeType: "application/x-mpegURL")
        }
        if !hlsURLs.isEmpty {
            throw ImportedVideoErrorV2.platform("Vimeo only offers this video with DRM (digital rights management) on its streams, and DRM'd streams can't be relayed or played in this app's player.")
        }
        throw ImportedVideoErrorV2.platform("Vimeo lists no stream for this video that this device can relay.")
    }

    /// YouTube's player API, tried with several public
    /// client profiles, each with its full real-browser
    /// header set (v1's experiment and its honest
    /// caveat: bot detection also weighs IP reputation,
    /// TLS fingerprint, missing cookies, and request
    /// patterns, so headers may help or may not). Only
    /// formats carrying a DIRECT url are usable (itag
    /// 22/18 progressive MP4 preferred); signature-
    /// ciphered formats are skipped — this code does
    /// not decipher YouTube's signatures. The pick
    /// carries its declared mimeType out, so the
    /// routing can send an AVPlayer-incompatible pick
    /// (VP9/AV1 in MP4) to VLC instead of failing it.
    ///
    /// Internal since Dec 10, 2026, and `preferHLS`
    /// with it: a live channel resolved from a YouTube
    /// page (LivePageResolverV2) falls back to this one
    /// resolver rather than growing a second, and what
    /// a live video offers here is
    /// streamingData.hlsManifestUrl — its formats are
    /// adaptive, separate audio and video. An imported
    /// video keeps its progressive pick first and takes
    /// the manifest only when no direct format is
    /// usable, where before it failed outright.
    static func resolveYouTubeStream(
        videoId: String, preferHLS: Bool = false
    ) async throws -> ResolvedImportStreamV2 {
        struct ClientProfile {
            var name: String
            var version: String
            /// YouTube's client number for X-YouTube-Client-Name.
            var clientName: String
            var userAgent: String
            var referer: String
            var origin: String?
            /// "" for non-browser profiles (ANDROID), which
            /// send no Sec-Fetch headers; "empty" for
            /// browser XHR calls.
            var secFetchDest: String
        }
        let clients: [ClientProfile] = [
            ClientProfile(name: "WEB", version: "2.20240111.09.00", clientName: "1",
                          userAgent: ImportedVideoMetadataV2.iosSafariUserAgent, referer: "https://www.youtube.com/",
                          origin: "https://www.youtube.com", secFetchDest: "empty"),
            ClientProfile(name: "WEB_EMBEDDED_PLAYER", version: "1.20240111.09.00", clientName: "56",
                          userAgent: ImportedVideoMetadataV2.browserUserAgent, referer: "https://www.youtube.com/",
                          origin: "https://www.youtube.com", secFetchDest: "empty"),
            ClientProfile(name: "TVHTML5", version: "7.20240111.18.00", clientName: "7",
                          userAgent: "Mozilla/5.0 (PlayStation; PlayStation 4/8.00) AppleWebKit/605.1.15",
                          referer: "https://www.youtube.com/tv", origin: "https://www.youtube.com",
                          secFetchDest: "empty"),
            ClientProfile(name: "ANDROID", version: "19.09.37", clientName: "3",
                          userAgent: "com.google.android.youtube/19.09.37 (Linux; U; Android 11) gzip",
                          referer: "", origin: nil, secFetchDest: ""),
        ]
        var wallReason = ""
        var sawCipherOnly = false
        for client in clients {
            guard let url = URL(string: "https://www.youtube.com/youtubei/v1/player?key=\(youtubeInnertubeKey)&prettyPrint=false") else { continue }
            var request = URLRequest(url: url, timeoutInterval: 20)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            ImportedVideoMetadataV2.applyBrowserHeaders(
                to: &request, userAgent: client.userAgent,
                accept: "application/json", referer: client.referer,
                origin: client.origin, secFetchDest: client.secFetchDest,
                clientName: client.clientName, clientVersion: client.version)
            let body: [String: Any] = [
                "context": ["client": ["clientName": client.name, "clientVersion": client.version, "hl": "en", "gl": "US"]],
                "videoId": videoId,
                "playbackContext": ["contentPlaybackContext": ["signatureTimestamp": 20000]],
                "racyCheckOk": true,
                "contentCheckOk": true,
            ]
            request.httpBody = try? JSONSerialization.data(withJSONObject: body)
            let fetched: (data: Data, status: Int)?
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                fetched = (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
            } catch {
                ProxyLog.shared.appendUpstream(method: "POST", url: url, status: nil, bytes: 0,
                                               note: "YouTube player API as \(client.name) — browser headers; no response: \(error.localizedDescription)")
                continue
            }
            guard let (data, status) = fetched, status == 200,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else {
                ProxyLog.shared.appendUpstream(method: "POST", url: url, status: fetched?.status, bytes: fetched?.data.count ?? 0,
                                               note: "YouTube player API as \(client.name) — browser headers; HTTP \(fetched?.status ?? 0), no usable player response")
                continue
            }
            if let status = (json["playabilityStatus"] as? [String: Any])?["status"] as? String,
               status == "LOGIN_REQUIRED" {
                wallReason = (json["playabilityStatus"] as? [String: Any])?["reason"] as? String
                    ?? "Sign in to confirm you're not a bot"
                ProxyLog.shared.appendUpstream(method: "POST", url: url, status: 200, bytes: data.count,
                                               note: "YouTube player API as \(client.name) — browser headers; LOGIN_REQUIRED: \(wallReason)")
                continue
            }
            let streamingData = (json["streamingData"] as? [String: Any]) ?? [:]
            let hlsManifest = (streamingData["hlsManifestUrl"] as? String)
                .flatMap { $0.isEmpty ? nil : URL(string: $0) }
            if preferHLS, let hlsManifest {
                ProxyLog.shared.appendUpstream(method: "POST", url: url, status: 200, bytes: data.count,
                                               note: "YouTube player API as \(client.name) — browser headers; resolved the HLS manifest")
                return ResolvedImportStreamV2(url: hlsManifest, mimeType: "application/x-mpegURL")
            }
            let formats = (streamingData["formats"] as? [[String: Any]]) ?? []
            let direct = formats.compactMap { format -> (itag: Int, url: String, mime: String, height: Int)? in
                guard let streamURL = format["url"] as? String, !streamURL.isEmpty else { return nil }
                return ((format["itag"] as? Int) ?? 0, streamURL,
                        (format["mimeType"] as? String) ?? "",
                        (format["height"] as? Int) ?? 0)
            }
            let pick = direct.first(where: { $0.itag == 22 })
                ?? direct.first(where: { $0.itag == 18 })
                ?? direct.filter { $0.mime.hasPrefix("video/mp4") }.sorted { $0.height > $1.height }.first
            if let pick, let streamURL = URL(string: pick.url) {
                ProxyLog.shared.appendUpstream(method: "POST", url: url, status: 200, bytes: data.count,
                                               note: "YouTube player API as \(client.name) — browser headers; resolved itag \(pick.itag)")
                return ResolvedImportStreamV2(url: streamURL, mimeType: pick.mime)
            }
            if let hlsManifest {
                ProxyLog.shared.appendUpstream(method: "POST", url: url, status: 200, bytes: data.count,
                                               note: "YouTube player API as \(client.name) — browser headers; no directly usable format, resolved the HLS manifest")
                return ResolvedImportStreamV2(url: hlsManifest, mimeType: "application/x-mpegURL")
            }
            ProxyLog.shared.appendUpstream(method: "POST", url: url, status: 200, bytes: data.count,
                                           note: "YouTube player API as \(client.name) — browser headers; \(formats.count) format(s), none directly usable")
            if !formats.isEmpty { sawCipherOnly = true }
        }
        if !wallReason.isEmpty {
            throw ImportedVideoErrorV2.platform("YouTube won't give this device a playable stream for that video — it answered \"\(wallReason)\". YouTube blocks playback data from servers that aren't signed in; this device doesn't sign in to YouTube, so try the video in the YouTube app instead.")
        }
        if sawCipherOnly {
            throw ImportedVideoErrorV2.platform("YouTube only offered this device streams in a signature-ciphered form it can't relay.")
        }
        throw ImportedVideoErrorV2.platform("YouTube didn't give this device a playable stream for that video — it may be private, age-restricted, or blocked for this device.")
    }
}

// MARK: - The import service (store side)

/// The store side of importing: an actor with its own
/// context (B.3), so inserts and deletes never touch a
/// view's context. The metadata fetch itself is the
/// statics above — network only, no store.
actor ImportedVideoImportService {
    private let container: ModelContainer
    private let context: ModelContext
    let probe = ExecutorProbe()

    init(container: ModelContainer) {
        self.container = container
        self.context = ModelContext(container)
    }

    /// Import a pasted URL: classify, fetch metadata,
    /// insert what is new. Already-imported videos are
    /// skipped, never duplicated. Throws the metadata
    /// layer's honest errors unchanged.
    func importURL(_ urlString: String) async throws -> ImportResultV2 {
        probe.record()
        let target = ImportedVideoMetadataV2.classify(urlString: urlString)
        guard target != .unsupported else {
            throw ImportedVideoErrorV2.unsupportedURL
        }
        let fetched = try await ImportedVideoMetadataV2.fetch(target: target, pastedURL: urlString)
        return insert(
            drafts: fetched.drafts, playlistKey: fetched.playlistKey,
            playlistTitle: fetched.playlistTitle)
    }

    /// Insert drafts, skipping ones already imported.
    /// The seam the tests pin (importURL's network half
    /// is the statics').
    func insert(
        drafts: [ImportedVideoDraftV2], playlistKey: String, playlistTitle: String
    ) -> ImportResultV2 {
        probe.record()
        var added = 0
        for draft in drafts {
            let key = "\(draft.platform == .youtube ? "yt" : "vimeo")|\(draft.videoId)"
            let wantedKey = key
            let existing = try? context.fetch(FetchDescriptor<ImportedVideoV2>(
                predicate: #Predicate { $0.key == wantedKey }
            )).first
            guard existing == nil else { continue }
            let row = ImportedVideoV2(
                platform: draft.platform, videoId: draft.videoId, title: draft.title,
                posterURL: draft.posterURL, durationSec: draft.durationSec,
                watchURL: draft.watchURL, playlistKey: playlistKey,
                playlistTitle: playlistTitle)
            row.importedByProfileId = SourceEnablementV2.currentProfileId()
            context.insert(row)
            added += 1
        }
        try? context.save()
        return ImportResultV2(added: added, found: drafts.count, playlistTitle: playlistTitle)
    }

    /// Every imported video as values, oldest first
    /// (the @Query surfaces read the store themselves;
    /// this is the service-level read the tests use).
    func all() -> [ImportedVideoValueV2] {
        probe.record()
        let rows = (try? context.fetch(FetchDescriptor<ImportedVideoV2>(
            sortBy: [SortDescriptor(\.importedAt)]))) ?? []
        return rows.map(ImportedVideoValueV2.init)
    }

    /// Remove one imported video. Its resume row is NOT
    /// deleted here — Continue Watching's own Remove
    /// owns resume rows (v1's split, kept).
    func delete(key: String) {
        probe.record()
        let wantedKey = key
        let rows = (try? context.fetch(FetchDescriptor<ImportedVideoV2>(
            predicate: #Predicate { $0.key == wantedKey }))) ?? []
        for row in rows { context.delete(row) }
        try? context.save()
    }

    /// Remove every video imported from one playlist.
    func deletePlaylist(playlistKey: String) {
        probe.record()
        let wantedKey = playlistKey
        let rows = (try? context.fetch(FetchDescriptor<ImportedVideoV2>(
            predicate: #Predicate { $0.playlistKey == wantedKey }))) ?? []
        for row in rows { context.delete(row) }
        try? context.save()
    }
}
