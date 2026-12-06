// LocalProxyServer.swift
//
// The local proxy — Checkpoint 3.
//
// A tiny HTTP server running on the device (Network framework,
// loopback only, ephemeral port). AVPlayer cannot set Referer /
// User-Agent headers on its own requests, and requests from this
// device — the user's own IP — are not the datacenter requests that
// get bot-blocked. So the player talks only to this proxy, and the
// proxy talks to the origin with the headers the channel needs:
//
//   GET /play/<sessionId>            fetch the origin playlist,
//                                    rewrite it, hand it to AVPlayer
//   GET /play/<sessionId>?u=<b64>    fetch that playlist URL instead
//                                    (variant / audio rendition)
//   GET /seg/<sessionId>?u=<b64>     relay one segment / key / init
//                                    file, forwarding Range
//   GET /health                      "ok"
//
// Playlist rewriting mirrors the web app's proxy (server/src/
// actions.ts in CoderCookE/iptv), including the two fixes that
// mattered there:
//
// - A master playlist is NOT flattened to its best variant: when
//   the variant names a separate AUDIO rendition (Pluto's stitcher
//   does — 90's Kids is one), the audio playlist is relayed too and
//   the player gets a real master declaring both. Flattening hands
//   the native player a media playlist that doesn't match the
//   stream it describes, and it rejects it (media error 4).
// - A live DVR window is tail-trimmed to the last 16 segments, with
//   the key/init state in force at the cut re-emitted and
//   EXT-X-MEDIA-SEQUENCE advanced, so numbering stays truthful.
//
// Sessions are short-lived: one per play attempt, ended when the
// player stops. Nothing is bundled and no key is involved here.
//
// Reachability fix (every channel failing with "resource
// unavailable" on the phone): AVPlayer surfaces the proxy's
// HTTP 410 Gone as NSURLError -1008, "resource unavailable".
// Sessions used to vanish the instant an attempt was superseded,
// so any request still in flight for that session 410'd. Ended
// sessions now stay resolvable for a short grace period, the
// listener is health-checked before its URL is handed to the
// player, a failed start no longer latches the proxy dead for the
// whole launch, and responses are no longer cut off by cancelling
// the connection the moment the bytes are queued.
//
// Range-probe fix (the same error, still on every channel after
// the fix above): AVPlayer probes a URL with no media extension
// with `Range: bytes=0-1` to sniff its content type, and the
// /play/<id> URL has no extension. The proxy used to forward
// that Range to the origin, so a Range-honouring origin answered
// 206 with just the first two bytes ("#E"), which the proxy then
// returned as if it were the whole playlist — a 206 with no
// Content-Range and a 2-byte body that is not a playlist.
// AVPlayer treats that as the resource being unavailable (-1008)
// and never issues the full request, and Retry repeats the same
// probe, so it failed deterministically on every channel. The
// web proxy never forwards Range on playlist fetches. Playlist
// fetches here now never forward Range either: a playlist is
// always fetched whole and served whole with 200. Range is only
// honoured on /seg (segments/keys/init) and on direct media
// files, where it is relayed with its Content-Range intact.

import Combine
import Foundation
import Network

/// A play attempt: the origins to try, in order.
struct ProxySession {
    let id: String
    let origins: [StreamOrigin]
    let createdAt: Date
}

enum LocalProxyError: LocalizedError {
    case notRunning
    case noSession
    case upstream(host: String, status: Int)
    case notAPlaylist(host: String, contentType: String)
    case noVariant
    case tooDeep

    var errorDescription: String? {
        switch self {
        case .notRunning:
            return "The local proxy isn't running."
        case .noSession:
            return "That play session has ended — open the channel again."
        case .upstream(let host, let status):
            return "The stream host (\(host)) answered HTTP \(status)."
        case .notAPlaylist(let host, let contentType):
            return "The stream host (\(host)) answered with \(contentType.isEmpty ? "something that isn't a playlist" : contentType) instead of an HLS playlist — the channel is likely offline, geo-blocked, or its address has changed."
        case .noVariant:
            return "The master playlist has no playable variant."
        case .tooDeep:
            return "That playlist nests too many levels deep to proxy."
        }
    }
}

final class LocalProxyServer {
    static let shared = LocalProxyServer()

    /// Live DVR windows are trimmed to this many trailing segments.
    static let liveTailSegments = 16
    /// Master playlists are followed at most this deep.
    static let maxPlaylistDepth = 2

    private let queue = DispatchQueue(label: "iptv.localproxy", qos: .userInitiated)
    private var listener: NWListener?
    private var port: UInt16?
    private var sessions: [String: ProxySession] = [:]
    /// Sessions ended recently, kept resolvable so requests already
    /// in flight for them don't 410. Without this grace period the
    /// player reads HTTP 410 Gone as "resource unavailable" (-1008).
    private var retiredSessions: [String: (session: ProxySession, retiredAt: Date)] = [:]
    /// How long an ended session still answers requests.
    static let sessionGraceSeconds: TimeInterval = 15
    private var startContinuations: [CheckedContinuation<URL?, Never>] = []

    private init() {}

    // MARK: - Lifecycle

    /// Start the listener (idempotent) and return its base URL.
    /// The URL is only returned after a real request to /health
    /// succeeds through the listener — a listener that reports
    /// ready but accepts nothing must never be handed to AVPlayer.
    /// A failed start does not latch: the next call tries again.
    func start() async -> URL? {
        if let base = baseURL { return base }
        return await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                guard let self else { continuation.resume(returning: nil); return }
                if let base = self.baseURL {
                    continuation.resume(returning: base)
                    return
                }
                self.startContinuations.append(continuation)
                if self.listener != nil { return } // start already in flight
                do {
                    let parameters = NWParameters.tcp
                    parameters.requiredInterfaceType = .loopback
                    let listener = try NWListener(using: parameters, on: NWEndpoint.Port(0))
                    self.listener = listener
                    listener.stateUpdateHandler = { [weak self] state in
                        guard let self else { return }
                        self.queue.async {
                            switch state {
                            case .ready:
                                if let port = listener.port {
                                    self.port = port.rawValue
                                }
                                // Prove it accepts connections before
                                // anyone is told the URL.
                                Task { [weak self] in
                                    await self?.finishStartAfterHealthCheck()
                                }
                            case .failed:
                                self.listener = nil
                                self.port = nil
                                let waiting = self.startContinuations
                                self.startContinuations = []
                                for cont in waiting { cont.resume(returning: nil) }
                            default:
                                // .cancelled and the rest: finishStart
                                // owns the continuations, so nothing
                                // is resumed twice from here.
                                break
                            }
                        }
                    }
                    listener.newConnectionHandler = { [weak self] connection in
                        self?.handle(connection)
                    }
                    listener.start(queue: self.queue)
                } catch {
                    self.listener = nil
                    self.port = nil
                    let waiting = self.startContinuations
                    self.startContinuations = []
                    for cont in waiting { cont.resume(returning: nil) }
                }
            }
        }
    }

    /// After the listener reports ready: fetch /health through it.
    /// On success, hand out the base URL; on failure, tear the
    /// listener down and report failure so the next start() retries.
    private func finishStartAfterHealthCheck() async {
        let ok = await checkHealth()
        queue.async { [weak self] in
            guard let self else { return }
            let waiting = self.startContinuations
            self.startContinuations = []
            if ok {
                let base = self.baseURL
                for cont in waiting { cont.resume(returning: base) }
            } else {
                let listener = self.listener
                self.listener = nil
                self.port = nil
                listener?.cancel()
                for cont in waiting { cont.resume(returning: nil) }
            }
        }
    }

    /// One real request through the listener. Runs off the proxy
    /// queue (the /health handler never touches it), so no deadlock.
    private func checkHealth() async -> Bool {
        guard let base = baseURL else { return false }
        var request = URLRequest(url: base.appendingPathComponent("health"), timeoutInterval: 2)
        request.httpMethod = "GET"
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            return (response as? HTTPURLResponse)?.statusCode == 200
                && data == Data("ok".utf8)
        } catch {
            return false
        }
    }

    func stop() {
        queue.async { [weak self] in
            self?.listener?.cancel()
            self?.listener = nil
            self?.port = nil
            self?.sessions = [:]
            self?.retiredSessions = [:]
        }
    }

    var baseURL: URL? {
        guard let port else { return nil }
        return URL(string: "http://127.0.0.1:\(port)")
    }

    var isRunning: Bool { baseURL != nil }

    // MARK: - Sessions

    /// Register a play attempt and return its id.
    func createSession(origins: [StreamOrigin]) -> String {
        let id = UUID().uuidString
        queue.sync {
            sessions[id] = ProxySession(id: id, origins: origins, createdAt: Date())
        }
        ProxyLog.shared.append(method: "SESSION", host: "local proxy",
                               path: "/play/\(String(id.prefix(8)))", status: nil, bytes: 0,
                               note: "session created — \(origins.count) origin\(origins.count == 1 ? "" : "s"), first host \(origins.first?.host ?? "(none)")")
        return id
    }

    func endSession(_ id: String) {
        queue.async { [weak self] in
            guard let self else { return }
            if let session = self.sessions.removeValue(forKey: id) {
                // Retire, don't vanish: requests already in flight
                // for this session (segments, keys, the audio
                // rendition) still get answered instead of 410.
                self.retiredSessions[id] = (session, Date())
            }
            self.pruneRetiredSessionsLocked()
        }
    }

    private func session(for id: String) -> ProxySession? {
        queue.sync {
            if let session = sessions[id] { return session }
            if let retired = retiredSessions[id],
               Date().timeIntervalSince(retired.retiredAt) < Self.sessionGraceSeconds {
                return retired.session
            }
            return nil
        }
    }

    /// Drop tombstones older than the grace period. Queue-only.
    private func pruneRetiredSessionsLocked() {
        let cutoff = Date().addingTimeInterval(-Self.sessionGraceSeconds)
        retiredSessions = retiredSessions.filter { $0.value.retiredAt > cutoff }
    }

    /// URL the player loads for a session: the session's first origin.
    func playURL(sessionId: String) -> URL? {
        guard let base = baseURL else { return nil }
        return base.appendingPathComponent("play").appendingPathComponent(sessionId)
    }

    // MARK: - URL helpers

    /// Proxy URL for one upstream URL inside a session.
    func proxiedURL(upstream: URL, sessionId: String, isPlaylist: Bool) -> URL? {
        guard let base = baseURL else { return nil }
        let encoded = Self.base64url(upstream.absoluteString)
        var components = URLComponents(
            url: base.appendingPathComponent(isPlaylist ? "play" : "seg")
                .appendingPathComponent(sessionId),
            resolvingAgainstBaseURL: false)
        components?.queryItems = [URLQueryItem(name: "u", value: encoded)]
        return components?.url
    }

    static func base64url(_ string: String) -> String {
        Data(string.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func decodeBase64url(_ string: String) -> String? {
        var base64 = string
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while base64.count % 4 != 0 { base64 += "=" }
        guard let data = Data(base64Encoded: base64) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    // MARK: - HTTP serving

    private func handle(_ connection: NWConnection) {
        connection.stateUpdateHandler = { state in
            if case .ready = state {
                self.receiveRequest(on: connection, accumulated: Data())
            }
        }
        connection.start(queue: queue)
    }

    private func receiveRequest(on connection: NWConnection, accumulated: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { connection.cancel(); return }
            var buffer = accumulated
            if let data { buffer.append(data) }
            if let range = buffer.range(of: Data("\r\n\r\n".utf8)) {
                let head = buffer[..<range.lowerBound]
                Task { await self.respond(to: head, on: connection) }
                return
            }
            if isComplete || error != nil || buffer.count >= 65536 {
                self.send(connection, status: 400, contentType: "text/plain", body: Data("Bad request".utf8))
                return
            }
            self.receiveRequest(on: connection, accumulated: buffer)
        }
    }

    private func respond(to head: Data, on connection: NWConnection) async {
        guard let headText = String(data: head, encoding: .utf8) else {
            send(connection, status: 400, contentType: "text/plain", body: Data("Bad request".utf8))
            return
        }
        let lines = headText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            send(connection, status: 400, contentType: "text/plain", body: Data("Bad request".utf8))
            return
        }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2, parts[0] == "GET" else {
            send(connection, status: 405, contentType: "text/plain", body: Data("Only GET is supported".utf8))
            return
        }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[name] = value
            }
        }
        let rawTarget = String(parts[1])
        // Origin-form is the norm ("GET /play/<id> HTTP/1.1"), but
        // some clients send absolute-form ("GET
        // http://127.0.0.1:PORT/play/<id> HTTP/1.1"). The old code
        // glued the absolute URI onto a host and 400'd every
        // request, which reads as "resource unavailable" upstream.
        var rawPath = rawTarget
        if rawTarget.hasPrefix("http://") || rawTarget.hasPrefix("https://") {
            if let absolute = URL(string: rawTarget) {
                rawPath = absolute.path
                if let query = absolute.query, !query.isEmpty {
                    rawPath += "?" + query
                }
            }
        }
        guard let url = URL(string: "http://127.0.0.1\(rawPath)"),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else {
            send(connection, status: 400, contentType: "text/plain", body: Data("Bad request".utf8))
            return
        }
        let pathParts = components.path.split(separator: "/").map(String.init)

        if pathParts == ["health"] {
            send(connection, status: 200, contentType: "text/plain", body: Data("ok".utf8))
            return
        }
        guard pathParts.count == 2, pathParts[0] == "play" || pathParts[0] == "seg" else {
            send(connection, status: 404, contentType: "text/plain", body: Data("Not found".utf8))
            return
        }
        let kind = pathParts[0]
        let sessionId = pathParts[1]
        guard let session = session(for: sessionId), let firstOrigin = session.origins.first else {
            ProxyLog.shared.append(method: "GET", host: "local proxy",
                                   path: "/\(kind)/\(sessionId)", status: 410, bytes: 0,
                                   note: "session not found or expired")
            send(connection, status: 410, contentType: "text/plain",
                 body: Data("That play session has ended — open the channel again.".utf8))
            return
        }
        let upstreamString: String?
        if let encoded = components.queryItems?.first(where: { $0.name == "u" })?.value {
            upstreamString = Self.decodeBase64url(encoded)
        } else {
            upstreamString = firstOrigin.url
        }
        guard let upstreamString, let upstreamURL = URL(string: upstreamString) else {
            send(connection, status: 400, contentType: "text/plain", body: Data("Bad upstream URL".utf8))
            return
        }

        if kind == "play" {
            // Playlists are never fetched with the client's Range:
            // AVPlayer probes an extension-less playlist URL with
            // `Range: bytes=0-1`, and forwarding that returns a
            // truncated 206 that the player rejects as unavailable
            // (see the file header). Range belongs only on /seg.
            await respondPlaylist(upstreamURL, session: session, origin: firstOrigin,
                                  range: headers["range"], on: connection)
        } else {
            await respondRelay(upstreamURL, origin: firstOrigin,
                               range: headers["range"], on: connection)
        }
    }

    // MARK: - Upstream fetching

    /// Fetch one upstream URL with an origin's headers. Redirects are
    /// followed by URLSession. Returns status, content type,
    /// upstream Content-Range (for 206 answers) and body.
    ///
    /// Browser headers experiment (2026-12-06): a resolved YouTube
    /// stream (googlevideo.com) arrives here with no Referer or
    /// User-Agent of its own — the importing service only hands the
    /// proxy a bare URL — so the proxy sends a full iOS Safari
    /// browser header set for YouTube/googlevideo hosts instead of
    /// URLSession's default. Honest caveat, as in
    /// ImportedVideoService: YouTube's bot detection also weighs IP
    /// reputation, TLS fingerprint, missing cookies, and request
    /// patterns, so headers may help or may not. No cookies are sent.
    private func fetchUpstream(_ url: URL, origin: StreamOrigin, range: String?) async throws -> (Int, String, String?, Data) {
        var request = URLRequest(url: url, timeoutInterval: 30)
        if !origin.referer.isEmpty {
            request.setValue(origin.referer, forHTTPHeaderField: "Referer")
        }
        if !origin.userAgent.isEmpty {
            request.setValue(origin.userAgent, forHTTPHeaderField: "User-Agent")
        }
        // Authenticated origin: send its Authorization header on
        // every upstream fetch — playlist, variant, audio rendition,
        // segment, key, and init file alike, since they all come
        // through here. The header value is never logged anywhere:
        // the proxy log records host and path only, and the session
        // log line records the first origin's host only.
        if !origin.authorization.isEmpty {
            request.setValue(origin.authorization, forHTTPHeaderField: "Authorization")
        }
        // YouTube / googlevideo with no origin headers of its own:
        // send the iOS Safari browser set, so the stream fetch looks
        // like a browser on this device, not a bare client.
        let host = url.host?.lowercased() ?? ""
        let isYouTubeHost = host == "youtube.com" || host.hasSuffix(".youtube.com")
            || host == "youtu.be" || host.hasSuffix(".googlevideo.com")
            || host == "googlevideo.com" || host.hasSuffix(".ytimg.com")
        var browserHeadersNote = ""
        if isYouTubeHost && origin.referer.isEmpty && origin.userAgent.isEmpty {
            request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1",
                             forHTTPHeaderField: "User-Agent")
            request.setValue("*/*", forHTTPHeaderField: "Accept")
            request.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
            request.setValue("https://www.youtube.com/", forHTTPHeaderField: "Referer")
            request.setValue("https://www.youtube.com", forHTTPHeaderField: "Origin")
            browserHeadersNote = "iOS Safari browser headers (YouTube)"
        }
        if let range {
            request.setValue(range, forHTTPHeaderField: "Range")
        }
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            ProxyLog.shared.appendUpstream(url: url, status: nil, bytes: 0,
                                           note: "could not be reached: \(error.localizedDescription)")
            throw error
        }
        guard let http = response as? HTTPURLResponse else {
            throw LocalProxyError.upstream(host: url.host ?? url.absoluteString, status: 0)
        }
        // Diagnostic log: host + path only, never the full URL or query.
        let rangeNote = range == nil ? "" : "Range: \(range!)"
        let note = [browserHeadersNote, rangeNote].filter { !$0.isEmpty }.joined(separator: "; ")
        ProxyLog.shared.appendUpstream(url: url, status: http.statusCode, bytes: data.count,
                                       note: note)
        return (http.statusCode, http.value(forHTTPHeaderField: "Content-Type") ?? "",
                http.value(forHTTPHeaderField: "Content-Range"), data)
    }

    // MARK: - Playlist endpoint

    /// The /play endpoint: fetch an origin playlist whole and serve
    /// it whole. The client's Range is accepted as an argument only
    /// so a direct media file can still be ranged below; it is
    /// NEVER forwarded on a playlist fetch (see the file header).
    /// Direct media files are detected by extension up front and
    /// go straight to the ranged relay, so a huge file is never
    /// downloaded whole just to discover it isn't a playlist.
    private func respondPlaylist(_ url: URL, session: ProxySession, origin: StreamOrigin,
                                 range: String?, on connection: NWConnection) async {
        // A known media-file extension is a direct file, not a
        // playlist: relay it with Range honoured, as /seg does.
        let mediaExtensions: Set<String> = [
            "mp4", "m4v", "mov", "mp3", "m4a", "aac", "ts", "m2ts",
            "webm", "ogv", "ogg", "mkv", "avi", "flv", "wmv",
        ]
        if mediaExtensions.contains(url.pathExtension.lowercased()) {
            await respondRelay(url, origin: origin, range: range, on: connection)
            return
        }
        do {
            // Fetch whole, with no Range: a playlist must be
            // returned whole with 200, never as a truncated 206.
            let (status, contentType, _, data) = try await fetchUpstream(url, origin: origin, range: nil)
            guard (200..<300).contains(status) else {
                throw LocalProxyError.upstream(host: url.host ?? url.absoluteString, status: status)
            }
            let text = String(decoding: data, as: UTF8.self)
                .replacingOccurrences(of: "\u{FEFF}", with: "")
            if text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("#EXTM3U") {
                let rewritten = try await rewritePlaylist(text, baseURL: url, session: session,
                                                          origin: origin, depth: 0)
                // Diagnostic log: what the player was actually handed —
                // the CODECS the rewritten playlist declares and
                // whether its audio rendition was relayed. A missing
                // CODECS or a dropped audio rendition is exactly what
                // makes Safari reject a stream with media error 4.
                var codecs = ""
                if let codecsLine = rewritten.components(separatedBy: .newlines)
                    .first(where: { $0.contains("CODECS=\"") }),
                   let start = codecsLine.range(of: "CODECS=\"")?.upperBound,
                   let end = codecsLine[start...].firstIndex(of: "\"") {
                    codecs = String(codecsLine[start..<end])
                }
                let hasAudio = rewritten.contains("#EXT-X-MEDIA:TYPE=AUDIO")
                let (host, path) = ProxyLogEntry.hostAndPath(of: url)
                ProxyLog.shared.append(method: "GET", host: host, path: path, status: 200,
                                       bytes: rewritten.utf8.count,
                                       note: "playlist served — CODECS=\(codecs.isEmpty ? "(none declared)" : codecs), audio rendition: \(hasAudio ? "yes" : "no")")
                send(connection, status: 200, contentType: "application/vnd.apple.mpegurl",
                     body: Data(rewritten.utf8))
            } else if url.pathExtension.lowercased() == "m3u8" {
                throw LocalProxyError.notAPlaylist(host: url.host ?? url.absoluteString, contentType: contentType)
            } else {
                // Not a playlist and not a known media file: relay
                // it as a direct file, with the client's Range
                // honoured and Content-Range passed through, so a
                // range probe never gets a truncated body served
                // as if it were the whole file.
                await respondRelay(url, origin: origin, range: range, on: connection)
            }
        } catch let error as LocalProxyError {
            send(connection, status: 502, contentType: "text/plain",
                 body: Data((error.localizedDescription).utf8))
        } catch {
            send(connection, status: 502, contentType: "text/plain",
                 body: Data("The stream host (\(url.host ?? url.absoluteString)) could not be reached: \(error.localizedDescription)".utf8))
        }
    }

    // MARK: - Segment / key / init relay

    private func respondRelay(_ url: URL, origin: StreamOrigin,
                              range: String?, on connection: NWConnection) async {
        do {
            let (status, contentType, contentRange, data) = try await fetchUpstream(url, origin: origin, range: range)
            guard (200..<300).contains(status) else {
                throw LocalProxyError.upstream(host: url.host ?? url.absoluteString, status: status)
            }
            var extra: [String: String] = [:]
            if let contentRange {
                extra["Content-Range"] = contentRange
                extra["Accept-Ranges"] = "bytes"
            }
            send(connection, status: status,
                 contentType: contentType.isEmpty ? "application/octet-stream" : contentType,
                 body: data, extraHeaders: extra)
        } catch let error as LocalProxyError {
            send(connection, status: 502, contentType: "text/plain",
                 body: Data((error.localizedDescription).utf8))
        } catch {
            send(connection, status: 502, contentType: "text/plain",
                 body: Data("The stream host (\(url.host ?? url.absoluteString)) could not be reached: \(error.localizedDescription)".utf8))
        }
    }

    // MARK: - Playlist rewriting

    /// Rewrite one playlist's URLs through the proxy. Master playlists
    /// keep their audio rendition (see the file header); media
    /// playlists are tail-trimmed when live.
    private func rewritePlaylist(_ text: String, baseURL: URL, session: ProxySession,
                                 origin: StreamOrigin, depth: Int) async throws -> String {
        if depth > Self.maxPlaylistDepth { throw LocalProxyError.tooDeep }
        let lines = text.components(separatedBy: .newlines)
        let hasStreamInf = lines.contains { $0.hasPrefix("#EXT-X-STREAM-INF") }

        if hasStreamInf {
            return try await rewriteMaster(lines, baseURL: baseURL, session: session,
                                           origin: origin, depth: depth)
        }
        return rewriteMedia(lines, baseURL: baseURL, session: session)
    }

    private func rewriteMaster(_ lines: [String], baseURL: URL, session: ProxySession,
                               origin: StreamOrigin, depth: Int) async throws -> String {
        // Best variant by BANDWIDTH, and the AUDIO group it names.
        var best: (bandwidth: Int, uri: String, tag: String)?
        var audioGroup = ""
        for (index, line) in lines.enumerated() {
            guard line.hasPrefix("#EXT-X-STREAM-INF") else { continue }
            let bandwidth = Int(line.bandwidthValue) ?? 0
            for candidate in lines[(index + 1)...] {
                let trimmed = candidate.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty { continue }
                if trimmed.hasPrefix("#") { break }
                if best == nil || bandwidth > best!.bandwidth {
                    best = (bandwidth, trimmed, line)
                    audioGroup = line.attributeValue(named: "AUDIO") ?? ""
                }
                break
            }
        }
        guard let best else { throw LocalProxyError.noVariant }
        let variantURL = URL(string: best.uri, relativeTo: baseURL)?.absoluteURL ?? baseURL

        // The variant's audio rendition, if it names one: default,
        // else autoselect, else the first in the group.
        var audio: (tag: String, uri: String)?
        if !audioGroup.isEmpty {
            var renditions: [(tag: String, uri: String, isDefault: Bool, auto: Bool)] = []
            for line in lines where line.hasPrefix("#EXT-X-MEDIA:") {
                guard line.contains("TYPE=AUDIO"),
                      line.attributeValue(named: "GROUP-ID") == audioGroup,
                      let uri = line.attributeValue(named: "URI")
                else { continue }
                renditions.append((line, uri, line.contains("DEFAULT=YES"), line.contains("AUTOSELECT=YES")))
            }
            if let chosen = renditions.first(where: { $0.isDefault })
                ?? renditions.first(where: { $0.auto })
                ?? renditions.first {
                audio = (chosen.tag, chosen.uri)
            }
        }

        guard let audio else {
            // No separate audio: fetch and rewrite the variant alone.
            let (status, _, _, data) = try await fetchUpstream(variantURL, origin: origin, range: nil)
            guard (200..<300).contains(status) else {
                throw LocalProxyError.upstream(host: variantURL.host ?? "", status: status)
            }
            let variantText = String(decoding: data, as: UTF8.self)
            guard variantText.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("#EXTM3U") else {
                throw LocalProxyError.notAPlaylist(host: variantURL.host ?? "", contentType: "")
            }
            return try await rewritePlaylist(variantText, baseURL: variantURL, session: session,
                                             origin: origin, depth: depth + 1)
        }

        // Variant + audio both relayed; hand the player a real master.
        // Each points at its own /play URL inside this session, which
        // fetches and rewrites that playlist on demand.
        let audioURL = URL(string: audio.uri, relativeTo: baseURL)?.absoluteURL ?? baseURL
        guard let variantProxy = proxiedURL(upstream: variantURL, sessionId: session.id, isPlaylist: true),
              let audioProxy = proxiedURL(upstream: audioURL, sessionId: session.id, isPlaylist: true)
        else { throw LocalProxyError.notRunning }
        let version = lines.first { $0.hasPrefix("#EXT-X-VERSION:") } ?? "#EXT-X-VERSION:5"
        let audioTag = audio.tag.replacingURI(with: audioProxy.absoluteString)
        // Drop the SUBTITLES reference: those renditions are not
        // relayed, and pointing at them would break the load.
        let variantTag = best.tag.removingAttribute(named: "SUBTITLES")
        return ["#EXTM3U", version, audioTag, variantTag, variantProxy.absoluteString]
            .joined(separator: "\n")
    }

    /// Rewrite a media playlist: every segment line and every
    /// URI="..." on #EXT-X-KEY / #EXT-X-MAP goes through the proxy.
    /// Live playlists are tail-trimmed (see the file header).
    private func rewriteMedia(_ lines: [String], baseURL: URL, session: ProxySession) -> String {
        let isLive = !lines.contains { $0.hasPrefix("#EXT-X-ENDLIST") }
        var mediaSequence = 0
        for line in lines {
            if line.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") {
                mediaSequence = Int(line.dropFirst("#EXT-X-MEDIA-SEQUENCE:".count)) ?? 0
            }
        }
        // Index segment lines (non-# lines) for the live tail trim.
        var segmentIndexes: [Int] = []
        for (index, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty, !trimmed.hasPrefix("#") { segmentIndexes.append(index) }
        }
        // Drop only the trimmed segments and each one's #EXTINF line
        // directly above it. Header tags (#EXT-X-VERSION,
        // #EXT-X-TARGETDURATION, …) are never dropped — losing them
        // would break the playlist.
        var dropIndexes = Set<Int>()
        var dropped = 0
        if isLive, segmentIndexes.count > Self.liveTailSegments {
            dropped = segmentIndexes.count - Self.liveTailSegments
            for segmentIndex in segmentIndexes.prefix(dropped) {
                dropIndexes.insert(segmentIndex)
                if segmentIndex > 0,
                   lines[segmentIndex - 1].trimmingCharacters(in: .whitespaces).hasPrefix("#EXTINF:") {
                    dropIndexes.insert(segmentIndex - 1)
                }
            }
        }
        let firstKeptSegment = segmentIndexes.dropFirst(dropped).first
        // Key/init state in force at the cut, re-emitted after it.
        var keyLine: String?
        var mapLine: String?
        if dropped > 0, let firstKeptSegment {
            for line in lines[..<firstKeptSegment] {
                if line.hasPrefix("#EXT-X-KEY") { keyLine = line }
                if line.hasPrefix("#EXT-X-MAP") { mapLine = line }
            }
        }

        var out: [String] = []
        var emittedKeyMap = false
        for (index, line) in lines.enumerated() {
            if dropIndexes.contains(index) { continue }
            if dropped > 0, !emittedKeyMap, index == firstKeptSegment {
                if let keyLine { out.append(rewriteURIAttribute(keyLine, baseURL: baseURL, session: session)) }
                if let mapLine { out.append(rewriteURIAttribute(mapLine, baseURL: baseURL, session: session)) }
                emittedKeyMap = true
            }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") {
                out.append("#EXT-X-MEDIA-SEQUENCE:\(mediaSequence + dropped)")
            } else if trimmed.hasPrefix("#EXT-X-KEY") || trimmed.hasPrefix("#EXT-X-MAP") {
                out.append(rewriteURIAttribute(line, baseURL: baseURL, session: session))
            } else if !trimmed.isEmpty, !trimmed.hasPrefix("#") {
                let upstream = URL(string: trimmed, relativeTo: baseURL)?.absoluteURL ?? baseURL
                out.append(proxiedURL(upstream: upstream, sessionId: session.id, isPlaylist: false)?.absoluteString ?? trimmed)
            } else {
                out.append(line)
            }
        }
        return out.joined(separator: "\n")
    }

    private func rewriteURIAttribute(_ line: String, baseURL: URL, session: ProxySession) -> String {
        guard let uri = line.attributeValue(named: "URI"),
              let upstream = URL(string: uri, relativeTo: baseURL)?.absoluteURL,
              let proxy = proxiedURL(upstream: upstream, sessionId: session.id, isPlaylist: false)
        else { return line }
        return line.replacingURI(with: proxy.absoluteString)
    }

    // MARK: - Sending

    /// Send one response, then close the connection only once the
    /// peer has closed it (or a watchdog fires). The old code
    /// cancelled in the `.contentProcessed` completion, which can
    /// reset the connection before the reader has finished the
    /// response — the reader then reports the resource unavailable.
    private func send(_ connection: NWConnection, status: Int, contentType: String,
                      body: Data, extraHeaders: [String: String] = [:]) {
        let reason: String
        switch status {
        case 200: reason = "OK"
        case 206: reason = "Partial Content"
        case 400: reason = "Bad Request"
        case 404: reason = "Not Found"
        case 405: reason = "Method Not Allowed"
        case 410: reason = "Gone"
        case 502: reason = "Bad Gateway"
        default: reason = "OK"
        }
        var head = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: \(contentType)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n"
        for (name, value) in extraHeaders {
            head += "\(name): \(value)\r\n"
        }
        head += "\r\n"
        var payload = Data(head.utf8)
        payload.append(body)
        // Every completion below runs on the connection's queue, so
        // this flag is only ever touched from one serial queue.
        var closed = false
        let close: () -> Void = {
            if !closed {
                closed = true
                connection.cancel()
            }
        }
        // Backstop: never leave a connection open if the peer
        // doesn't close it.
        queue.asyncAfter(deadline: .now() + 10) { close() }
        // `.contentProcessed` is the SendCompletion case that takes a
        // closure (`.idempotent` takes no associated values — it only
        // marks content as safely re-sendable). The closure only arms
        // the wait for the peer to close; it does not cancel.
        connection.send(content: payload, completion: .contentProcessed { _ in
            // Fully sent: wait for the peer to close, then cancel.
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, _, _ in
                close()
            }
        })
    }
}

// MARK: - Small string helpers

private extension String {
    /// Value of NAME="..." in an HLS tag line.
    func attributeValue(named name: String) -> String? {
        let needle = name + "=\""
        guard let start = range(of: needle) else { return nil }
        let rest = self[start.upperBound...]
        guard let end = rest.firstIndex(of: "\"") else { return nil }
        return String(rest[..<end])
    }

    /// BANDWIDTH=1234567 in an #EXT-X-STREAM-INF line.
    var bandwidthValue: String {
        guard let range = range(of: "BANDWIDTH=(\\d+)", options: .regularExpression) else { return "" }
        let found = String(self[range])
        return found.replacingOccurrences(of: "BANDWIDTH=", with: "")
    }

    /// Replace the URI="..." attribute with a new value.
    func replacingURI(with newURI: String) -> String {
        guard let range = range(of: "URI=\"[^\"]*\"", options: .regularExpression) else { return self }
        return replacingCharacters(in: range, with: "URI=\"\(newURI)\"")
    }

    /// Remove a ,?NAME="..." attribute from a tag line.
    func removingAttribute(named name: String) -> String {
        guard let range = range(of: ",?\(name)=\"[^\"]*\"", options: .regularExpression) else { return self }
        return replacingCharacters(in: range, with: "")
    }
}
