// LivePageResolverV2.swift
//
// Live channels whose playlist address is a web page,
// not a stream — Eric's decision Dec 10, 2026:
// "Resolve YouTube live channels to real streams."
//
// The evidence was his TV screenshot the same day:
// channel origin youtube.com/user/canalabctv/live
// fetched through the local proxy with HTTP 200
// (~653 KB of HTML, redirected to m.youtube.com), and
// AVPlayer then failed -11850 → -12939 because it had
// been handed a web page, not HLS. The Free-TV sample
// alone carries 126 YouTube page URLs (counted Dec 10,
// 2026: 37 /@handle/live, 29 /c/…/live, 25
// /channel/…/live, 13 watch?v=…, 6 /user/…/live, and
// 16 legacy custom forms like /euronews/live), 4 Twitch
// pages, and 2 Dailymotion pages.
//
// What was verified live before this was written
// (Dec 10, 2026, from the build VM — not a device):
//
//   - A YouTube live page fetched with DESKTOP browser
//     headers carries no hlsManifestUrl (adaptive
//     formats only, separate audio/video — nothing
//     AVPlayer can take). The same page fetched with
//     the iOS Safari header set this app already uses
//     (ImportedVideoMetadataV2.iosSafariUserAgent) is
//     served by m.youtube.com and DOES carry
//     streamingData.hlsManifestUrl — a real
//     manifest.googlevideo.com HLS master. Verified
//     for /user/canalabctv/live (ABC TV, Eric's test
//     case), /@EuronewsAlbania/live,
//     /c/todonoticias/live, /euronews/live, and
//     watch?v= live videos (India Today, Aaj Tak).
//   - Channel-live URLs need no video id up front: the
//     page's canonical link names the live video
//     (canalabctv → watch?v=momknitqqSs that day), and
//     a channel that is not live serves the channel
//     page instead — no canonical video, no manifest —
//     which is how "not live right now" is told apart
//     from a resolver failure.
//   - The manifest and its variants fetch as ordinary
//     HLS (200, application/vnd.apple.mpegurl, muxed
//     avc1+mp4a variants, no separate audio rendition),
//     so the resolved stream plays through
//     LocalProxyServer exactly like any other origin —
//     the proxy already sends its YouTube browser
//     header set to googlevideo hosts. Segments are
//     IP-bound (the VM's rotating egress got 403s on
//     segments while manifests answered 200), which is
//     precisely why resolution happens on the device
//     at play time and the proxy fetches from that same
//     device and address.
//   - The imported-video player-API (innertube)
//     resolver answered UNPLAYABLE / LOGIN_REQUIRED
//     for these live videos from the VM, so it is the
//     fallback here, never the primary: it runs only
//     when the page says the video is playable but
//     carried no manifest. On a residential device it
//     may do better; the page path does not depend on
//     it either way.
//
// Rules, mirroring the imported-video contract (B.5):
// resolve at play time, every play; a resolved
// googlevideo URL expires and is address-bound, so it
// is never stored on a channel row and never cached
// across plays (Retry after a failure must re-resolve,
// not replay the manifest that just failed). The
// resolved origin carries no playlist headers and no
// Authorization — a playlist's Keychain secret is for
// its own host, never for Google's. Failure is plain
// language naming the real problem, and the player
// models fall through to the channel's next origin
// exactly as they do for a stream that would not play.
//
// Twitch / Dailymotion / Vimeo pages are recognised and
// refused plainly instead of being fed to a player as
// HTML. No Twitch resolver is built here — Eric picked
// YouTube; a Twitch page says so honestly.

import Foundation

/// What one live origin's address actually is.
enum LiveOriginKindV2: Equatable, Sendable {
    /// A stream address (or anything unrecognised):
    /// play it through the proxy as before.
    case stream
    /// A YouTube page. `pageURL` is the page to fetch
    /// (a clean watch URL when the video is known, the
    /// channel's /live page otherwise); `videoId` is ""
    /// for channel-live URLs, whose live video only the
    /// page itself can name.
    case youTubePage(pageURL: String, videoId: String)
    /// A recognised video web page this app does not
    /// resolve for live channels ("Twitch", …).
    case unresolvablePage(service: String)
}

enum LivePageErrorV2: LocalizedError {
    /// The whole plain-language sentence, ready to show.
    case plain(String)

    var errorDescription: String? {
        switch self {
        case .plain(let sentence): return sentence
        }
    }
}

/// What a fetched YouTube page told us. Pure parse
/// output, so the rules are testable with fixtures
/// instead of the network.
struct YouTubeLivePageV2: Equatable, Sendable {
    /// streamingData.hlsManifestUrl, JSON-unescaped, or "".
    var hlsManifestURL: String = ""
    /// The video the canonical link (or og:url) names, or "".
    var videoId: String = ""
    /// playabilityStatus.status ("OK", "UNPLAYABLE",
    /// "LOGIN_REQUIRED", "LIVE_STREAM_OFFLINE", …), or "".
    var playabilityStatus: String = ""
    /// playabilityStatus.reason, when YouTube gave one.
    var playabilityReason: String = ""
}

enum LivePageResolverV2 {

    // MARK: - Classification

    /// Extensions that are streams whatever host serves
    /// them — a .m3u8 on a Dailymotion CDN host is a
    /// stream, not a Dailymotion page.
    private static let streamExtensions: Set<String> = [
        "m3u8", "ts", "mp4", "m4v", "mov", "mkv", "mpd", "avi", "mpg", "mpeg", "webm",
    ]

    static func classify(urlString: String) -> LiveOriginKindV2 {
        guard let url = URL(string: urlString.trimmingCharacters(in: .whitespacesAndNewlines)),
              let host = url.host?.lowercased()
        else { return .stream }
        if streamExtensions.contains(url.pathExtension.lowercased()) {
            return .stream
        }
        let segments = url.pathComponents.filter { $0 != "/" }

        if isYouTubeHost(host) {
            // A known video, in any of its forms: watch?v=,
            // youtu.be/<id>, /live/<id>, /shorts/<id>,
            // /embed/<id>, /v/<id> — the imported-video
            // extractor already knows them all. The page
            // fetched is the clean watch URL, so a stray
            // list= or tracking parameter cannot turn the
            // answer into a playlist page.
            let videoId = ImportedVideoMetadataV2.extractYouTubeId(from: url)
            if !videoId.isEmpty {
                return .youTubePage(
                    pageURL: "https://www.youtube.com/watch?v=\(videoId)",
                    videoId: videoId)
            }
            // A channel's live page: /@handle/live,
            // /c/<name>/live, /channel/<id>/live,
            // /user/<name>/live, and the legacy custom
            // form /euronews/live — anything whose last
            // segment is "live" with a channel in front
            // of it. (/live/<id> was a video, above.)
            if segments.count >= 2, segments.last == "live" {
                return .youTubePage(pageURL: httpsURLString(url), videoId: "")
            }
            // A bare channel address: its live page is one
            // segment away, and a live playlist pointing
            // at a channel means the channel's live stream.
            if let first = segments.first,
               first.hasPrefix("@") || first == "channel" || first == "user" || first == "c" {
                return .youTubePage(
                    pageURL: httpsURLString(url.appendingPathComponent("live")),
                    videoId: "")
            }
            // Playlists, search results, the front page:
            // YouTube pages with no one live stream in them.
            return .unresolvablePage(service: "YouTube")
        }

        if host == "twitch.tv" || host.hasSuffix(".twitch.tv") {
            return segments.isEmpty ? .stream : .unresolvablePage(service: "Twitch")
        }
        if host == "dailymotion.com" || host == "www.dailymotion.com" {
            return segments.first == "video"
                ? .unresolvablePage(service: "Dailymotion") : .stream
        }
        if host == "vimeo.com" || host == "www.vimeo.com" {
            // Imported Vimeo videos resolve (M9); a Vimeo
            // page sitting in a live playlist is not
            // resolved here, and says so instead of
            // handing HTML to the player.
            return segments.first.flatMap { Int($0) } != nil
                ? .unresolvablePage(service: "Vimeo") : .stream
        }
        return .stream
    }

    private static func isYouTubeHost(_ host: String) -> Bool {
        host == "youtu.be"
            || host == "youtube.com" || host.hasSuffix(".youtube.com")
            || host == "youtube-nocookie.com" || host.hasSuffix(".youtube-nocookie.com")
    }

    /// The same address over HTTPS: YouTube pages are
    /// fetched securely whatever the playlist wrote.
    private static func httpsURLString(_ url: URL) -> String {
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.scheme = "https"
        components?.query = nil
        components?.fragment = nil
        return components?.url?.absoluteString ?? url.absoluteString
    }

    // MARK: - Resolving one origin

    /// The origin to actually play: the address itself
    /// for a stream, the resolved HLS manifest for a
    /// YouTube page. Throws the plain sentence to show
    /// when the page cannot become a stream; the caller
    /// falls through to the channel's next origin.
    /// `record` is the player model's diagnostics step,
    /// so resolution is visible in the record either way.
    /// The resolved URL itself is never recorded — its
    /// path carries this device's address and a
    /// signature (see ProxyLogEntry.hostAndPath).
    static func playableOrigin(
        for origin: StreamOrigin,
        record: (String, String) -> Void
    ) async throws -> StreamOrigin {
        switch classify(urlString: origin.url) {
        case .stream:
            return origin
        case .unresolvablePage(let service):
            record("Web page, not a stream",
                   "\(origin.host) — a \(service) page; not handed to the player")
            throw LivePageErrorV2.plain(unresolvableMessage(service: service))
        case .youTubePage(let pageURL, let knownVideoId):
            record("Resolving YouTube page",
                   knownVideoId.isEmpty
                       ? "\(origin.host) — channel live page, no video id in the address"
                       : "\(origin.host) — video \(knownVideoId)")
            let streamURL = try await resolveYouTubePage(
                pageURL: pageURL, knownVideoId: knownVideoId, record: record)
            // No playlist headers, no Authorization: the
            // proxy sends its own YouTube browser set to
            // googlevideo hosts, and a playlist's secret
            // belongs to its own host only.
            return StreamOrigin(url: streamURL.absoluteString)
        }
    }

    static func unresolvableMessage(service: String) -> String {
        if service == "YouTube" {
            return "This channel points to a YouTube page that isn't a video or a channel's live stream — a playlist or listing page has no one stream to play."
        }
        return "This channel points to a \(service) web page, not a stream, and this app doesn't resolve \(service) pages into streams yet — so there is nothing here the player can play."
    }

    private static func resolveYouTubePage(
        pageURL: String, knownVideoId: String,
        record: (String, String) -> Void
    ) async throws -> URL {
        guard let url = URL(string: pageURL) else {
            throw LivePageErrorV2.plain(
                "This channel points to a YouTube page whose address this app couldn't read.")
        }
        let html = try await fetchLivePage(url: url)
        let page = parseYouTubePage(html: html)
        if !page.hlsManifestURL.isEmpty, let manifest = URL(string: page.hlsManifestURL) {
            record("YouTube stream resolved",
                   "HLS manifest from the live page"
                       + (page.videoId.isEmpty ? "" : " — video \(page.videoId)"))
            return manifest
        }
        let videoId = page.videoId.isEmpty ? knownVideoId : page.videoId
        // The page says the video is playable but carried
        // no manifest (YouTube varies what a page gets):
        // the imported-video player-API resolver is the
        // one fallback, extended to take the HLS manifest
        // a live video offers. A page that says private /
        // offline / unplayable is believed instead —
        // asking the player API as well would only stall
        // the channel on its way to the same answer.
        if page.playabilityStatus == "OK", !videoId.isEmpty {
            record("No manifest on the page",
                   "video \(videoId) is playable — trying YouTube's player API")
            do {
                let resolved = try await ImportedStreamResolverV2.resolveYouTubeStream(
                    videoId: videoId, preferHLS: true)
                record("YouTube stream resolved",
                       "player API — \(resolved.mimeType.isEmpty ? "stream" : resolved.mimeType)")
                return resolved.url
            } catch {
                record("Player API gave no stream", error.localizedDescription)
            }
        }
        let message = failureMessage(page: page, knownVideoId: knownVideoId)
        record("YouTube page did not resolve",
               page.playabilityStatus.isEmpty
                   ? "no manifest and no playability answer"
                   : "\(page.playabilityStatus)"
                       + (page.playabilityReason.isEmpty ? "" : ": \(page.playabilityReason)"))
        throw LivePageErrorV2.plain(message)
    }

    /// GET the live page with the iOS Safari header set —
    /// the headers that make YouTube serve the mobile
    /// page carrying the HLS manifest (see the header).
    /// The same set on tvOS: the page a TV user agent
    /// gets has no manifest, and the stream the mobile
    /// page names plays on either device.
    private static func fetchLivePage(url: URL) async throws -> String {
        var request = URLRequest(url: url, timeoutInterval: 25)
        ImportedVideoMetadataV2.applyBrowserHeaders(
            to: &request, userAgent: ImportedVideoMetadataV2.iosSafariUserAgent,
            accept: "text/html", referer: "https://www.youtube.com/",
            origin: nil, secFetchDest: "document", secFetchMode: "navigate",
            secFetchSite: "same-origin")
        let data: Data
        let status: Int
        do {
            let (body, response) = try await URLSession.shared.data(for: request)
            data = body
            status = (response as? HTTPURLResponse)?.statusCode ?? 0
        } catch {
            ProxyLog.shared.appendUpstream(
                method: "GET", url: url, status: nil, bytes: 0,
                note: "YouTube live page — no response: \(error.localizedDescription)")
            throw LivePageErrorV2.plain(
                "This channel points to a YouTube page, and YouTube couldn't be reached to resolve its live stream (\(error.localizedDescription)).")
        }
        ProxyLog.shared.appendUpstream(
            method: "GET", url: url, status: status, bytes: data.count,
            note: "YouTube live page — iOS Safari headers")
        guard (200..<300).contains(status) else {
            throw LivePageErrorV2.plain(status == 404
                ? "This channel points to a YouTube page that no longer exists — YouTube answered 404. The channel or video has likely been removed or renamed."
                : "This channel points to a YouTube page, and YouTube answered \(status) when this device asked for it, so its live stream couldn't be resolved.")
        }
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: - Parsing the page (pure)

    /// The manifest, the video, and YouTube's own
    /// playability answer out of a live page's HTML.
    /// Deliberately narrow regexes over the three fields
    /// that decide the play, not a parse of the whole
    /// ytInitialPlayerResponse: the blob is hundreds of
    /// kilobytes and its shape is YouTube's to change,
    /// while these fields are what the mobile player
    /// itself reads.
    static func parseYouTubePage(html: String) -> YouTubeLivePageV2 {
        var page = YouTubeLivePageV2()
        if let raw = firstCapture(
            of: "\"hlsManifestUrl\":\"((?:[^\"\\\\]|\\\\.)*)\"", in: html) {
            page.hlsManifestURL = jsonUnescaped(raw)
        }
        // The canonical link names the live video on a
        // channel-live page; on a dead video YouTube
        // writes href="undefined", which names nothing.
        let canonical = firstCapture(
            of: "<link rel=\"canonical\" href=\"([^\"]+)\"", in: html)
            ?? firstCapture(of: "<meta property=\"og:url\" content=\"([^\"]+)\"", in: html)
            ?? ""
        if let canonicalURL = URL(string: canonical), canonicalURL.host != nil {
            page.videoId = ImportedVideoMetadataV2.extractYouTubeId(from: canonicalURL)
        }
        if let status = firstCapture(
            of: "\"playabilityStatus\":\\{\"status\":\"([^\"]+)\"", in: html) {
            page.playabilityStatus = status
        }
        if let reason = firstCapture(
            of: "\"playabilityStatus\":\\{\"status\":\"[^\"]+\",\"reason\":\"((?:[^\"\\\\]|\\\\.)*)\"",
            in: html) {
            page.playabilityReason = jsonUnescaped(reason)
        }
        return page
    }

    /// The plain sentence for a page that gave no stream,
    /// from YouTube's own answer where there is one.
    static func failureMessage(page: YouTubeLivePageV2, knownVideoId: String) -> String {
        let reason = page.playabilityReason
        switch page.playabilityStatus {
        case "LIVE_STREAM_OFFLINE":
            return "This channel points to a YouTube live stream that isn't live right now."
        case "LOGIN_REQUIRED" where reason.lowercased().contains("private"):
            return "This channel points to a YouTube video that is private, so YouTube won't give this device its stream."
        case "LOGIN_REQUIRED":
            return "This channel points to a YouTube page, and YouTube asked this device to sign in before it would give up the stream"
                + (reason.isEmpty ? "." : " (\"\(reason)\").")
                + " This app doesn't sign in to YouTube."
        case "UNPLAYABLE", "ERROR", "AGE_CHECK_REQUIRED", "CONTENT_CHECK_REQUIRED":
            return "This channel points to a YouTube page, and YouTube says it can't be played"
                + (reason.isEmpty ? "." : ": \"\(reason)\"")
        case "OK":
            return "This channel points to a YouTube page and the video is playable, but YouTube didn't give this device a stream address for it — neither the page nor the player API carried one."
        default:
            // No playability answer at all. On a channel
            // address that is the channel page itself —
            // the shape YouTube serves when the channel is
            // not live (verified Dec 10, 2026).
            if knownVideoId.isEmpty, page.videoId.isEmpty {
                return "This channel points to a YouTube channel that doesn't appear to be live right now — YouTube served the channel page, not a live stream."
            }
            return "This channel points to a YouTube page and the live stream couldn't be resolved — YouTube's page carried no stream address this app could read."
        }
    }

    // MARK: - Small helpers

    private static func firstCapture(of pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []),
              let match = regex.firstMatch(
                in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: text)
        else { return nil }
        return String(text[range])
    }

    /// One JSON string's contents, unescaped the way JSON
    /// wrote them (\u0026 for &, \/ for /, …) — by handing
    /// the quoted string back to the JSON parser rather
    /// than replacing escapes by hand.
    private static func jsonUnescaped(_ raw: String) -> String {
        guard let data = "\"\(raw)\"".data(using: .utf8),
              let value = try? JSONSerialization.jsonObject(
                with: data, options: [.fragmentsAllowed]) as? String
        else { return raw }
        return value
    }
}
