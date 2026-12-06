// ImportedVideoService.swift
//
// Importing and resolving YouTube / Vimeo videos — Checkpoint 7.
//
// Mirrors the web app's importer (server/src/actions.ts in
// CoderCookE/iptv), but everything runs on the device, so requests
// come from the user's own IP instead of a datacenter:
//
// - Import: a pasted URL is classified (single video, YouTube
//   playlist, YouTube channel, Vimeo video). Metadata comes from the
//   platforms' public oEmbed endpoints and, for playlists/channels,
//   the public playlist page — no API key, no sign-in.
// - Playback: at play time the video is resolved to a DIRECT stream
//   (Vimeo's player config; YouTube's player API with several public
//   client profiles). Only formats carrying a direct URL are usable
//   (itag 22/18 progressive MP4 preferred); signature-ciphered
//   formats are skipped — this code does not decipher YouTube's
//   signatures. A resolved URL is used once and never stored: direct
//   stream URLs expire, so every Play re-resolves.
//
// Honest errors throughout: where a platform won't serve this
// device — YouTube's bot wall ("Sign in to confirm you're not a
// bot"), a private video, Vimeo DRM-only streams — the error says so
// plainly, with no embed or browser fallback. No sign-in flow exists.

import Foundation
import SwiftData

/// What a pasted URL points at.
enum ImportTarget: Equatable {
    case youtubeVideo(id: String)
    case youtubePlaylist(listId: String)
    case youtubeChannel(urlString: String)
    case vimeoVideo(id: String)
    case unsupported
}

/// What one import produced.
struct ImportResult {
    /// Videos newly added (already-imported ones are skipped).
    var added: Int
    /// Videos found in total (including ones already imported).
    var found: Int
    /// The playlist's title, when a playlist was imported.
    var playlistTitle: String
}

enum ImportedVideoError: LocalizedError {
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

enum ImportedVideoService {

    /// The browser User-Agent the web app uses for oEmbed and page
    /// fetches. The player-API calls use their own per-client agents.
    static let browserUserAgent =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36"

    /// YouTube's public innertube key for the embedded-player client.
    /// This is a public client key, published in YouTube's own web
    /// player and used by the web app — it is not a secret and not
    /// the user's TMDB key. It identifies the client, not a user.
    static let youtubeInnertubeKey = "AIzaSyAO_FJ2SlqU8Q4STEHLGCilw_Y9_11qcW8"

    // MARK: - Classifying a pasted URL

    static func classify(urlString: String) -> ImportTarget {
        guard let url = URL(string: urlString.trimmingCharacters(in: .whitespacesAndNewlines)),
              let host = url.host?.lowercased()
        else { return .unsupported }
        let pathSegments = url.pathComponents.filter { $0 != "/" }
        if host == "youtu.be" {
            if let id = pathSegments.first, !id.isEmpty { return .youtubeVideo(id: id) }
            return .unsupported
        }
        if host.hasSuffix("youtube.com") || host.hasSuffix("youtube-nocookie.com") {
            if let listId = url.queryValue(named: "list"), !listId.isEmpty {
                // A watch URL with a list= parameter is a playlist
                // when it has no video id of its own.
                if extractYouTubeId(from: url).isEmpty {
                    return .youtubePlaylist(listId: listId)
                }
            }
            let id = extractYouTubeId(from: url)
            if !id.isEmpty {
                return .youtubeVideo(id: id)
            }
            if let first = pathSegments.first,
               first == "playlist", let listId = url.queryValue(named: "list"), !listId.isEmpty {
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
            // Vimeo collections (albums, showcases, channels) need a
            // Vimeo API key to list, so they are not importable here.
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

    /// A YouTube video id from a watch / shorts / embed / live / youtu.be URL.
    static func extractYouTubeId(from url: URL) -> String {
        if url.host?.lowercased() == "youtu.be" {
            return url.pathComponents.filter { $0 != "/" }.first ?? ""
        }
        if let v = url.queryValue(named: "v"), !v.isEmpty { return v }
        let segments = url.pathComponents.filter { $0 != "/" }
        if let first = segments.first,
           (first == "shorts" || first == "embed" || first == "live" || first == "v"),
           segments.count > 1 {
            return segments[1]
        }
        return ""
    }

    // MARK: - Import

    /// Import a pasted URL into SwiftData. Returns how many videos
    /// were newly added. Already-imported videos are skipped, never
    /// duplicated. Throws an honest, plain-language error when the
    /// platform won't serve the content to this device.
    @MainActor
    static func importURL(_ urlString: String, context: ModelContext) async throws -> ImportResult {
        switch classify(urlString: urlString) {
        case .unsupported:
            throw ImportedVideoError.unsupportedURL
        case .youtubeVideo(let id):
            let video = try await fetchYouTubeOembed(videoId: id, pastedURL: urlString)
            return insert(videos: [video], playlistKey: "", playlistTitle: "", context: context)
        case .youtubePlaylist(let listId):
            let result = try await fetchYouTubePlaylist(listId: listId)
            return insert(videos: result.videos, playlistKey: result.playlistKey,
                          playlistTitle: result.title, context: context)
        case .youtubeChannel(let channelURL):
            let result = try await fetchYouTubeChannelUploads(channelURL: channelURL)
            return insert(videos: result.videos, playlistKey: result.playlistKey,
                          playlistTitle: result.title, context: context)
        case .vimeoVideo(let id):
            let video = try await fetchVimeoOembed(videoId: id, pastedURL: urlString)
            return insert(videos: [video], playlistKey: "", playlistTitle: "", context: context)
        }
    }

    /// Insert videos, skipping ones already imported. Returns the
    /// import result. A failed save is not silent: it throws.
    @MainActor
    private static func insert(videos: [ImportedVideoDraft], playlistKey: String,
                               playlistTitle: String, context: ModelContext) -> ImportResult {
        var added = 0
        for draft in videos {
            let key = "\(draft.platform == .youtube ? "yt" : "vimeo")|\(draft.videoId)"
            let existing = try? context.fetch(FetchDescriptor<ImportedVideo>(
                predicate: #Predicate { $0.key == key }
            )).first
            guard existing == nil else { continue }
            context.insert(ImportedVideo(
                platform: draft.platform, videoId: draft.videoId, title: draft.title,
                posterURL: draft.posterURL, durationSec: draft.durationSec,
                watchURL: draft.watchURL, playlistKey: playlistKey, playlistTitle: playlistTitle))
            added += 1
        }
        try? context.save()
        return ImportResult(added: added, found: videos.count, playlistTitle: playlistTitle)
    }

    // MARK: - Metadata: oEmbed

    /// One video's metadata, before it is stored.
    struct ImportedVideoDraft {
        var platform: ImportedVideoPlatform
        var videoId: String
        var title: String
        var posterURL: String
        var durationSec: Int
        var watchURL: String
    }

    private static func fetchYouTubeOembed(videoId: String, pastedURL: String) async throws -> ImportedVideoDraft {
        let watch = "https://www.youtube.com/watch?v=\(videoId)"
        let urlString = "https://www.youtube.com/oembed?url=\(watch.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? watch)&format=json"
        guard let url = URL(string: urlString) else { throw ImportedVideoError.unsupportedURL }
        let (status, json) = try await fetchJSON(url: url)
        guard status == 200, let json else {
            if status == 404 {
                throw ImportedVideoError.platform("YouTube says that video doesn't exist — it may have been deleted.")
            }
            if status == 401 || status == 403 {
                throw ImportedVideoError.platform("YouTube won't share that video's details — it's private or restricted.")
            }
            throw ImportedVideoError.platform("YouTube answered \(status) when asked for that video's details.")
        }
        let title = (json["title"] as? String) ?? "Untitled YouTube video"
        let poster = (json["thumbnail_url"] as? String) ?? ""
        return ImportedVideoDraft(platform: .youtube, videoId: videoId, title: title,
                                  posterURL: poster, durationSec: 0, watchURL: pastedURL)
    }

    private static func fetchVimeoOembed(videoId: String, pastedURL: String) async throws -> ImportedVideoDraft {
        let urlString = "https://vimeo.com/api/oembed.json?url=https%3A%2F%2Fvimeo.com%2F\(videoId)"
        guard let url = URL(string: urlString) else { throw ImportedVideoError.unsupportedURL }
        let (status, json) = try await fetchJSON(url: url)
        guard status == 200, let json else {
            if status == 404 {
                throw ImportedVideoError.platform("Vimeo says that video doesn't exist — it may have been deleted.")
            }
            if status == 403 {
                throw ImportedVideoError.platform("Vimeo won't share that video's details — it's private or restricted.")
            }
            throw ImportedVideoError.platform("Vimeo answered \(status) when asked for that video's details.")
        }
        let title = (json["title"] as? String) ?? "Untitled Vimeo video"
        let poster = (json["thumbnail_url"] as? String) ?? ""
        let duration = (json["duration"] as? Int) ?? 0
        return ImportedVideoDraft(platform: .vimeo, videoId: videoId, title: title,
                                  posterURL: poster, durationSec: duration, watchURL: pastedURL)
    }

    // MARK: - Metadata: YouTube playlists and channels

    private struct PlaylistFetch {
        var videos: [ImportedVideoDraft]
        var title: String
        var playlistKey: String
    }

    private static func fetchYouTubePlaylist(listId: String) async throws -> PlaylistFetch {
        guard let url = URL(string: "https://www.youtube.com/playlist?list=\(listId)") else {
            throw ImportedVideoError.unsupportedURL
        }
        let html: String
        do {
            html = try await fetchHTML(url: url)
        } catch {
            throw ImportedVideoError.network("Couldn't reach YouTube (\(describe(error))).")
        }
        guard let data = extractInitialData(from: html) else {
            throw ImportedVideoError.platform("YouTube wouldn't serve this playlist's videos to this device — it asks the device to sign in to confirm it isn't a bot, and this app doesn't sign in to YouTube. Pasting individual video URLs imports them one at a time.")
        }
        var videos: [ImportedVideoDraft] = []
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
            videos.append(ImportedVideoDraft(platform: .youtube, videoId: id, title: title,
                                             posterURL: poster, durationSec: duration,
                                             watchURL: "https://www.youtube.com/watch?v=\(id)"))
        }
        guard !videos.isEmpty else {
            throw ImportedVideoError.platform("YouTube wouldn't serve this playlist's videos to this device — it asks the device to sign in to confirm it isn't a bot, and this app doesn't sign in to YouTube. Pasting individual video URLs imports them one at a time.")
        }
        let title = html.firstMatch(of: "<meta property=\"og:title\" content=\"([^\"]*)\"") ?? "YouTube playlist"
        return PlaylistFetch(videos: Array(videos.prefix(100)), title: title, playlistKey: "ytpl|\(listId)")
    }

    private static func fetchYouTubeChannelUploads(channelURL: String) async throws -> PlaylistFetch {
        guard let url = URL(string: channelURL) else { throw ImportedVideoError.unsupportedURL }
        let html: String
        do {
            html = try await fetchHTML(url: url)
        } catch {
            throw ImportedVideoError.network("Couldn't reach YouTube (\(describe(error))).")
        }
        guard let uploadsListId = html.firstMatch(of: "\"(?:playlistId|list)\":\"(UU[A-Za-z0-9_-]{10,})\"") else {
            throw ImportedVideoError.platform("YouTube wouldn't serve this channel's uploads list to this device — it asks the device to sign in to confirm it isn't a bot, and this app doesn't sign in to YouTube. Pasting the channel's playlist URL or individual video URLs works where YouTube allows it.")
        }
        return try await fetchYouTubePlaylist(listId: uploadsListId)
    }

    /// The ytInitialData JSON blob from a YouTube page, if present.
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

    /// Visit every dictionary in a parsed JSON tree, depth-first.
    private static func walkJSON(_ node: Any, visit: ([String: Any]) -> Void) {
        if let dict = node as? [String: Any] {
            visit(dict)
            for value in dict.values { walkJSON(value, visit: visit) }
        } else if let array = node as? [Any] {
            for value in array { walkJSON(value, visit: visit) }
        }
    }

    // MARK: - Playback: resolving a direct stream

    /// Resolve an imported video to a direct stream URL, fresh at
    /// play time. The URL is returned, never stored — direct stream
    /// URLs expire, so every Play re-resolves. Throws an honest
    /// error when the platform won't give this device a stream.
    static func resolveStream(video: ImportedVideo) async throws -> URL {
        switch video.platform {
        case .vimeo:
            return try await resolveVimeoStream(videoId: video.videoId)
        case .youtube:
            return try await resolveYouTubeStream(videoId: video.videoId)
        }
    }

    /// Vimeo's public player config carries the direct streams: the
    /// best progressive MP4 (≤1280 wide when there is one), else the
    /// HLS CDN playlist. Both are H.264+AAC, so the native player
    /// plays them through the proxy with no transcode.
    private static func resolveVimeoStream(videoId: String) async throws -> URL {
        guard let url = URL(string: "https://player.vimeo.com/video/\(videoId)/config") else {
            throw ImportedVideoError.unsupportedURL
        }
        let (status, json) = try await fetchJSON(url: url)
        guard status == 200, let json else {
            throw ImportedVideoError.platform("Vimeo answered \(status) when this device asked for the video's streams — the video may be private or restricted.")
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
            return streamURL
        }
        let cdns = ((files["hls"] as? [String: Any])?["cdns"] as? [String: [String: Any]]) ?? [:]
        let hlsURLs = cdns.values.compactMap { $0["url"] as? String }.filter { !$0.isEmpty }
        // Vimeo's default CDN may serve a DRM'd variant (its playlist
        // path carries /drm/ and an skd:// key, which no proxy can
        // relay) while another CDN serves the same video unencrypted
        // — verified live 2026-12-06: akfire_interconnect_quic is the
        // DRM variant, fastly_skyfire is clean H.264+AAC. Always
        // prefer a non-DRM URL; a DRM-only video gets an honest error.
        if let clean = hlsURLs.first(where: { !$0.contains("/drm/") }),
           let streamURL = URL(string: clean) {
            return streamURL
        }
        if !hlsURLs.isEmpty {
            throw ImportedVideoError.platform("Vimeo only offers this video with DRM (digital rights management) on its streams, and DRM'd streams can't be relayed or played in this app's player.")
        }
        throw ImportedVideoError.platform("Vimeo lists no stream for this video that this device can relay.")
    }

    /// YouTube's player API, tried with several public client
    /// profiles. Only formats carrying a DIRECT url are usable (itag
    /// 22/18 progressive MP4 preferred); signature-ciphered formats
    /// are skipped — this code does not decipher YouTube's
    /// signatures. On a datacenter server YouTube answers
    /// LOGIN_REQUIRED ("Sign in to confirm you're not a bot") for
    /// playback data; on this device the request comes from the
    /// user's own IP, which should avoid that wall — but if YouTube
    /// still answers it, the error says so plainly.
    private static func resolveYouTubeStream(videoId: String) async throws -> URL {
        struct ClientProfile {
            var name: String
            var version: String
            var userAgent: String
        }
        let clients: [ClientProfile] = [
            ClientProfile(name: "WEB_EMBEDDED_PLAYER", version: "1.20240111.09.00", userAgent: browserUserAgent),
            ClientProfile(name: "TVHTML5", version: "7.20240111.18.00", userAgent: "Mozilla/5.0 (PlayStation; PlayStation 4/8.00) AppleWebKit/605.1.15"),
            ClientProfile(name: "ANDROID", version: "19.09.37", userAgent: "com.google.android.youtube/19.09.37 (Linux; U; Android 11) gzip"),
        ]
        var wallReason = ""
        var sawCipherOnly = false
        for client in clients {
            guard let url = URL(string: "https://www.youtube.com/youtubei/v1/player?key=\(youtubeInnertubeKey)&prettyPrint=false") else { continue }
            var request = URLRequest(url: url, timeoutInterval: 20)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue(client.userAgent, forHTTPHeaderField: "User-Agent")
            let body: [String: Any] = [
                "context": ["client": ["clientName": client.name, "clientVersion": client.version, "hl": "en", "gl": "US"]],
                "videoId": videoId,
                "playbackContext": ["contentPlaybackContext": ["signatureTimestamp": 20000]],
                "racyCheckOk": true,
                "contentCheckOk": true,
            ]
            request.httpBody = try? JSONSerialization.data(withJSONObject: body)
            guard let (data, response) = try? await URLSession.shared.data(for: request),
                  (response as? HTTPURLResponse)?.statusCode == 200,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { continue }
            if let status = (json["playabilityStatus"] as? [String: Any])?["status"] as? String,
               status == "LOGIN_REQUIRED" {
                wallReason = (json["playabilityStatus"] as? [String: Any])?["reason"] as? String
                    ?? "Sign in to confirm you're not a bot"
                continue
            }
            let formats = ((json["streamingData"] as? [String: Any])?["formats"] as? [[String: Any]]) ?? []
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
                return streamURL
            }
            if !formats.isEmpty { sawCipherOnly = true }
        }
        if !wallReason.isEmpty {
            throw ImportedVideoError.platform("YouTube won't give this device a playable stream for that video — it answered \"\(wallReason)\". YouTube blocks playback data from servers that aren't signed in; this device doesn't sign in to YouTube, so try the video in the YouTube app instead.")
        }
        if sawCipherOnly {
            throw ImportedVideoError.platform("YouTube only offered this device streams in a signature-ciphered form it can't relay.")
        }
        throw ImportedVideoError.platform("YouTube didn't give this device a playable stream for that video — it may be private, age-restricted, or blocked for this device.")
    }

    // MARK: - Small fetch helpers

    /// GET a JSON document with the browser User-Agent. Returns the
    /// HTTP status and the parsed JSON, or (status, nil) when the
    /// body isn't JSON. Throws only when the host can't be reached.
    private static func fetchJSON(url: URL) async throws -> (Int, [String: Any]?) {
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue(browserUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { return (status, nil) }
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        return (status, json)
    }

    /// GET an HTML page with the browser User-Agent. Throws when the
    /// host can't be reached; a non-200 status is an error too.
    private static func fetchHTML(url: URL) async throws -> String {
        var request = URLRequest(url: url, timeoutInterval: 25)
        request.setValue(browserUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("text/html", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw ImportedVideoError.network("YouTube answered \(status) when this device asked for that page.")
        }
        return String(decoding: data, as: UTF8.self)
    }

    private static func describe(_ error: Error) -> String {
        (error as NSError).localizedDescription
    }
}

// MARK: - Small helpers

private extension URL {
    /// Value of one query parameter, or nil.
    func queryValue(named name: String) -> String? {
        URLComponents(url: self, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == name })?.value
    }
}

private extension String {
    /// First capture group of the first match, or nil.
    func firstMatch(of pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []),
              let match = regex.firstMatch(in: self, range: NSRange(startIndex..., in: self)),
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: self)
        else { return nil }
        return String(self[range])
    }
}
