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
//
// Streamed relay (M11d, Eric's TV MP4 screenshots, Dec 10
// 2026 — The Pawnshop and Sita Sings the Blues, identical):
// AVPlayer probes `Range: bytes=0-1`, the proxy answered a
// correct 206 (video/mp4, Content-Range with the total,
// Content-Length 2 — verified against the real Archive
// file), and then the log went silent until AVPlayer timed
// out (-1001). The silence was the tell: the relay fetched
// the upstream body WHOLE with URLSession.data and only
// logged, and only sent, on completion — and AVPlayer's
// request after the probe is the file, or a range the size
// of one (88 MB for the Pawnshop at Archive's ~2.5 MB/s is
// half a minute before the first byte; a 1080p Sita is far
// worse). HLS never showed it because segments are small.
// The media relay now STREAMS: head first (status, type,
// Content-Range, declared length, Accept-Ranges), body in
// chunks as it arrives, each chunk awaited so a slow or
// gone player applies backpressure instead of the proxy
// buffering a film in memory, and a client disconnect
// cancels the upstream task. Playlists stay buffered —
// they are small and rewritten whole. This was never a TV
// bug: the proxy is shared, and iPhone MP4 had the same
// ceiling, just fewer whole-file timeouts to notice.

import Combine
import Foundation
import Network

/// A play attempt: the origins to try, in order.
/// What Content-Type a relayed segment is served as
/// (Dec 10, 2026, Eric's Riverman channel: playlist
/// 200, segments as .txt 200, "Player ready - playing",
/// and the QuickTime logo on screen - AVPlayer
/// presenting an item it believes has no video). The
/// relay passed the upstream type through verbatim, so
/// a panel disguising TS segments as .txt/text-plain
/// had its disguise relayed to the player. The web
/// proxy's segmentContentType is the known-good table
/// (key/m4s/mp4/aac/ts by extension, MP2T fallthrough)
/// with one hole this closes: it trusted any non-octet
/// upstream type, text/plain included. On the segment
/// route text is never the media - subtitles keep
/// their own type, everything else text-shaped is a
/// disguised TS segment.
nonisolated enum ProxySegmentContentType {
    static func served(pathExtension: String, upstream: String) -> String {
        switch pathExtension.lowercased() {
        case "key": return "application/octet-stream"
        case "m4s": return "video/iso.segment"
        case "mp4", "cmfa", "m4v", "mov": return "video/mp4"
        case "aac": return "audio/aac"
        case "mp3": return "audio/mpeg"
        case "vtt": return "text/vtt"
        case "ts", "txt", "m2ts", "mts": return "video/MP2T"
        case "mkv": return "video/x-matroska"
        case "webm": return "video/webm"
        case "m3u8": return "application/vnd.apple.mpegurl"
        default:
            let type = upstream.trimmingCharacters(in: .whitespaces)
            let lowered = type.lowercased()
            if type.isEmpty || lowered.hasPrefix("text/")
                || lowered == "application/octet-stream" {
                return "video/MP2T"
            }
            return type
        }
    }
}

struct ProxySession {
    let id: String
    let origins: [StreamOrigin]
    let createdAt: Date
}

enum LocalProxyError: LocalizedError {
    case notRunning
    case noSession
    /// `authSent` is whether any sign-in actually rode on
    /// the request — the Authorization header, or
    /// credentials carried in the address itself (Xtream
    /// query / path forms). It decides what a 401/403 is
    /// allowed to blame: a no-auth public stream refused
    /// with 403 must never be reported as a rejected
    /// username/password (Eric's sample screenshot,
    /// Dec 10, 2026 — stream.mcquack.net nginx 403 for
    /// every client, and the error told him to check a
    /// sign-in that does not exist).
    case upstream(host: String, status: Int, authSent: Bool)
    case notAPlaylist(host: String, contentType: String)
    case noVariant
    case tooDeep

    var errorDescription: String? {
        switch self {
        case .notRunning:
            return "The local proxy isn't running."
        case .noSession:
            return "That play session has ended — open the channel again."
        case .upstream(let host, let status, let authSent):
            if status == 403 {
                if authSent {
                    return "The stream host (\(host)) answered HTTP 403 — the sign-in was rejected, the account may be at its connection limit (panels often allow one or two streams at once, and a just-closed stream can count for a minute), or a redirect dropped the sign-in. If another channel was just playing, wait a moment and retry."
                }
                return "The stream host (\(host)) answered HTTP 403 — it refused this request. No sign-in was involved: public streams answer this way when they are region-locked, only serve certain players or networks, or are no longer public."
            }
            if status == 401 {
                if authSent {
                    return "The stream host (\(host)) answered HTTP 401 — it rejected the sign-in that was sent. Check the sign-in in Settings for that playlist."
                }
                return "The stream host (\(host)) answered HTTP 401 — it wants a sign-in this playlist doesn't carry, so this stream is not public as listed."
            }
            if status == 429 || status == 509 {
                return "The stream host (\(host)) answered HTTP \(status) — that is a panel saying too many streams at once for this account. Close other streams, wait a moment, and retry."
            }
            return "The stream host (\(host)) answered HTTP \(status)."
        case .notAPlaylist(let host, let contentType):
            return "The stream host (\(host)) answered with \(contentType.isEmpty ? "something that isn't a playlist" : contentType) instead of an HLS playlist — the channel is likely offline, geo-blocked, or its address has changed."
        case .noVariant:
            return "The master playlist has no playable variant."
        case .tooDeep:
            return "That playlist nests too many levels deep to proxy."
        }
    }

    /// The upstream error for one failed fetch, with the
    /// auth context read off the origin and the address
    /// actually asked for.
    static func upstreamFailure(url: URL, status: Int, origin: StreamOrigin) -> LocalProxyError {
        .upstream(host: url.host ?? url.absoluteString, status: status,
                  authSent: authWasSent(origin: origin, url: url))
    }

    /// Whether any sign-in rode on a fetch: the origin's
    /// Authorization header, or credentials in an address
    /// — URL userinfo, an Xtream username/password query,
    /// or the Xtream stream path form
    /// (`/live/<user>/<pass>/<id>.m3u8`, likewise
    /// movie/series, numeric id required so a public
    /// `/live/hls/stream/index.m3u8` is never mistaken
    /// for one). Both the fetched URL and the origin's
    /// own are read: a variant or segment address often
    /// carries no credentials even when the channel's
    /// address did.
    static func authWasSent(origin: StreamOrigin, url: URL) -> Bool {
        if !origin.authorization.isEmpty { return true }
        return [url, URL(string: origin.url)].compactMap { $0 }.contains {
            $0.user != nil || XtreamURL.hasQueryCredentials($0)
                || hasXtreamPathCredentials($0)
        }
    }

    private static func hasXtreamPathCredentials(_ url: URL) -> Bool {
        let parts = url.pathComponents.filter { $0 != "/" }
        guard parts.count == 4,
              ["live", "movie", "series"].contains(parts[0].lowercased())
        else { return false }
        let stem = (parts[3] as NSString).deletingPathExtension
        return !stem.isEmpty && stem.allSatisfy(\.isNumber)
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
    /// Session -> requested playlist URL -> the final media
    /// playlist URL the first fetch landed on (Dec 10, 2026,
    /// Eric's real Apple TV: Riverman HLS played, then
    /// CoreMedia -12312 ~30s in; every refresh re-asked the
    /// panel master and was redirected to a DIFFERENT
    /// rotating edge subdomain). The no-audio master path
    /// inlines the media playlist at the master's URL, so
    /// AVPlayer's live refresh re-runs the whole assignment:
    /// a new edge can serve a different sequence window,
    /// different segment identity, or a sequence that goes
    /// backwards - all things AVPlayer kills an item for,
    /// with every fetch a 200 in the log. Pinning the
    /// session to the first edge it landed on makes a
    /// refresh what HLS intends: the same media playlist,
    /// later. A pinned fetch that fails clears the pin and
    /// asks the panel again, once.
    private var pinnedMedia: [String: [String: URL]] = [:]
    /// Prefetched live segments per session + the one
    /// prefetch in flight per session (connection-limit
    /// discipline: panels allow 1-2 streams, so prefetch
    /// is ONE segment at a time, same session headers,
    /// newest only - never a parallel fan-out).
    private var segmentCaches: [String: SegmentCacheV2] = [:]
    /// Adaptive buffer target per session, seconds
    /// (AdaptiveBufferV2): prefetch depth follows it,
    /// bytes stay under the platform budget.
    private var bufferTargets: [String: Double] = [:]
    private var prefetchInFlight: Set<String> = []
    /// "session|url" the player is fetching right now,
    /// so prefetch never asks a panel for a segment
    /// already on its way (connection limits are 1-2
    /// streams; a duplicate is a second stream).
    private var relayInFlight: Set<String> = []
    /// Live segment bookkeeping (Dec 10, 2026 23:48 EST,
    /// Eric's ABC New York log: segment 6692 fetched AND
    /// prefetched, prefetch holding the newest while the
    /// player streamed 6689). The causes were in code:
    /// prefetch always took the LAST segment, a relayed
    /// segment was never remembered (so a same-sequence
    /// re-serve prefetched it again), and a player request
    /// for a segment already being prefetched went upstream
    /// beside it - a second stream on a 1-2 connection
    /// panel. Now: the playlist as last served, the last
    /// segment the player asked for, everything already
    /// served, and prefetch is the NEXT needed segment,
    /// only while no relay is in flight for the session.
    private var mediaSegments: [String: [URL]] = [:]
    private var lastRequestedSegment: [String: String] = [:]
    private var servedSegments: [String: Set<String>] = [:]
    private var prefetchURL: [String: String] = [:]
    private var liveDurations: [String: [Double]] = [:]
    private var codecLogged: Set<String> = []
    /// How long an ended session still answers requests.
    static let sessionGraceSeconds: TimeInterval = 15
    private var startContinuations: [CheckedContinuation<URL?, Never>] = []
    /// Connection accounting (Dec 11, 2026, Bear in the
    /// Big Blue House: VLC errored the same second, proxy
    /// log held only "session created", again). "No
    /// request line" could not separate "the player never
    /// connected", "it connected and said nothing
    /// parseable" and "the listener was dead and refused
    /// it" -- so accepts are counted, each session
    /// remembers the count at its creation, and requests
    /// are counted per session. The failure record states
    /// all three numbers.
    private var acceptedConnections = 0
    private var sessionAcceptedBaseline: [String: Int] = [:]
    private var sessionRequestCounts: [String: Int] = [:]
    /// Last good rewritten playlist per session+address,
    /// in memory only: a panel hiccup on a poll serves
    /// this (stale but valid -- AVPlayer polling it is
    /// benign) instead of an error the player may die on.
    private var lastGoodPlaylists: [String: (text: String, at: Date)] = [:]
    /// Eric's skip design (Dec 11, 2026 01:34 EST: "if a
    /// segment fails can just skip it, if we have the next
    /// segment?"). Per-session timeline state, never
    /// per-request edits: segments the ring proved dead
    /// (after a retry), and the panel sequence numbers
    /// already omitted, so every refresh tells the same
    /// story as the window slides.
    private var deadSegmentURLs: [String: Set<String>] = [:]
    private var omittedSequences: [String: Set<Int>] = [:]
    /// Player priority + the numbers (Dec 11, 2026 01:46 EST,
    /// ABC still freezing with "Reconnecting" showing; build
    /// configuration unconfirmed, so nothing here is explained
    /// by Debug). The serial rule only ran one way: prefetch
    /// refused to start beside a relay, but a relay happily
    /// started beside a prefetch of a DIFFERENT segment - two
    /// multi-megabyte downloads splitting one VPN pipe, and a
    /// second stream on a 1-2 connection panel, exactly while
    /// the player was starving. A prefetch is now a cancellable
    /// task the player's own segment preempts. The rest is
    /// measurement: fetch time against segment duration,
    /// throughput against the variant, ring hits, redirects -
    /// so the next log says whether the pipe or the app is the
    /// ceiling instead of leaving it to theory.
    private var prefetchTasks: [String: Task<Void, Never>] = [:]
    private var segmentDurationByURL: [String: [String: Double]] = [:]
    private var streamNumbers: [String: ProxyStreamNumbersV2] = [:]
    private var lastUpstreamByteAt: [String: Date] = [:]
    private var variantCeilings: [String: Int] = [:]
    private var startTagsServed: Set<String> = []
    /// One ended session's ring, kept briefly for the recovery
    /// session that replaces it (same first origin only, in
    /// memory only): reconnecting used to throw away every
    /// buffered segment and start from zero, which is half of
    /// why recovery looped. Full-URL cache keys mean a changed
    /// edge simply never hits; nothing wrong can be served.
    private var ringStash: (originURL: String, cache: SegmentCacheV2?,
                            numbers: ProxyStreamNumbersV2,
                            ceiling: Int?, at: Date)?

    private init() {}

    // MARK: - Lifecycle

    /// Start the listener (idempotent) and return its base URL.
    /// The URL is only returned after a real request to /health
    /// succeeds through the listener — a listener that reports
    /// ready but accepts nothing must never be handed to AVPlayer.
    /// A failed start does not latch: the next call tries again.
    func start() async -> URL? {
        if let base = baseURL {
            // Prove the OLD listener still accepts, every
            // time (Dec 11, 2026, Babes 00:13 and Bear
            // 01:07, both iOS: VLC opening/buffering/error
            // in one second, zero proxy requests, while an
            // HLS channel through the same proxy had played
            // earlier). The health check ran only at first
            // start; after that a remembered port was handed
            // out forever, and the state handler ignored
            // .cancelled -- so a listener iOS tore down
            // while the app was backgrounded (or one that
            // died any other way) left baseURL pointing at a
            // port nothing listens on. libvlc connecting
            // there is refused at once: instant error, and
            // no request can ever be logged, which is the
            // exact signature. A live loopback health check
            // is milliseconds; a dead one is refused just as
            // fast. Sessions survive the restart (they are
            // this object's dictionaries, not the listener's),
            // only the port moves, and every play asks for
            // its URL after this returns.
            if await checkHealth() { return base }
            let deadPort = port
            ProxyLog.shared.append(
                method: "PROXY", host: "local proxy", path: "/health",
                status: nil, bytes: 0,
                note: "the remembered proxy listener (port \(deadPort ?? 0)) did not answer its health check - it was dead, so it is being restarted before this play is handed a URL")
            queue.sync {
                // Only the listener that failed: a concurrent
                // start may already have replaced it.
                if self.port == deadPort {
                    self.listener?.cancel()
                    self.listener = nil
                    self.port = nil
                }
            }
            if let replaced = baseURL, await checkHealth() { return replaced }
        }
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
                            case .cancelled:
                                // A cancelled listener must not
                                // leave a remembered port behind
                                // (the Dec 11 dead-listener bug).
                                // Only if it is still THE listener:
                                // a restart may have replaced it.
                                if self.listener === listener {
                                    self.listener = nil
                                    self.port = nil
                                }
                            default:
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
        let adopted: Int = queue.sync {
            sessions[id] = ProxySession(id: id, origins: origins, createdAt: Date())
            BulkWorkPauseV2.notePlaybackSessions(sessions.count)
            sessionAcceptedBaseline[id] = acceptedConnections
            sessionRequestCounts[id] = 0
            guard let stash = ringStash,
                  Date().timeIntervalSince(stash.at) < 180,
                  stash.originURL == origins.first?.url else { return 0 }
            ringStash = nil
            if let cache = stash.cache { segmentCaches[id] = cache }
            var numbers = stash.numbers
            numbers.recoveries += 1
            streamNumbers[id] = numbers
            if let ceiling = stash.ceiling { variantCeilings[id] = ceiling }
            return stash.cache?.count ?? 0
        }
        if adopted > 0 {
            ProxyLog.shared.append(method: "PROXY", host: "local proxy", path: "",
                                   status: nil, bytes: 0,
                                   note: "reconnect kept \(adopted) buffered segment\(adopted == 1 ? "" : "s") from the session it replaced - recovery does not start from zero when the edge still matches",
                                   sessionTag: String(id.prefix(8)))
        }
        ProxyLog.shared.append(method: "SESSION", host: "local proxy",
                               path: "/play/\(String(id.prefix(8)))", status: nil, bytes: 0,
                               note: "session created — \(origins.count) origin\(origins.count == 1 ? "" : "s"), first host \(origins.first?.host ?? "(none)")",
                               sessionTag: String(id.prefix(8)))
        return id
    }

    /// The player names its buffer target; prefetch
    /// depth follows within the byte budget.
    func setBufferTarget(seconds: Double, sessionId: String) {
        queue.sync { bufferTargets[sessionId] = seconds }
    }

    /// The live window as last served, so a buffer step can
    /// clamp to what the panel actually publishes.
    func liveSegmentDurations(sessionId: String) -> [Double] {
        queue.sync { liveDurations[sessionId] ?? [] }
    }

    /// Memory pressure: drop prefetched segments only.
    /// Sessions, pins and playback are untouched; the
    /// next segment simply goes upstream.
    func shedPrefetchCaches() {
        queue.sync { segmentCaches = [:] }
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
            BulkWorkPauseV2.notePlaybackSessions(self.sessions.count)
            self.prefetchTasks[id]?.cancel()
            self.prefetchTasks[id] = nil
            self.prefetchInFlight.remove(id)
            self.prefetchURL[id] = nil
            if let session = self.retiredSessions[id]?.session,
               let first = session.origins.first,
               let numbers = self.streamNumbers[id],
               numbers.fetches > 0 {
                self.ringStash = (first.url, self.segmentCaches[id], numbers,
                                  numbers.stepDownCeiling ?? self.variantCeilings[id],
                                  Date())
            }
            self.streamNumbers[id] = nil
            self.segmentDurationByURL[id] = nil
            self.lastUpstreamByteAt[id] = nil
            self.variantCeilings[id] = nil
            self.deadSegmentURLs[id] = nil
            self.omittedSequences[id] = nil
            self.startTagsServed = self.startTagsServed.filter { !$0.hasPrefix(id + "|") }
            self.bufferTargets[id] = nil
            self.segmentCaches[id] = nil
            self.mediaSegments[id] = nil
            self.lastRequestedSegment[id] = nil
            self.servedSegments[id] = nil
            self.liveDurations[id] = nil
            self.codecLogged.remove(id)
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

    /// What actually reached the proxy for one session,
    /// for the failure record: connections accepted since
    /// the session was created (any client -- on loopback,
    /// the player) and requests parsed for this session.
    func connectionReport(sessionId: String) -> String {
        queue.sync {
            ProxyConnectionReportV2.sentence(
                acceptedSinceSession: acceptedConnections
                    - (sessionAcceptedBaseline[sessionId] ?? acceptedConnections),
                sessionRequests: sessionRequestCounts[sessionId] ?? 0,
                listenerPort: port)
        }
    }

    /// The one summary line a stall or recovery record
    /// carries (ProxyStreamNumbersV2), nil before any
    /// segment has actually been fetched.
    func streamNumbersLine(sessionId: String) -> String? {
        queue.sync {
            guard var numbers = streamNumbers[sessionId],
                  numbers.fetches > 0 else { return nil }
            numbers.heldSeconds = heldSecondsLocked(sessionId: sessionId)
            numbers.maxHeldSeconds = max(numbers.maxHeldSeconds, numbers.heldSeconds)
            streamNumbers[sessionId] = numbers
            return numbers.summary
        }
    }

    /// Seconds since upstream bytes last arrived for this
    /// session - recovery's "is the pipe still delivering"
    /// witness. Nil when nothing has arrived yet.
    func secondsSinceUpstreamByte(sessionId: String) -> Double? {
        queue.sync { lastUpstreamByteAt[sessionId].map { Date().timeIntervalSince($0) } }
    }

    /// Queue-only: seconds of not-yet-requested live
    /// segments actually in the ring right now.
    private func heldSecondsLocked(sessionId: String) -> Double {
        let segments = mediaSegments[sessionId] ?? []
        guard let cache = segmentCaches[sessionId] else { return 0 }
        let durations = segmentDurationByURL[sessionId] ?? [:]
        let served = servedSegments[sessionId] ?? []
        return segments
            .filter { cache.data(for: $0) != nil && !served.contains($0.absoluteString) }
            .reduce(0) { $0 + (durations[$1.absoluteString] ?? 0) }
    }

    private func noteSegmentFetch(sessionId: String, url: URL, bytes: Int,
                                  seconds: Double, redirected: Bool,
                                  headSeconds: Double? = nil) {
        let line: String? = queue.sync {
            var numbers = streamNumbers[sessionId] ?? ProxyStreamNumbersV2()
            numbers.noteFetch(
                bytes: bytes, seconds: seconds,
                duration: segmentDurationByURL[sessionId]?[url.absoluteString],
                redirected: redirected, headSeconds: headSeconds)
            numbers.heldSeconds = heldSecondsLocked(sessionId: sessionId)
            numbers.maxHeldSeconds = max(numbers.maxHeldSeconds, numbers.heldSeconds)
            streamNumbers[sessionId] = numbers
            lastUpstreamByteAt[sessionId] = Date()
            // Every fourth segment, one line: a record copied
            // mid-freeze carries recent numbers without the
            // log becoming nothing else.
            return numbers.fetches % 4 == 0 ? numbers.summary : nil
        }
        if let line {
            ProxyLog.shared.append(method: "PROXY", host: "local proxy", path: "",
                                   status: nil, bytes: 0, note: line,
                                   sessionTag: String(sessionId.prefix(8)))
        }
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

    /// A proxy path safe to log: query dropped whole,
    /// session ids to the prefix the diagnostics already
    /// use.
    nonisolated static func redactedProxyPath(_ raw: String) -> String {
        let path = raw.split(separator: "?", maxSplits: 1).first.map(String.init) ?? raw
        let parts = path.split(separator: "/").map(String.init)
        guard parts.count >= 2, parts[0] == "play" || parts[0] == "seg"
        else { return String(path.prefix(60)) }
        return "/\(parts[0])/\(String(parts[1].prefix(8)))"
    }

    // MARK: - HTTP serving

    private func handle(_ connection: NWConnection) {
        // handle runs on the proxy queue (the listener's).
        acceptedConnections += 1
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                self.receiveRequest(on: connection, accumulated: Data())
            case .failed(let error):
                ProxyLog.shared.append(
                    method: "PROXY", host: "local proxy", path: "",
                    status: nil, bytes: 0,
                    note: "an accepted player connection failed before a request was read: \(error.localizedDescription)")
            default:
                break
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
                // Logged (Dec 11): a connection that closes,
                // errors or overflows before a full request
                // head used to leave no line at all.
                ProxyLog.shared.append(
                    method: "PROXY", host: "local proxy", path: "",
                    status: 400, bytes: buffer.count,
                    note: "a player connection ended before a complete request (\(buffer.count) bytes\(error.map { ", error: \($0.localizedDescription)" } ?? ""))")
                self.send(connection, status: 400, contentType: "text/plain", body: Data("Bad request".utf8))
                return
            }
            self.receiveRequest(on: connection, accumulated: buffer)
        }
    }

    private func respond(to head: Data, on connection: NWConnection) async {
        guard let headText = String(data: head, encoding: .utf8) else {
            ProxyLog.shared.append(method: "PROXY", host: "local proxy", path: "",
                                   status: 400, bytes: head.count,
                                   note: "a player request head was not UTF-8")
            send(connection, status: 400, contentType: "text/plain", body: Data("Bad request".utf8))
            return
        }
        let lines = headText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            send(connection, status: 400, contentType: "text/plain", body: Data("Bad request".utf8))
            return
        }
        let parts = requestLine.split(separator: " ")
        // Every early exit logs now (Eric, Dec 11, 2026
        // 00:13 EST: a VLC live channel errored in the
        // same second and the proxy log held only
        // "session created"). Silence was NOT proof no
        // request arrived - a non-GET method, an odd path
        // or a bad upstream all answered and left no line,
        // so the one fact that would settle it was the one
        // fact thrown away. Method and path shape only:
        // session ids to their prefix, query never (a
        // proxied address rides in it, credentials and all).
        guard parts.count >= 2, parts[0] == "GET" || parts[0] == "HEAD" else {
            ProxyLog.shared.append(
                method: parts.first.map(String.init) ?? "?",
                host: "local proxy",
                path: Self.redactedProxyPath(parts.count >= 2 ? String(parts[1]) : ""),
                status: 405, bytes: 0,
                note: "player sent a method the proxy does not serve")
            send(connection, status: 405, contentType: "text/plain", body: Data("Only GET is supported".utf8))
            return
        }
        // HEAD is served as GET: libvlc may probe before it
        // plays, this is a loopback player proxy, and a 405
        // to a probe reads to the player as a dead stream.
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
            ProxyLog.shared.append(method: String(parts[0]), host: "local proxy",
                                   path: Self.redactedProxyPath(rawPath),
                                   status: 400, bytes: 0,
                                   note: "the player's request target was not a URL the proxy can parse")
            send(connection, status: 400, contentType: "text/plain", body: Data("Bad request".utf8))
            return
        }
        let pathParts = components.path.split(separator: "/").map(String.init)

        if pathParts == ["health"] {
            send(connection, status: 200, contentType: "text/plain", body: Data("ok".utf8))
            return
        }
        guard pathParts.count == 2, pathParts[0] == "play" || pathParts[0] == "seg" else {
            ProxyLog.shared.append(
                method: String(parts[0]), host: "local proxy",
                path: Self.redactedProxyPath(rawPath), status: 404, bytes: 0,
                note: "player asked for a path the proxy does not have")
            send(connection, status: 404, contentType: "text/plain", body: Data("Not found".utf8))
            return
        }
        let kind = pathParts[0]
        let sessionId = pathParts[1]
        queue.sync { sessionRequestCounts[sessionId, default: 0] += 1 }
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
            ProxyLog.shared.append(
                method: String(parts[0]), host: "local proxy",
                path: Self.redactedProxyPath(rawPath), status: 400, bytes: 0,
                note: "the session's stream address is not a URL the proxy can fetch")
            send(connection, status: 400, contentType: "text/plain", body: Data("Bad upstream URL".utf8))
            return
        }
        if kind == "play" {
            // The player's own arrival, before any upstream
            // work: "session created" alone now really does
            // mean the player never asked.
            ProxyLog.shared.append(
                method: String(parts[0]), host: "local proxy",
                path: "/play/\(String(sessionId.prefix(8)))",
                status: nil, bytes: 0,
                note: "player requested the stream\(headers["range"].map { " (Range: \($0))" } ?? "")\(headers["user-agent"].map { " — \($0.prefix(40))" } ?? "")",
                sessionTag: String(sessionId.prefix(8)))
        }

        await ProxyLogContextV2.$sessionTag.withValue(
            String(session.id.prefix(8))) {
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
                               range: headers["range"], on: connection,
                               sessionId: session.id)
        }
        }
    }

    // MARK: - Upstream fetching

    /// Fetch one upstream URL with an origin's headers. Redirects are
    /// followed by URLSession. Returns status, content type,
    /// upstream Content-Range (for 206 answers) and body.
    ///
    /// 414 retry (Pluto via jmp2.uk, Dec 6 2026): Pluto's stitcher
    /// variant/audio URLs carry a ~2,415-character query string and
    /// the edge answers 414 URI Too Long for them — the variant and
    /// the audio rendition both 414, so the proxy 502s and AVPlayer
    /// reports -1008 → -16848. The session identity lives in the
    /// path; the query is stitcher/ad parameters. So on a 414 with a
    /// query string present, the fetch is retried once with the query
    /// stripped. That retry can only help — the original already
    /// failed — and when it also fails, the original 414 is what is
    /// reported, so a signed URL that truly needs its query is never
    /// misreported as something else.
    private func fetchUpstream(_ url: URL, origin: StreamOrigin, range: String?) async throws -> (Int, String, String?, Data, URL) {
        let result = try await fetchOnce(url, origin: origin, range: range)
        guard result.0 == 414, let query = url.query, !query.isEmpty else {
            return result
        }
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.query = nil
        components?.queryItems = nil
        guard let stripped = components?.url else { return result }
        let (host, path) = ProxyLogEntry.hostAndPath(of: url)
        ProxyLog.shared.append(method: "GET", host: host, path: path, status: nil, bytes: 0,
                               note: "origin answered 414 URI Too Long — retrying without query parameters")
        return try await fetchOnce(stripped, origin: origin, range: range)
    }

    /// One upstream fetch, with the origin's headers, logged
    /// (host + path only). Split out of fetchUpstream so the 414
    /// retry above reuses it exactly.
    private func fetchOnce(_ url: URL, origin: StreamOrigin, range: String?) async throws -> (Int, String, String?, Data, URL) {
        let (request, browserHeadersNote) = upstreamRequest(url, origin: origin, range: range)
        let (data, response): (Data, URLResponse)
        do {
            // AuthenticatedFetch, not URLSession.shared: its
            // delegate re-adds the Authorization header on a
            // same-host redirect, which URLSession.shared strips
            // (see AuthenticatedFetch.swift) — a stripped header
            // is exactly how a correct password comes back 403.
            (data, response) = try await AuthenticatedFetch.data(for: request)
        } catch {
            ProxyLog.shared.appendUpstream(url: url, status: nil, bytes: 0,
                                           note: "could not be reached: \(error.localizedDescription)")
            throw error
        }
        guard let http = response as? HTTPURLResponse else {
            throw LocalProxyError.upstreamFailure(url: url, status: 0, origin: origin)
        }
        logUpstream(url: url, request: request, response: response, http: http,
                    origin: origin, range: range, bytes: data.count,
                    browserHeadersNote: browserHeadersNote, streaming: false)
        // The FINAL url rides back too: a redirected
        // playlist's relative variant/segment lines
        // resolve against where it actually came from,
        // not the address that was asked for (i.mjh.nz →
        // dai.google.com session paths, Dec 10 2026 —
        // resolving against the original 404s every
        // relative line).
        return (http.statusCode, http.value(forHTTPHeaderField: "Content-Type") ?? "",
                http.value(forHTTPHeaderField: "Content-Range"), data,
                response.url ?? url)
    }

    /// One upstream request with the origin's headers —
    /// the buffered playlist fetch and the streamed media
    /// relay build the SAME request, so auth, overrides
    /// and the YouTube set can never drift between them.
    private func upstreamRequest(
        _ url: URL, origin: StreamOrigin, range: String?
    ) -> (URLRequest, String) {
        var request = URLRequest(url: url, timeoutInterval: 30)
        // Live playlists must never come from a cache, and a
        // segment is asked for once: the default protocol
        // policy could serve a stale playlist window under a
        // live item (Dec 10, 2026 -12312 audit).
        request.cachePolicy = .reloadIgnoringLocalCacheData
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
        return (request, browserHeadersNote)
    }

    /// The upstream log line, shared by the buffered and
    /// streamed paths. The streamed path logs when the
    /// HEAD lands, with the declared length — a relay
    /// that only logs on completion is invisible for
    /// exactly the minutes it is failing (the MP4
    /// timeout's log showed the 2-byte probe and then
    /// silence, because the whole-file request behind it
    /// had not finished buffering).
    private func logUpstream(
        url: URL, request: URLRequest, response: URLResponse,
        http: HTTPURLResponse, origin: StreamOrigin, range: String?,
        bytes: Int, browserHeadersNote: String, streaming: Bool
    ) {
        // Diagnostic log: host + path only, never the full URL or query,
        // and never the header value — only whether auth was sent, and
        // whether the request was redirected to a different host (in
        // which case auth was deliberately not forwarded, so a 403
        // from that host is not a wrong password).
        let rangeNote = range == nil ? "" : "Range: \(range!)"
        let authNote = origin.authorization.isEmpty ? "auth: none" : "auth: sent"
        let redirectNote: String
        if let finalHost = AuthenticatedFetch.redirectedCrossHost(request: request, response: response) {
            redirectNote = "redirected to \(finalHost) — auth not forwarded to a different host"
        } else {
            redirectNote = ""
        }
        // Which origin headers rode along — names only,
        // never values — so a per-playlist override (or a
        // playlist-supplied pair) is confirmable in the
        // proxy log on device.
        let headerNames = [
            origin.referer.isEmpty ? nil : "Referer",
            origin.userAgent.isEmpty ? nil : "User-Agent",
        ].compactMap { $0 }
        let headersNote = headerNames.isEmpty
            ? "" : "headers: \(headerNames.joined(separator: "+"))"
        let note = [browserHeadersNote, headersNote, rangeNote,
                    streaming ? "streaming to player" : "",
                    authNote, redirectNote]
            .filter { !$0.isEmpty }.joined(separator: "; ")
        ProxyLog.shared.appendUpstream(url: url, status: http.statusCode, bytes: bytes,
                                       note: note)
    }

    /// The served playlist's sequence window, for the log:
    /// the next -12312 photo should show whether the
    /// sequence regressed, not leave it to theory.
    nonisolated static func mediaSequenceNote(_ text: String) -> String {
        var sequence: Int?
        var segments = 0
        for line in text.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") {
                sequence = Int(trimmed.dropFirst("#EXT-X-MEDIA-SEQUENCE:".count))
            } else if !trimmed.isEmpty, !trimmed.hasPrefix("#") {
                segments += 1
            }
        }
        guard let sequence else { return "master or unsequenced" }
        return "sequence \(sequence), \(segments) segments, " + LiveWindowV2.note(durations: LiveWindowV2.durations(playlist: text))
    }

    private func pinnedURL(sessionId: String, requested: URL) -> URL? {
        queue.sync { pinnedMedia[sessionId]?[requested.absoluteString] }
    }

    private func pin(_ media: URL, sessionId: String, requested: URL) {
        queue.sync { pinnedMedia[sessionId, default: [:]][requested.absoluteString] = media }
    }

    private func clearPin(sessionId: String, requested: URL) {
        queue.sync { pinnedMedia[sessionId]?[requested.absoluteString] = nil }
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
            let pinned = pinnedURL(sessionId: session.id, requested: url)
            var fetched = try await fetchUpstream(
                pinned ?? url, origin: origin, range: nil)
            if pinned != nil, !(200..<300).contains(fetched.0) {
                // The pinned edge is gone: clear it and let
                // the panel assign a new one, once.
                clearPin(sessionId: session.id, requested: url)
                fetched = try await fetchUpstream(url, origin: origin, range: nil)
            }
            if fetched.0 >= 500 {
                // One retry (Dec 10): panels redirect to
                // rotating hosts and a 5xx is often that
                // host, not the channel. Never on 403 -
                // that can be a connection limit, and
                // hammering it helps nobody.
                try? await Task.sleep(for: .milliseconds(600))
                if let again = try? await fetchUpstream(url, origin: origin, range: nil) {
                    fetched = again
                }
            }
            let (status, contentType, _, data, finalURL) = fetched
            guard (200..<300).contains(status) else {
                throw LocalProxyError.upstreamFailure(url: url, status: status, origin: origin)
            }
            let text = String(decoding: data, as: UTF8.self)
                .replacingOccurrences(of: "\u{FEFF}", with: "")
            if text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("#EXTM3U") {
                if !text.contains("#EXT-X-STREAM-INF") {
                    // A media playlist reached by redirect:
                    // pin where it landed, same reason.
                    pin(finalURL, sessionId: session.id, requested: url)
                }
                let rewritten = try await rewritePlaylist(text, baseURL: finalURL, session: session,
                                                          origin: origin, depth: 0, pinFor: url)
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
                                       note: "playlist served — CODECS=\(codecs.isEmpty ? "(none declared)" : codecs), audio rendition: \(hasAudio ? "yes" : "no"), \(Self.mediaSequenceNote(rewritten))")
                queue.sync {
                    lastGoodPlaylists[session.id + "|" + url.absoluteString] = (rewritten, Date())
                }
                send(connection, status: 200, contentType: "application/vnd.apple.mpegurl",
                     body: Data(rewritten.utf8),
                     extraHeaders: ["Cache-Control": "no-store"])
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
        } catch {
            // Absorption first (Dec 11, 2026): a hiccup on
            // a playlist poll serves the last good playlist
            // for up to 90s -- segments already published
            // keep playing from buffer/cache, and the next
            // poll usually heals. Nothing is invented.
            if let good = queue.sync(execute: { lastGoodPlaylists[session.id + "|" + url.absoluteString] }),
               Date().timeIntervalSince(good.at) < 90 {
                let (host, path) = ProxyLogEntry.hostAndPath(of: url)
                ProxyLog.shared.append(method: "GET", host: host, path: path, status: 200,
                                       bytes: good.text.utf8.count,
                                       note: "panel hiccup absorbed - last good playlist served (\(Int(Date().timeIntervalSince(good.at)))s old), player never saw the error")
                send(connection, status: 200, contentType: "application/vnd.apple.mpegurl",
                     body: Data(good.text.utf8), extraHeaders: ["Cache-Control": "no-store"])
                return
            }
            if let error = error as? LocalProxyError {
            // Log the 502 decision, not just the upstream fetch:
            // notAPlaylist / noVariant / tooDeep produce a 502 with
            // no other distinguishing log line, so without this the
            // log shows a 200 upstream fetch and then silence while
            // the player reports -1008 → -16848.
            let (host, path) = ProxyLogEntry.hostAndPath(of: url)
            ProxyLog.shared.append(method: "GET", host: host, path: path, status: 502,
                                   bytes: 0, note: "502 serving playlist — \(error.localizedDescription)")
            send(connection, status: 502, contentType: "text/plain",
                 body: Data((error.localizedDescription).utf8))
            } else {
            let (host, path) = ProxyLogEntry.hostAndPath(of: url)
            ProxyLog.shared.append(method: "GET", host: host, path: path, status: 502,
                                   bytes: 0, note: "502 serving playlist — host could not be reached: \(error.localizedDescription)")
            send(connection, status: 502, contentType: "text/plain",
                 body: Data("The stream host (\(url.host ?? url.absoluteString)) could not be reached: \(error.localizedDescription)".utf8))
            }
        }
    }

    // MARK: - Segment / key / init relay

    /// The media relay, STREAMED (see the file header):
    /// the head goes out when the host answers, the body
    /// in chunks as it arrives. Segments take this path
    /// too — a segment is just a small stream, and one
    /// relay is one set of header rules. The 414 retry
    /// is decided on the head, before anything is sent,
    /// exactly as the buffered fetch decided it.
    private func respondRelay(_ url: URL, origin: StreamOrigin,
                              range: String?, on connection: NWConnection,
                              sessionId: String? = nil) async {
        // Warm segment: prefetched when its playlist was
        // served. Full-URL key (host included), so a
        // recycled name on another edge can never poison
        // it; range requests always go upstream.
        var isLiveSegment = false
        if range == nil, let sessionId {
            isLiveSegment = queue.sync {
                guard (mediaSegments[sessionId] ?? [])
                    .contains(where: { $0.absoluteString == url.absoluteString })
                else { return false }
                lastRequestedSegment[sessionId] = url.absoluteString
                servedSegments[sessionId, default: []].insert(url.absoluteString)
                return true
            }
            if isLiveSegment {
                // The player's segment outranks the ring
                // (Dec 11, 2026 01:46 EST): a prefetch of a
                // DIFFERENT segment is cancelled outright, so
                // the segment on screen gets the whole pipe
                // and the panel's one connection. A prefetch
                // of THIS segment is waited for - and never
                // duplicated after an arbitrary 10s, which is
                // what the old wait did to exactly the slow
                // segments that could least afford it. The
                // ceiling only guards a wedged task, and it
                // cancels before relaying, never beside.
                queue.sync {
                    if let flying = prefetchURL[sessionId],
                       flying != url.absoluteString {
                        prefetchTasks[sessionId]?.cancel()
                        prefetchTasks[sessionId] = nil
                        prefetchInFlight.remove(sessionId)
                        prefetchURL[sessionId] = nil
                        streamNumbers[sessionId, default: ProxyStreamNumbersV2()]
                            .cancelledPrefetches += 1
                    }
                }
                var waited = 0
                while queue.sync(execute: { prefetchURL[sessionId] == url.absoluteString }),
                      waited < 1_200 {
                    try? await Task.sleep(nanoseconds: 50_000_000)
                    waited += 1
                }
                if waited >= 1_200 {
                    queue.sync {
                        prefetchTasks[sessionId]?.cancel()
                        prefetchTasks[sessionId] = nil
                        prefetchInFlight.remove(sessionId)
                        prefetchURL[sessionId] = nil
                    }
                }
            }
        }
        if range == nil, let sessionId,
           let cached = queue.sync(execute: { segmentCaches[sessionId]?.data(for: url) }) {
            if isLiveSegment {
                queue.sync { streamNumbers[sessionId, default: ProxyStreamNumbersV2()].ringHits += 1 }
            }
            let (host, path) = ProxyLogEntry.hostAndPath(of: url)
            ProxyLog.shared.append(method: "GET", host: host, path: path, status: 200,
                                   bytes: cached.count, note: "segment from prefetch cache")
            send(connection, status: 200,
                 contentType: ProxySegmentContentType.served(
                    pathExtension: url.pathExtension, upstream: ""),
                 body: cached)
            if let session = queue.sync(execute: { sessions[sessionId] }) {
                prefetchNextNeeded(session: session, origin: origin)
            }
            return
        }
        if isLiveSegment, let sessionId {
            queue.sync { streamNumbers[sessionId, default: ProxyStreamNumbersV2()].ringMisses += 1 }
        }
        let fetchStartedAt = Date()
        let relayKey = sessionId.map { $0 + "|" + url.absoluteString }
        if let relayKey { queue.sync { _ = relayInFlight.insert(relayKey) } }
        defer {
            if let relayKey { queue.sync { _ = relayInFlight.remove(relayKey) } }
            // The player's segment landed; now, and only
            // now, the next one it will need - serial, so
            // prefetch never competes with the segment on
            // screen for bandwidth or a connection slot.
            if range == nil, let sessionId,
               let session = queue.sync(execute: { sessions[sessionId] }) {
                prefetchNextNeeded(session: session, origin: origin)
            }
        }
        do {
            var opened = try await openUpstreamStream(url, origin: origin, range: range)
            if opened.http.statusCode == 414,
               let query = url.query, !query.isEmpty {
                opened.stream.cancel()
                var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
                components?.query = nil
                components?.queryItems = nil
                if let stripped = components?.url {
                    let (host, path) = ProxyLogEntry.hostAndPath(of: url)
                    ProxyLog.shared.append(method: "GET", host: host, path: path, status: nil, bytes: 0,
                                           note: "origin answered 414 URI Too Long — retrying without query parameters")
                    opened = try await openUpstreamStream(stripped, origin: origin, range: range)
                }
            }
            if opened.http.statusCode >= 500 {
                // One short retry on a transient 5xx before
                // the player sees an error. Never on 403/
                // 429/509 - that is a connection limit or a
                // refusal, and retrying storms it.
                opened.stream.cancel()
                let (host, path) = ProxyLogEntry.hostAndPath(of: url)
                ProxyLog.shared.append(method: "GET", host: host, path: path, status: nil,
                                       bytes: 0, note: "segment 5xx — one retry")
                try? await Task.sleep(for: .milliseconds(400))
                opened = try await openUpstreamStream(url, origin: origin, range: range)
            }
            let http = opened.http
            // Time to the response head: redirect hops, DNS,
            // TLS and panel think-time, separable from how
            // fast the body then moved. This is the number
            // that tells "we fetch badly" from "the pipe is
            // small" (Dec 11, 2026, Release on the A8).
            let headSeconds = Date().timeIntervalSince(fetchStartedAt)
            guard (200..<300).contains(http.statusCode) else {
                opened.stream.cancel()
                throw LocalProxyError.upstreamFailure(url: url, status: http.statusCode, origin: origin)
            }
            var extra: [String: String] = ["Accept-Ranges": "bytes"]
            if let contentRange = http.value(forHTTPHeaderField: "Content-Range") {
                extra["Content-Range"] = contentRange
            }
            // Validators ride through when the host sent
            // them: a player resuming a range may present
            // them back, and inventing none is the rule.
            for field in ["ETag", "Last-Modified"] {
                if let value = http.value(forHTTPHeaderField: field) {
                    extra[field] = value
                }
            }
            // Never the upstream disguise (see
            // ProxySegmentContentType): a .txt TS segment
            // is served as TS.
            let contentType = ProxySegmentContentType.served(
                pathExtension: url.pathExtension,
                upstream: http.value(forHTTPHeaderField: "Content-Type") ?? "")
            // A declared length is only the body's length
            // when URLSession is not transparently
            // decompressing it; an encoded body goes out
            // close-delimited rather than with a wrong
            // number (media hosts do not gzip films, but a
            // wrong Content-Length is a hang, not a guess
            // worth making).
            let encoding = http.value(forHTTPHeaderField: "Content-Encoding")?
                .lowercased()
            let declared = (encoding == nil || encoding == "identity")
                ? http.expectedContentLength : -1
            let head = ProxyHTTPResponse.head(
                status: http.statusCode,
                contentType: contentType,
                contentLength: declared >= 0 ? declared : nil,
                extraHeaders: extra)
            guard await sendBytes(Data(head.utf8), on: connection) else {
                opened.stream.cancel()
                connection.cancel()
                return
            }
            // Body chunks with backpressure: each chunk is
            // awaited into the socket before more is pulled,
            // so memory is O(chunk) whatever the file, and a
            // player that went away (seek, stop, a superseded
            // attempt) stops the upstream download with it.
            var clientGone = false
            var relayedBytes = 0
            var sniffBytes = Data()
            do {
                for try await chunk in opened.stream.chunks {
                    relayedBytes += chunk.count
                    if let sessionId {
                        queue.sync { lastUpstreamByteAt[sessionId] = Date() }
                    }
                    // Codec from the segment the player
                    // actually asked for, not only a prefetch
                    // that may never land (Dec 11, 2026: the
                    // the test stream log had no codec line at all).
                    if let sessionId, sniffBytes.count < 262_144 {
                        sniffBytes.append(chunk.prefix(262_144 - sniffBytes.count))
                        if sniffBytes.count >= 262_144 {
                            logCodecOnce(sessionId: sessionId, data: sniffBytes, url: url)
                        }
                    }
                    if await !sendBytes(chunk, on: connection) {
                        clientGone = true
                        break
                    }
                    opened.stream.consumed(chunk.count)
                }
            } catch {
                // The upstream died mid-body. The head (with
                // its declared length) is already with the
                // player, so the honest ending is closing
                // short — the player reports the truncated
                // stream, and the log says why.
                let (host, path) = ProxyLogEntry.hostAndPath(of: url)
                ProxyLog.shared.append(method: "GET", host: host, path: path, status: nil,
                                       bytes: 0,
                                       note: "upstream stream ended early: \(error.localizedDescription)")
            }
            if let sessionId, !sniffBytes.isEmpty {
                logCodecOnce(sessionId: sessionId, data: sniffBytes, url: url)
            }
            if clientGone {
                opened.stream.cancel()
            } else if isLiveSegment, let sessionId, relayedBytes > 0 {
                noteSegmentFetch(
                    sessionId: sessionId, url: url, bytes: relayedBytes,
                    seconds: Date().timeIntervalSince(fetchStartedAt),
                    redirected: (http.url?.host?.lowercased() ?? "") != (url.host?.lowercased() ?? ""),
                    headSeconds: headSeconds)
            }
            connection.cancel()
        } catch let error as LocalProxyError {
            // Log the 502 decision: a segment/key/init fetch that
            // answers non-2xx is otherwise only visible as the
            // upstream status line, with nothing saying the proxy
            // turned it into the 502 the player reports as
            // -1008 → -16848.
            let (host, path) = ProxyLogEntry.hostAndPath(of: url)
            ProxyLog.shared.append(method: "GET", host: host, path: path, status: 502,
                                   bytes: 0, note: "502 relaying segment/key — \(error.localizedDescription)")
            send(connection, status: 502, contentType: "text/plain",
                 body: Data((error.localizedDescription).utf8))
        } catch {
            let (host, path) = ProxyLogEntry.hostAndPath(of: url)
            ProxyLog.shared.append(method: "GET", host: host, path: path, status: 502,
                                   bytes: 0, note: "502 relaying segment/key — host could not be reached: \(error.localizedDescription)")
            send(connection, status: 502, contentType: "text/plain",
                 body: Data("The stream host (\(url.host ?? url.absoluteString)) could not be reached: \(error.localizedDescription)".utf8))
        }
    }

    /// Open one upstream stream: the same request the
    /// buffered fetch builds, the head logged the moment
    /// it lands (declared length, range, redirect), the
    /// body still in flight.
    private func openUpstreamStream(
        _ url: URL, origin: StreamOrigin, range: String?
    ) async throws -> (stream: AuthenticatedStream, http: HTTPURLResponse) {
        let (request, browserHeadersNote) = upstreamRequest(url, origin: origin, range: range)
        let stream: AuthenticatedStream
        do {
            stream = try await AuthenticatedFetch.stream(for: request)
        } catch {
            ProxyLog.shared.appendUpstream(url: url, status: nil, bytes: 0,
                                           note: "could not be reached: \(error.localizedDescription)")
            throw error
        }
        guard let http = stream.response as? HTTPURLResponse else {
            stream.cancel()
            throw LocalProxyError.upstreamFailure(url: url, status: 0, origin: origin)
        }
        logUpstream(url: url, request: request, response: stream.response, http: http,
                    origin: origin, range: range,
                    bytes: Int(max(0, http.expectedContentLength)),
                    browserHeadersNote: browserHeadersNote, streaming: true)
        return (stream, http)
    }

    /// One socket write, awaited: true when the stack took
    /// the bytes, false when the peer is gone.
    private func sendBytes(_ data: Data, on connection: NWConnection) async -> Bool {
        await withCheckedContinuation { continuation in
            connection.send(content: data, completion: .contentProcessed { error in
                continuation.resume(returning: error == nil)
            })
        }
    }

    // MARK: - Playlist rewriting

    /// Rewrite one playlist's URLs through the proxy. Master playlists
    /// keep their audio rendition (see the file header); media
    /// playlists are tail-trimmed when live.
    private func rewritePlaylist(_ text: String, baseURL: URL, session: ProxySession,
                                 origin: StreamOrigin, depth: Int,
                                 pinFor: URL? = nil) async throws -> String {
        if depth > Self.maxPlaylistDepth { throw LocalProxyError.tooDeep }
        let lines = text.components(separatedBy: .newlines)
        let hasStreamInf = lines.contains { $0.hasPrefix("#EXT-X-STREAM-INF") }

        if hasStreamInf {
            return try await rewriteMaster(lines, baseURL: baseURL, session: session,
                                           origin: origin, depth: depth, pinFor: pinFor)
        }
        return rewriteMedia(lines, baseURL: baseURL, session: session, origin: origin)
    }

    private func rewriteMaster(_ lines: [String], baseURL: URL, session: ProxySession,
                               origin: StreamOrigin, depth: Int,
                               pinFor: URL? = nil) async throws -> String {
        // The variant THIS device should play (Dec 11,
        // 2026: this was simply highest BANDWIDTH, so a
        // master offering 4K HEVC handed exactly that to
        // an A8 with no HEVC decoder and a 1080p ceiling,
        // and pinning one media playlist means AVPlayer
        // ABR never gets a vote -- the proxy is the lever).
        var variants: [HlsVariantV2] = []
        for (index, line) in lines.enumerated() {
            guard line.hasPrefix("#EXT-X-STREAM-INF") else { continue }
            for candidate in lines[(index + 1)...] {
                let trimmed = candidate.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty { continue }
                if trimmed.hasPrefix("#") { break }
                variants.append(HlsVariantV2(
                    bandwidth: Int(line.bandwidthValue) ?? 0,
                    resolution: HlsQualityV2.resolution(inTag: line),
                    codecs: line.attributeValue(named: "CODECS"),
                    uri: trimmed, tag: line))
                break
            }
        }
        let storedQuality = UserDefaults.standard.string(forKey: AppSettingsKey.qualityMode)
        let mode = HlsQualityV2.resolvedMode(
            stored: storedQuality,
            lowMemory: BulkMemoryGuardV2.isLowMemory())
        // Throughput step-down (Dec 11, 2026): a recovery
        // session whose predecessor measured the pipe below
        // the variant it was playing picks a variant that
        // fits the pipe, Auto only - a quality Eric picked by
        // hand is never second-guessed. A single-variant
        // channel (most Xtream live, ABC included as far as
        // any log has shown) has nothing to step down to;
        // the numbers line says so with the measured rates.
        var pool = variants
        if storedQuality == nil || storedQuality == "auto",
           let ceiling = queue.sync(execute: { variantCeilings[session.id] }) {
            let fitting = variants.filter { $0.bandwidth > 0 && $0.bandwidth <= ceiling }
            if !fitting.isEmpty, fitting.count < variants.count {
                pool = fitting
                let (host, path) = ProxyLogEntry.hostAndPath(of: baseURL)
                ProxyLog.shared.append(
                    method: "PROXY", host: host, path: path, status: nil, bytes: 0,
                    note: "measured throughput was below the last variant, so this reconnect caps quality at \(ceiling / 1000) kbps (Auto only)")
            }
        }
        // Weak-stream experiment (Dec 11, 2026): on a
        // low-memory device with the setting on, an Auto
        // quality pick is a decodability pick first -
        // H.264 at or under the panel's 1080p, else the
        // smallest HEVC rung - because the A8 has no
        // HEVC hardware decoder. A quality Eric picked
        // by hand is never second-guessed.
        let weakPick = (storedQuality == nil || storedQuality == "auto")
            && BulkMemoryGuardV2.isLowMemory()
            && WeakStreamSettingsV2.isEnabled()
            ? HlsQualityV2.chooseWeakDevice(pool) : nil
        // Engaged openings (experiment, Dec 21, 2026):
        // when this origin already has weak-stream help
        // engaged — an earned level, or the On setting's
        // head start — the variant caps at 720p (see
        // chooseEngaged), ahead of the weak-device pick.
        // Same Auto-only gate: a hand-picked quality is
        // never overridden. A master with no variant at
        // or under 720p returns nil here and the picks
        // below proceed exactly as before; a
        // single-variant master (most Xtream) has
        // nothing to cap and is a no-op.
        let engagedLevel = WeakStreamEngagementV2.startLevel(originURL: origin.url)
        let engagedPick = (storedQuality == nil || storedQuality == "auto")
            && WeakStreamLadderV2.preRollApplies(forLevel: engagedLevel)
            ? HlsQualityV2.chooseEngaged(pool) : nil
        guard let best = engagedPick ?? weakPick ?? HlsQualityV2.choose(pool, mode: mode)
        else { throw LocalProxyError.noVariant }
        if let engagedPick {
            let (host, path) = ProxyLogEntry.hostAndPath(of: baseURL)
            ProxyLog.shared.append(
                method: "GET", host: host, path: path, status: nil, bytes: 0,
                note: "weak-stream engaged variant pick (level \(engagedLevel)): \(engagedPick.describe) (capped at 720p for decode headroom)")
        }
        if weakPick != nil, engagedPick == nil {
            let (host, path) = ProxyLogEntry.hostAndPath(of: baseURL)
            ProxyLog.shared.append(
                method: "GET", host: host, path: path, status: nil, bytes: 0,
                note: "weak-stream variant pick on this low-memory device: \(best.describe) (decodable first, not biggest)")
        }
        // Facts the master itself declares, remembered
        // per origin for the weak-stream badge and the
        // origin ranking - learned from serving, never
        // probed for.
        if WeakStreamSettingsV2.isEnabled() {
            let size = (best.resolution ?? "").split(separator: "x")
            WeakStreamStoreV2.remember(
                StreamFactsV2(
                    codec: StreamFactsV2.codecKind(fromCodecs: best.codecs),
                    width: size.count == 2 ? Int(size[0]) ?? 0 : 0,
                    height: best.height ?? 0,
                    bitrateBps: best.bandwidth,
                    hdr: best.tag.contains("VIDEO-RANGE=PQ")
                        || best.tag.contains("VIDEO-RANGE=HLG")),
                forOrigin: origin.url)
        }
        queue.sync {
            streamNumbers[session.id, default: ProxyStreamNumbersV2()].variantBitrate = best.bandwidth
            streamNumbers[session.id, default: ProxyStreamNumbersV2()].variantsOffered = variants.count
        }
        let audioGroup = best.tag.attributeValue(named: "AUDIO") ?? ""
        if variants.count > 1 {
            let (host, path) = ProxyLogEntry.hostAndPath(of: baseURL)
            ProxyLog.shared.append(
                method: "GET", host: host, path: path, status: nil, bytes: 0,
                note: "variant chosen: \(best.describe) of \(variants.count) offered - quality \(mode.rawValue)\(audioGroup.isEmpty ? ", no separate audio rendition" : ", separate audio rendition kept")")
        }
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
            let (status, _, _, data, variantFinalURL) = try await fetchUpstream(variantURL, origin: origin, range: nil)
            guard (200..<300).contains(status) else {
                throw LocalProxyError.upstreamFailure(url: variantURL, status: status, origin: origin)
            }
            let variantText = String(decoding: data, as: UTF8.self)
            guard variantText.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("#EXTM3U") else {
                throw LocalProxyError.notAPlaylist(host: variantURL.host ?? "", contentType: "")
            }
            if let pinFor { pin(variantFinalURL, sessionId: session.id, requested: pinFor) }
            return try await rewritePlaylist(variantText, baseURL: variantFinalURL, session: session,
                                             origin: origin, depth: depth + 1)
        }

        // Variant + audio both relayed; hand the player a real master.
        // Each points at its own /play URL inside this session, which
        // fetches and rewrites that playlist on demand.
        //
        // CODECS-less master (Pluto, Dec 6 2026: the served master
        // declares no CODECS and a separate audio rendition — exactly
        // what Safari rejects with media error 4, and the web proxy
        // fixes by sniffing real codecs from the first segment).
        // Before constructing the master, sniff the variant's first
        // segment, and apply the web 90's Kids audio-skew lesson:
        // if the variant's segments already carry an audio track,
        // serve the variant directly instead of constructing a
        // master at all. Only a genuinely video-only variant gets a
        // constructed master, with sniffed CODECS when the sniff
        // worked. Any sniff failure falls back to the old behaviour
        // (constructed master, no CODECS) — never to an invented
        // CODECS value, and never to dropping the audio.
        var variantTag = best.tag.removingAttribute(named: "SUBTITLES")
        if !best.tag.contains("CODECS=") {
            if let (variantText, variantFinalURL) = try? await fetchVariantText(variantURL, origin: origin),
               let sniffed = await sniffFirstSegment(variantText: variantText,
                                                     variantURL: variantFinalURL, origin: origin) {
                if sniffed.hasAudio, sniffed.codecs != nil {
                    // Muxed variant: serve it directly, rewritten.
                    if let pinFor { pin(variantFinalURL, sessionId: session.id, requested: pinFor) }
                    return try await rewritePlaylist(variantText, baseURL: variantFinalURL, session: session,
                                                     origin: origin, depth: depth + 1)
                }
                if let codecs = sniffed.codecs {
                    variantTag += ",CODECS=\"\(codecs)\""
                } else {
                    let (host, path) = ProxyLogEntry.hostAndPath(of: variantURL)
                    ProxyLog.shared.append(method: "GET", host: host, path: path, status: nil, bytes: 0,
                                           note: "CODECS sniff found no video codec — serving CODECS-less master, Safari may reject it")
                }
            }
        }
        let audioURL = URL(string: audio.uri, relativeTo: baseURL)?.absoluteURL ?? baseURL
        guard let variantProxy = proxiedURL(upstream: variantURL, sessionId: session.id, isPlaylist: true),
              let audioProxy = proxiedURL(upstream: audioURL, sessionId: session.id, isPlaylist: true)
        else { throw LocalProxyError.notRunning }
        let version = lines.first { $0.hasPrefix("#EXT-X-VERSION:") } ?? "#EXT-X-VERSION:5"
        let audioTag = audio.tag.replacingURI(with: audioProxy.absoluteString)
        // Drop the SUBTITLES reference: those renditions are not
        // relayed, and pointing at them would break the load.
        return ["#EXTM3U", version, audioTag, variantTag, variantProxy.absoluteString]
            .joined(separator: "\n")
    }

    /// Fetch one playlist whole and return its text. Used when the
    /// master needs a look at its variant (CODECS sniffing above) —
    /// the variant is fetched here, not just pointed at.
    private func fetchVariantText(_ url: URL, origin: StreamOrigin) async throws -> (String, URL) {
        let (status, _, _, data, finalURL) = try await fetchUpstream(url, origin: origin, range: nil)
        guard (200..<300).contains(status) else {
            throw LocalProxyError.upstreamFailure(url: url, status: status, origin: origin)
        }
        let text = String(decoding: data, as: UTF8.self)
            .replacingOccurrences(of: "\u{FEFF}", with: "")
        guard text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("#EXTM3U") else {
            throw LocalProxyError.notAPlaylist(host: url.host ?? "", contentType: "")
        }
        return (text, finalURL)
    }

    /// What the first segment of a variant tells us: the real codecs
    /// (for a CODECS-less master) and whether its segments already
    /// carry an audio track (in which case no constructed master
    /// with a separate audio rendition is needed at all).
    struct SniffedCodecs {
        /// e.g. "avc1.64001f,mp4a.40.2", or nil when undetermined.
        var codecs: String?
        /// True when the segment's PMT lists an audio stream.
        var hasAudio: Bool
        /// "H.264" / "HEVC" / "MPEG-2", for diagnostics. HEVC
        /// (TS type 0x24) used to be invisible here, so an
        /// HEVC segment sniffed as no video at all. No hvc1
        /// CODECS value is invented from it - that string
        /// needs the real profile/tier/level.
        var videoKind: String? = nil
    }

    /// Fetch the first segment of a variant playlist (first 64 KB
    /// only, via Range) and sniff its codecs from the MPEG-TS
    /// programme map. Returns nil when anything about the fetch or
    /// the parse fails — the caller falls back to no CODECS.
    private func sniffFirstSegment(variantText: String, variantURL: URL,
                                   origin: StreamOrigin) async -> SniffedCodecs? {
        guard let segmentLine = variantText.components(separatedBy: .newlines).first(where: { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            return !trimmed.isEmpty && !trimmed.hasPrefix("#")
        }) else { return nil }
        guard let segmentURL = URL(string: segmentLine, relativeTo: variantURL)?.absoluteURL else { return nil }
        let status: Int
        let data: Data
        do {
            let fetched = try await fetchUpstream(segmentURL, origin: origin, range: "bytes=0-65535")
            status = fetched.0
            data = fetched.3
        } catch {
            return nil
        }
        guard (200..<300).contains(status), !data.isEmpty else { return nil }
        return sniffTS(data)
    }

    /// Parse the first bytes of an MPEG-TS segment: PAT → PMT →
    /// stream types, then the H.264 SPS for the video codec and the
    /// ADTS header for the audio codec. Only the first bytes of each
    /// stream are needed, so this works off the ranged fetch above.
    /// Any parse failure returns nil — never an invented codec.
    private func sniffTS(_ data: Data) -> SniffedCodecs? {
        let bytes = [UInt8](data)
        var payloads: [Int: Data] = [:]
        var i = 0
        while i + 188 <= bytes.count {
            guard bytes[i] == 0x47 else { i += 1; continue }
            let pid = (Int(bytes[i + 1] & 0x1F) << 8) | Int(bytes[i + 2])
            let adaptation = (bytes[i + 3] >> 4) & 0x3
            var offset = i + 4
            if adaptation == 2 || adaptation == 3 {
                offset += 1 + Int(bytes[i + 4])
            }
            if (adaptation == 1 || adaptation == 3), offset < i + 188 {
                payloads[pid, default: Data()].append(contentsOf: bytes[offset..<(i + 188)])
            }
            i += 188
        }
        // PAT (PID 0) → PMT PID.
        guard let pat = payloads[0], pat.count > 8 else { return nil }
        let patStart = patStartOffset(pat)
        guard patStart >= 0, pat.count > patStart + 8 else { return nil }
        let patSection = pat[patStart...]
        let patLength = ((Int(patSection[patSection.startIndex + 2]) & 0x0F) << 8)
            | Int(patSection[patSection.startIndex + 3])
        var pmtPID: Int?
        var entry = patSection.startIndex + 8
        let patEnd = min(patSection.startIndex + 3 + patLength, patSection.endIndex)
        while entry + 4 <= patEnd {
            let program = (Int(patSection[entry]) << 8) | Int(patSection[entry + 1])
            let pid = (Int(patSection[entry + 2] & 0x1F) << 8) | Int(patSection[entry + 3])
            if program != 0 { pmtPID = pid; break }
            entry += 4
        }
        guard let pmtPID, let pmt = payloads[pmtPID], pmt.count > 12 else { return nil }
        let pmtStart = patStartOffset(pmt)
        guard pmtStart >= 0, pmt.count > pmtStart + 12 else { return nil }
        let pmtSection = pmt[pmtStart...]
        let infoLength = (Int(pmtSection[pmtSection.startIndex + 10] & 0x0F) << 8)
            | Int(pmtSection[pmtSection.startIndex + 11])
        var streams: [(type: Int, pid: Int)] = []
        var pos = pmtSection.startIndex + 12 + infoLength
        while pos + 5 <= pmtSection.endIndex {
            let type = Int(pmtSection[pos])
            let pid = (Int(pmtSection[pos + 1] & 0x1F) << 8) | Int(pmtSection[pos + 2])
            let esLength = (Int(pmtSection[pos + 3] & 0x0F) << 8) | Int(pmtSection[pos + 4])
            streams.append((type, pid))
            pos += 5 + esLength
        }
        var videoCodec: String?
        var videoKind: String?
        var audioCodec: String?
        var hasAudio = false
        for stream in streams {
            switch stream.type {
            case 0x1B: // H.264
                videoKind = "H.264"
                if let payload = payloads[stream.pid] {
                    videoCodec = avc1Codec(from: payload)
                }
            case 0x24: // HEVC
                videoKind = "HEVC"
            case 0x02: // MPEG-2 video
                videoKind = "MPEG-2"
            case 0x0F: // AAC (ADTS)
                hasAudio = true
                if let payload = payloads[stream.pid] {
                    audioCodec = aacCodec(from: payload)
                }
            case 0x03, 0x04: // MPEG audio
                hasAudio = true
                audioCodec = "mp4a.40.34"
            case 0x81: // AC-3
                hasAudio = true
                audioCodec = "ac-3"
            case 0x06: // Private data (often AC-3) — audio present, codec unknown.
                hasAudio = true
            default:
                break
            }
        }
        guard videoCodec != nil || audioCodec != nil || videoKind != nil else { return nil }
        let codecs = [videoCodec, audioCodec].compactMap { $0 }.joined(separator: ",")
        return SniffedCodecs(codecs: codecs.isEmpty ? nil : codecs,
                             hasAudio: hasAudio, videoKind: videoKind)
    }

    /// Offset of a PSI section inside a TS payload: a payload-unit-
    /// start payload begins with a pointer field naming the skip.
    private func patStartOffset(_ payload: Data) -> Int {
        guard let first = payload.first else { return -1 }
        return 1 + Int(first)
    }

    /// "avc1.64001f" from an H.264 payload: the first SPS NAL
    /// (type 7) carries profile, constraint flags, and level in its
    /// first three bytes after the NAL header.
    private func avc1Codec(from payload: Data) -> String? {
        let bytes = [UInt8](payload)
        var i = 0
        while i + 4 < bytes.count {
            let startCode: Int
            if bytes[i] == 0, bytes[i + 1] == 0, bytes[i + 2] == 1 {
                startCode = 3
            } else if i + 5 < bytes.count, bytes[i] == 0, bytes[i + 1] == 0,
                      bytes[i + 2] == 0, bytes[i + 3] == 1 {
                startCode = 4
            } else {
                i += 1
                continue
            }
            let nalHeader = bytes[i + startCode]
            if nalHeader & 0x1F == 7, i + startCode + 3 < bytes.count {
                let profile = bytes[i + startCode + 1]
                let constraints = bytes[i + startCode + 2]
                let level = bytes[i + startCode + 3]
                return String(format: "avc1.%02x%02x%02x", profile, constraints, level)
            }
            i += startCode + 1
        }
        return nil
    }

    /// "mp4a.40.2" (AAC-LC) and friends from an AAC payload: the
    /// ADTS header's profile field — the third byte's top two bits —
    /// gives the MPEG-4 Audio object type (profile + 1).
    private func aacCodec(from payload: Data) -> String? {
        let bytes = [UInt8](payload)
        var i = 0
        while i + 2 < bytes.count {
            if bytes[i] == 0xFF, bytes[i + 1] & 0xF0 == 0xF0 {
                let profile = (bytes[i + 2] >> 6) & 0x3
                return "mp4a.40.\(profile + 1)"
            }
            i += 1
        }
        return nil
    }

    /// Rewrite a media playlist: every segment line and every
    /// URI="..." on #EXT-X-KEY / #EXT-X-MAP goes through the proxy.
    /// Live playlists are tail-trimmed (see the file header).
    private func rewriteMedia(_ lines: [String], baseURL: URL, session: ProxySession, origin: StreamOrigin) -> String {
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
        var droppedDiscontinuities = 0
        if isLive, segmentIndexes.count > Self.liveTailSegments {
            dropped = segmentIndexes.count - Self.liveTailSegments
            // Drop each trimmed segment's WHOLE tag block
            // (Dec 11, 2026 audit: only the segment and its
            // EXTINF went, so stale EXT-X-DISCONTINUITY,
            // PROGRAM-DATE-TIME, KEY and MAP lines piled up
            // before the first kept segment and the
            // discontinuity sequence no longer matched --
            // exactly the shape that makes AVPlayer drop
            // audio across a splice). Header tags stay; key
            // and map state is re-emitted at the cut below.
            let perSegment = ["#EXTINF:", "#EXT-X-DISCONTINUITY",
                              "#EXT-X-PROGRAM-DATE-TIME", "#EXT-X-KEY",
                              "#EXT-X-MAP", "#EXT-X-BYTERANGE"]
            if let firstKept = segmentIndexes.dropFirst(dropped).first {
                var blockStart = firstKept
                while blockStart > 0 {
                    let above = lines[blockStart - 1]
                        .trimmingCharacters(in: .whitespaces)
                    guard perSegment.contains(where: { above.hasPrefix($0) })
                    else { break }
                    blockStart -= 1
                }
                for index in 0..<blockStart {
                    let trimmed = lines[index].trimmingCharacters(in: .whitespaces)
                    if trimmed == "#EXT-X-DISCONTINUITY" {
                        droppedDiscontinuities += 1
                    }
                    if segmentIndexes.prefix(dropped).contains(index)
                        || perSegment.contains(where: { trimmed.hasPrefix($0) }) {
                        dropIndexes.insert(index)
                    }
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

        // Skip dead live segments we already hold the
        // next segment for (ProxyTimelineV2 caps and
        // accounting). Live only: a film skip loses
        // content permanently, so films retry and then
        // let recovery decide -- held back on purpose.
        var insertDiscontinuityBefore = Set<Int>()
        var omittedBefore = 0
        let hasDiscontinuitySequence = lines.contains {
            $0.hasPrefix("#EXT-X-DISCONTINUITY-SEQUENCE:")
        }
        if isLive {
            let urls = segmentIndexes.map {
                URL(string: lines[$0].trimmingCharacters(in: .whitespaces),
                    relativeTo: baseURL)?.absoluteURL
            }
            let state: (dead: Set<String>, omitted: Set<Int>, cached: Set<String>) =
                queue.sync {
                    (deadSegmentURLs[session.id] ?? [],
                     omittedSequences[session.id] ?? [],
                     Set(urls.compactMap { $0 }.filter {
                         segmentCaches[session.id]?.data(for: $0) != nil
                     }.map(\.absoluteString)))
                }
            var omitted = state.omitted
            var consecutive = 0
            for (position, segmentIndex) in segmentIndexes.enumerated() {
                let seq = mediaSequence + position
                guard position >= dropped, let url = urls[position] else { continue }
                let already = omitted.contains(seq)
                let nextCached = position + 1 < urls.count
                    && urls[position + 1].map { state.cached.contains($0.absoluteString) } == true
                let shouldOmit = already || ProxyTimelineV2.shouldOmit(
                    dead: state.dead.contains(url.absoluteString),
                    nextInHand: nextCached,
                    consecutiveSoFar: consecutive,
                    omittedThisSession: omitted.count)
                if shouldOmit, position + 1 < segmentIndexes.count {
                    if !already {
                        omitted.insert(seq)
                        ProxyLog.shared.append(
                            method: "PROXY", host: "local proxy", path: "",
                            status: nil, bytes: 0,
                            note: "skipped a dead live segment (sequence \(seq), \(omitted.count) this session) - next segment already buffered, discontinuity inserted, you jump one segment instead of stalling")
                    }
                    consecutive += 1
                    dropIndexes.insert(segmentIndex)
                    var above = segmentIndex - 1
                    while above >= 0 {
                        let t = lines[above].trimmingCharacters(in: .whitespaces)
                        if t.hasPrefix("#EXTINF:") || t.hasPrefix("#EXT-X-PROGRAM-DATE-TIME")
                            || t.hasPrefix("#EXT-X-BYTERANGE") || t == "#EXT-X-DISCONTINUITY" {
                            dropIndexes.insert(above); above -= 1
                        } else { break }
                    }
                    // Discontinuity before the next segment's
                    // own tag block (its PDT stays truthful).
                    var block = segmentIndexes[position + 1]
                    while block > 0 {
                        let t = lines[block - 1].trimmingCharacters(in: .whitespaces)
                        if ["#EXTINF:", "#EXT-X-PROGRAM-DATE-TIME", "#EXT-X-KEY",
                            "#EXT-X-MAP", "#EXT-X-BYTERANGE"].contains(where: { t.hasPrefix($0) }) {
                            block -= 1
                        } else { break }
                    }
                    insertDiscontinuityBefore.insert(block)
                } else {
                    consecutive = 0
                }
            }
            omittedBefore = omitted.filter { $0 < mediaSequence + dropped }.count
            let finalOmitted = omitted
            queue.sync { omittedSequences[session.id] = finalOmitted }
        }

        var out: [String] = []
        var emittedKeyMap = false
        for (index, line) in lines.enumerated() {
            if insertDiscontinuityBefore.contains(index) {
                out.append("#EXT-X-DISCONTINUITY")
            }
            if dropIndexes.contains(index) { continue }
            if dropped > 0, !emittedKeyMap, index == firstKeptSegment {
                if let keyLine { out.append(rewriteURIAttribute(keyLine, baseURL: baseURL, session: session)) }
                if let mapLine { out.append(rewriteURIAttribute(mapLine, baseURL: baseURL, session: session)) }
                emittedKeyMap = true
            }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") {
                out.append("#EXT-X-MEDIA-SEQUENCE:\(ProxyTimelineV2.servedMediaSequence(panel: mediaSequence + dropped, omittedBefore: omittedBefore))")
                if omittedBefore > 0, !hasDiscontinuitySequence {
                    out.append("#EXT-X-DISCONTINUITY-SEQUENCE:\(omittedBefore + droppedDiscontinuities)")
                }
            } else if trimmed.hasPrefix("#EXT-X-DISCONTINUITY-SEQUENCE:") {
                let declared = Int(trimmed.dropFirst("#EXT-X-DISCONTINUITY-SEQUENCE:".count)) ?? 0
                out.append("#EXT-X-DISCONTINUITY-SEQUENCE:\(declared + droppedDiscontinuities + omittedBefore)")
            } else if trimmed.hasPrefix("#EXT-X-KEY") || trimmed.hasPrefix("#EXT-X-MAP") {
                out.append(rewriteURIAttribute(line, baseURL: baseURL, session: session))
            } else if !trimmed.isEmpty, !trimmed.hasPrefix("#") {
                let upstream = URL(string: trimmed, relativeTo: baseURL)?.absoluteURL ?? baseURL
                out.append(proxiedURL(upstream: upstream, sessionId: session.id, isPlaylist: false)?.absoluteString ?? trimmed)
            } else {
                out.append(line)
            }
        }
        if isLive {
            let kept = segmentIndexes.dropFirst(dropped).compactMap {
                URL(string: lines[$0].trimmingCharacters(in: .whitespaces),
                    relativeTo: baseURL)?.absoluteURL
            }
            let durations = LiveWindowV2.durations(
                playlist: out.joined(separator: "\n"))
            // Duration by full URL, so a fetch can be judged
            // against the segment it actually was (the served
            // durations array shifts when a segment is omitted).
            var durationByURL: [String: Double] = [:]
            var pendingDuration: Double?
            for line in lines {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("#EXTINF:") {
                    pendingDuration = Double(trimmed.dropFirst("#EXTINF:".count)
                        .split(separator: ",").first ?? "")
                } else if !trimmed.isEmpty, !trimmed.hasPrefix("#") {
                    if let upstream = URL(string: trimmed, relativeTo: baseURL)?.absoluteURL,
                       let pendingDuration {
                        durationByURL[upstream.absoluteString] = pendingDuration
                    }
                    pendingDuration = nil
                }
            }
            queue.sync {
                mediaSegments[session.id] = kept
                if !durationByURL.isEmpty {
                    segmentDurationByURL[session.id] = durationByURL
                }
                if !durations.isEmpty { liveDurations[session.id] = durations }
                // Bounded memory of what was served: the
                // window plus slack, never a session's life.
                if (servedSegments[session.id]?.count ?? 0) > 128 {
                    servedSegments[session.id] =
                        Set(kept.map(\.absoluteString))
                            .intersection(servedSegments[session.id] ?? [])
                }
            }
            prefetchNextNeeded(session: session, origin: origin)
            // Deliberate runway (Dec 11, 2026 01:46 EST audit:
            // it was NOT implemented - the window was served
            // whole and the player started where it likes,
            // about three segments from the edge, so a 25-45s
            // target on a 36s window was a goal the start
            // position made unreachable). First serve of this
            // playlist in this session only: EXT-X-START the
            // buffer target behind the edge, never closer than
            // one segment to the window's start (that segment
            // is about to expire), PRECISE=NO so the player
            // lands on a segment boundary. First frame does
            // not wait for the full buffer - the player starts
            // when it has enough and downloads into the runway
            // behind the edge. The honest cost, in the log:
            // live runs that far behind. A panel's own
            // EXT-X-START is replaced, not doubled.
            let target = queue.sync { bufferTargets[session.id] ?? PlaybackBufferV2.liveSeconds }
            if let offset = ProxyRunwayV2.startOffsetSeconds(
                target: target, durations: durations) {
                let key = session.id + "|" + baseURL.absoluteString
                let first: Bool = queue.sync { startTagsServed.insert(key).inserted }
                if first {
                    out.removeAll { $0.hasPrefix("#EXT-X-START") }
                    out.insert(ProxyRunwayV2.tag(offsetSeconds: offset),
                               at: out.first?.hasPrefix("#EXTM3U") == true ? 1 : 0)
                    ProxyLog.shared.append(
                        method: "PROXY", host: "local proxy", path: "",
                        status: nil, bytes: 0,
                        note: "starting \(Int(offset.rounded()))s behind the live edge on purpose (window \(Int(durations.reduce(0, +).rounded()))s, buffer target \(Int(target))s) - runway the ring can actually fill, at that much live delay",
                        sessionTag: String(session.id.prefix(8)))
                }
            }
        }
        return out.joined(separator: "\n")
    }

    /// Fetch the newest live segment in the background
    /// so the player's request lands warm. One at a
    /// time per session, same headers/base the player
    /// request would use, size-capped, failures silent
    /// in playback (the player request simply goes
    /// upstream as before) but named in the log.
    private func prefetchSegment(_ url: URL, session: ProxySession, origin: StreamOrigin) {
        let start: Bool = queue.sync {
            guard sessions[session.id] != nil,
                  !prefetchInFlight.contains(session.id),
                  !relayInFlight.contains { $0.hasPrefix(session.id + "|") },
                  !(servedSegments[session.id] ?? []).contains(url.absoluteString),
                  segmentCaches[session.id]?.data(for: url) == nil else { return false }
            prefetchInFlight.insert(session.id)
            prefetchURL[session.id] = url.absoluteString
            return true
        }
        guard start else { return }
        // Stored, so the player's own segment can preempt it
        // (respondRelay). Every clear below is keyed to THIS
        // url: a cancelled task unwinding late must never
        // erase the state of the prefetch that replaced it.
        let task = Task { [weak self] in
            guard let self else { return }
            func clearIfMine() {
                self.queue.sync {
                    guard self.prefetchURL[session.id] == url.absoluteString else { return }
                    _ = self.prefetchInFlight.remove(session.id)
                    self.prefetchURL[session.id] = nil
                    self.prefetchTasks[session.id] = nil
                }
            }
            defer { clearIfMine() }
            let startedAt = Date()
            var attempt = try? await self.fetchUpstream(url, origin: origin, range: nil)
            if Task.isCancelled { return }
            if attempt == nil || (attempt?.0 ?? 0) >= 500 {
                // One retry on a network failure or 5xx only.
                // The old code retried EVERY non-2xx, 403 and
                // 429 included - storming the exact connection
                // limit the serial discipline exists to respect.
                try? await Task.sleep(for: .milliseconds(400))
                if Task.isCancelled { return }
                attempt = try? await self.fetchUpstream(url, origin: origin, range: nil)
            }
            if Task.isCancelled { return }
            guard let fetched = attempt,
                  (200..<300).contains(fetched.0),
                  fetched.3.count <= PlaybackBufferV2.prefetchMaxSegmentBytes
            else {
                // A refusal (403/429) is not proof the segment
                // is dead - it is proof the panel said no - so
                // only a network failure, a 5xx or a 404/410
                // marks it for the skip.
                let status = attempt?.0 ?? 0
                if status == 0 || status >= 500 || status == 404 || status == 410 {
                    self.queue.sync {
                        self.deadSegmentURLs[session.id, default: []].insert(url.absoluteString)
                    }
                    clearIfMine()
                    self.prefetchNextNeeded(session: session, origin: origin)
                }
                return
            }
            guard ProxySegmentSanityV2.looksPlayable(fetched.3) else {
                let (host, path) = ProxyLogEntry.hostAndPath(of: url)
                ProxyLog.shared.append(method: "GET", host: host, path: path, status: nil,
                                       bytes: fetched.3.count,
                                       note: "prefetched segment failed the TS sync check - marked dead for the skip")
                self.queue.sync {
                    self.deadSegmentURLs[session.id, default: []].insert(url.absoluteString)
                }
                clearIfMine()
                self.prefetchNextNeeded(session: session, origin: origin)
                return
            }
            self.queue.sync {
                let target = self.bufferTargets[session.id]
                    ?? PlaybackBufferV2.liveSeconds
                self.segmentCaches[session.id, default: SegmentCacheV2(
                    capacity: AdaptiveBufferPolicyV2.prefetchSegments(
                        targetSeconds: target))]
                    .store(fetched.3, for: url)
            }
            self.noteSegmentFetch(
                sessionId: session.id, url: url, bytes: fetched.3.count,
                seconds: Date().timeIntervalSince(startedAt),
                redirected: (fetched.4.host?.lowercased() ?? "") != (url.host?.lowercased() ?? ""))
            let (host, path) = ProxyLogEntry.hostAndPath(of: url)
            ProxyLog.shared.append(method: "GET", host: host, path: path, status: 200,
                                   bytes: fetched.3.count, note: "segment prefetched (next needed)")
            self.logCodecOnce(sessionId: session.id, data: fetched.3, url: url)
            clearIfMine()
            self.prefetchNextNeeded(session: session, origin: origin)
        }
        queue.sync {
            if prefetchURL[session.id] == url.absoluteString {
                prefetchTasks[session.id] = task
            }
        }
    }

    /// Prefetch the segment after the last one the player
    /// asked for - never the newest, never a guess before
    /// the player has asked for anything.
    private func prefetchNextNeeded(session: ProxySession, origin: StreamOrigin) {
        // The proxy as the buffer (Eric, Dec 11, 2026
        // 01:32 EST): not one segment ahead but a bounded
        // ring, filled SERIALLY (one upstream fetch at a
        // time, never beside the player's -- 1-2
        // connection panels) toward the buffer target,
        // capped by bytes (48 MB TV / 96 MB phone in
        // SegmentCacheV2) and by what the panel has
        // published. Honest limit: a 6x6s window holds at
        // most 36s and the player starts near its tail, so
        // runway can never exceed the window; high-bitrate
        // channels hit bytes before seconds, and the log
        // says how many seconds are actually held.
        let next: URL? = queue.sync {
            let segments = mediaSegments[session.id] ?? []
            guard let last = lastRequestedSegment[session.id],
                  let at = segments.firstIndex(where: { $0.absoluteString == last })
            else { return nil }
            let ahead = Array(segments.dropFirst(at + 1))
            let durations = liveDurations[session.id] ?? []
            let average = durations.isEmpty ? 6
                : durations.reduce(0, +) / Double(durations.count)
            let target = bufferTargets[session.id] ?? PlaybackBufferV2.liveSeconds
            let wanted = max(1, Int((target / max(1, average)).rounded(.up)))
            let cache = segmentCaches[session.id]
            let held = ahead.filter { cache?.data(for: $0) != nil }.count
            guard held < wanted else { return nil }
            return ahead.first {
                cache?.data(for: $0) == nil
                    && !(servedSegments[session.id] ?? []).contains($0.absoluteString)
                    && !(deadSegmentURLs[session.id] ?? []).contains($0.absoluteString)
            }
        }
        if let next { prefetchSegment(next, session: session, origin: origin) }
    }

    /// Name the real codec once per session, from a segment
    /// already in hand (no extra fetch): undeclared CODECS
    /// plus trouble on an A8 is exactly the HEVC question,
    /// and the next diagnostics paste should settle it.
    private func logCodecOnce(sessionId: String, data: Data, url: URL) {
        let first: Bool = queue.sync { codecLogged.insert(sessionId).inserted }
        guard first, let sniffed = sniffTS(data.prefix(262_144)) else { return }
        let (host, path) = ProxyLogEntry.hostAndPath(of: url)
        ProxyLog.shared.append(
            method: "GET", host: host, path: path, status: nil, bytes: 0,
            note: "segment codec: \(sniffed.videoKind ?? "unknown")"
                + (sniffed.codecs.map { " (\($0))" } ?? "")
                + ", audio \(sniffed.hasAudio ? "yes" : "no")"
                + (sniffed.videoKind == "HEVC"
                   ? " - the Apple TV HD (A8) has no hardware HEVC decode, so AVPlayer trouble here is the codec, and the other player is the honest path" : ""))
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
        let head = ProxyHTTPResponse.head(
            status: status, contentType: contentType,
            contentLength: Int64(body.count), extraHeaders: extraHeaders)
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

/// The proxy's HTTP response head, in one pure place so
/// the tests pin exactly what AVPlayer is handed — the
/// MP4 probe answer included (206, the host's type, the
/// declared length, Content-Range and Accept-Ranges
/// passed through, headers in a stable order). A nil
/// length means the host declared none: the body is
/// delimited by the close, which the head says.
enum ProxyHTTPResponse {
    nonisolated static func reason(for status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 206: return "Partial Content"
        case 400: return "Bad Request"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 410: return "Gone"
        case 416: return "Range Not Satisfiable"
        case 502: return "Bad Gateway"
        default: return "OK"
        }
    }

    nonisolated static func head(
        status: Int, contentType: String,
        contentLength: Int64?, extraHeaders: [String: String] = [:]
    ) -> String {
        var head = "HTTP/1.1 \(status) \(reason(for: status))\r\n"
        head += "Content-Type: \(contentType)\r\n"
        if let contentLength {
            head += "Content-Length: \(contentLength)\r\n"
        }
        // Stable order: a dictionary's iteration order is
        // not a wire format.
        for name in extraHeaders.keys.sorted() {
            head += "\(name): \(extraHeaders[name] ?? "")\r\n"
        }
        head += "Connection: close\r\n\r\n"
        return head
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

/// Bounded per-session live-segment cache (Dec 10,
/// 2026). Key is the FULL upstream URL - host, path
/// and query - so rotating edges recycling a segment
/// name cannot serve each other's bytes. Playlists
/// never enter it. Oldest evicted first.
nonisolated struct SegmentCacheV2 {
    var capacity: Int
    private var order: [String] = []
    private var bodies: [String: Data] = [:]
    init(capacity: Int) { self.capacity = max(1, capacity) }
    func data(for url: URL) -> Data? { bodies[url.absoluteString] }
    var count: Int { bodies.count }
    mutating func store(_ data: Data, for url: URL) {
        let key = url.absoluteString
        if bodies[key] == nil { order.append(key) }
        bodies[key] = data
        while order.count > capacity {
            bodies[order.removeFirst()] = nil
        }
        // Bytes, not just segments: 40 s of 4K segments
        // on a 2 GB TV is a memory claim. Oldest out
        // until the platform budget holds; the newest
        // segment always stays.
        while order.count > 1,
              bodies.values.reduce(0, { $0 + $1.count })
                > AdaptiveBufferPolicyV2.prefetchByteBudget {
            bodies[order.removeFirst()] = nil
        }
    }
}

/// The connection sentence a failure record carries,
/// pure so the tests pin what each combination MEANS
/// (Dec 11, 2026): zero accepted is a player that never
/// reached the listener (dead port, or it refused to
/// try), accepted-but-no-request is a connection that
/// said nothing parseable, requests present means the
/// proxy was reached and the fault is upstream or in
/// the player.
nonisolated enum ProxyConnectionReportV2 {
    static func sentence(
        acceptedSinceSession: Int, sessionRequests: Int, listenerPort: UInt16?
    ) -> String {
        let port = listenerPort.map { "port \($0)" } ?? "no listener"
        let counts = "proxy accepted \(acceptedSinceSession) connection\(acceptedSinceSession == 1 ? "" : "s") since this session was created, \(sessionRequests) request\(sessionRequests == 1 ? "" : "s") for this session (\(port))"
        if sessionRequests > 0 {
            return counts + " - the player reached the proxy; look upstream or at the player"
        }
        if acceptedSinceSession > 0 {
            return counts + " - something connected but no request for this session was parsed"
        }
        return counts + " - the player never connected to the proxy at all"
    }
}

/// One master-playlist variant, as declared. Resolution
/// and CODECS are often undeclared on these panels --
/// nil means undeclared, never a guess.
nonisolated struct HlsVariantV2: Equatable, Sendable {
    var bandwidth: Int
    var resolution: String?
    var codecs: String?
    var uri: String
    var tag: String
    var height: Int? {
        resolution.flatMap { Int($0.split(separator: "x").last ?? "") }
    }
    var isHevc: Bool {
        let c = (codecs ?? "").lowercased()
        return c.contains("hvc1") || c.contains("hev1") || c.contains("h265")
    }
    var isH264: Bool {
        let c = (codecs ?? "").lowercased()
        return c.contains("avc1") || c.contains("h264")
    }
    var describe: String {
        "\(resolution ?? "resolution undeclared"), \(bandwidth / 1000) kbps, codecs \(codecs ?? "undeclared")"
    }
}

/// Settings -> Playback quality, device-local: the phone
/// and the A8 want different answers. Auto is Balanced
/// on low-memory hardware (the A8 TV: 1080p ceiling, no
/// HEVC hardware), Best elsewhere. Balanced caps 1080p
/// (12 Mbps when resolution is undeclared) and prefers
/// declared H.264; Data saver 720p / 5 Mbps. A cap never
/// empties the list: if everything offered is over it,
/// the smallest is chosen rather than nothing.
nonisolated enum HlsQualityV2 {
    enum Mode: String, Sendable { case best, balanced, saver }
    static func resolvedMode(stored: String?, lowMemory: Bool) -> Mode {
        switch stored {
        case "best": return .best
        case "balanced": return .balanced
        case "saver": return .saver
        default: return lowMemory ? .balanced : .best
        }
    }
    /// RESOLUTION=1920x1080 is unquoted in HLS, unlike
    /// CODECS -- the quoted-attribute reader cannot see it.
    static func resolution(inTag tag: String) -> String? {
        guard let r = tag.range(of: "RESOLUTION=([0-9]+x[0-9]+)",
                                options: .regularExpression) else { return nil }
        return String(tag[r].dropFirst("RESOLUTION=".count))
    }
    /// The weak-device pick (WeakStreamV2 experiment):
    /// declared H.264 at or under 1080p, highest
    /// bandwidth; else any declared H.264; else the
    /// smallest declared-HEVC rung (720p or under when
    /// one exists - an A8 software-decodes every HEVC
    /// frame, so pixels are the cost); else Balanced.
    /// A cap never empties the list.
    /// The engaged pick (WeakStreamV2 experiment,
    /// Dec 21, 2026): when an opening already has
    /// weak-stream help engaged, pixels are decode
    /// cost, so the cap drops to 720p. Declared
    /// H.264 at or under 720p first (highest
    /// bandwidth), then any variant at or under 720p
    /// in the usual class ranking, and nil when
    /// nothing offered fits — the caller then falls
    /// back to its existing picks rather than
    /// blocking playback for lack of a small rung.
    /// A variant with undeclared resolution is not
    /// known to fit the cap and never counts as
    /// small. Auto only, like every pick here: the
    /// caller's gate keeps a hand-picked quality
    /// out of this function's reach.
    static func chooseEngaged(_ variants: [HlsVariantV2]) -> HlsVariantV2? {
        let small = variants.filter { ($0.height ?? Int.max) <= 720 }
        guard !small.isEmpty else { return nil }
        let h264 = small.filter { $0.isH264 }
        if !h264.isEmpty {
            return h264.max { $0.bandwidth < $1.bandwidth }
        }
        return choose(small, mode: .saver)
    }

    static func chooseWeakDevice(_ variants: [HlsVariantV2]) -> HlsVariantV2? {
        guard !variants.isEmpty else { return nil }
        let h264 = variants.filter { $0.isH264 }
        if !h264.isEmpty {
            let capped = h264.filter { ($0.height ?? 0) <= 1080 }
            return (capped.isEmpty ? h264 : capped)
                .max { $0.bandwidth < $1.bandwidth }
        }
        let hevc = variants.filter { $0.isHevc }
        if !hevc.isEmpty {
            let capped = hevc.filter { ($0.height ?? Int.max) <= 720 }
            return (capped.isEmpty ? hevc : capped)
                .min { $0.bandwidth < $1.bandwidth }
        }
        return choose(variants, mode: .balanced)
    }

    static func choose(_ variants: [HlsVariantV2], mode: Mode) -> HlsVariantV2? {
        guard !variants.isEmpty else { return nil }
        if mode == .best { return variants.max { $0.bandwidth < $1.bandwidth } }
        let maxHeight = mode == .balanced ? 1080 : 720
        let maxBandwidth = mode == .balanced ? 12_000_000 : 5_000_000
        let eligible = variants.filter { v in
            if let h = v.height { return h <= maxHeight }
            return v.bandwidth <= maxBandwidth || v.bandwidth == 0
        }
        let pool = eligible.isEmpty
            ? [variants.min { $0.bandwidth < $1.bandwidth }].compactMap { $0 }
            : eligible
        // Declared H.264 first, then undeclared, HEVC last;
        // highest bandwidth inside each class.
        func rank(_ v: HlsVariantV2) -> Int { v.isH264 ? 0 : v.isHevc ? 2 : 1 }
        return pool.sorted {
            rank($0) != rank($1) ? rank($0) < rank($1) : $0.bandwidth > $1.bandwidth
        }.first
    }
}

/// Conservative TS sanity for prefetched segments only:
/// a body that STARTS like TS (0x47) must keep sync at
/// 188-byte boundaries; anything else (fMP4, MAP-based,
/// unknown) passes untouched -- a false positive here
/// would cost reliability, not buy it.
nonisolated enum ProxySegmentSanityV2 {
    static func looksPlayable(_ data: Data) -> Bool {
        guard data.count >= 188 * 3, data.first == 0x47 else { return true }
        let bytes = [UInt8](data.prefix(188 * 4))
        return [188, 376, 564].allSatisfy { $0 >= bytes.count || bytes[$0] == 0x47 }
    }
}

/// Skip caps and sequence accounting, pure (Eric's
/// design, Dec 11, 2026 01:34 EST). Segments normally
/// start on keyframes, so a skip is a clean jump; the
/// discontinuity marker covers panels where they do
/// not. Caps: 2 consecutive, 6 a session -- past that
/// the stream is dead, omission stops, the player
/// stalls, and the recovery ladder owns it (that IS the
/// signal; no second channel to keep in sync). If the
/// player asks for a dead segment directly (ring dry),
/// the relay answers honestly upstream/502 -- never
/// another segment's bytes under this URI, which is
/// the unmarked timestamp jump that loses audio.
nonisolated enum ProxyTimelineV2 {
    static let maxConsecutiveSkips = 2
    static let maxSkipsPerSession = 6
    static func shouldOmit(
        dead: Bool, nextInHand: Bool,
        consecutiveSoFar: Int, omittedThisSession: Int
    ) -> Bool {
        dead && nextInHand
            && consecutiveSoFar < maxConsecutiveSkips
            && omittedThisSession < maxSkipsPerSession
    }
    /// Served sequence stays continuous as omissions age
    /// out of the window: panel first sequence minus
    /// every omission before it.
    static func servedMediaSequence(panel: Int, omittedBefore: Int) -> Int {
        max(0, panel - omittedBefore)
    }
}

/// The deliberate live runway, pure (Dec 11, 2026 01:46
/// EST). A buffer target is only reachable if playback
/// starts at least that far behind the edge; the player
/// left alone starts about three segments back whatever
/// the target says. Nil for windows too short to have a
/// choice worth making (under four segments the player's
/// own start is already most of the window).
nonisolated enum ProxyRunwayV2 {
    static func startOffsetSeconds(target: Double, durations: [Double]) -> Double? {
        guard durations.count >= 4 else { return nil }
        let window = durations.reduce(0, +)
        guard window > 0 else { return nil }
        let average = window / Double(durations.count)
        // The target, at least the player's own three
        // segments, never into the segment about to expire.
        let offset = min(max(target, average * 3), window - average)
        return offset > average * 2 ? offset : nil
    }
    static func tag(offsetSeconds: Double) -> String {
        String(format: "#EXT-X-START:TIME-OFFSET=-%.1f,PRECISE=NO", offsetSeconds)
    }
}

/// One session's stream numbers, pure and bounded - the
/// summary line every stall, recovery and copied record
/// carries (Dec 11, 2026: ABC freezing in RELEASE on the
/// A8, scheme confirmed 01:48 EST, so the suspects are the
/// pipe, our fetch path, the ring and background work, and
/// only numbers separate them). No addresses, no paths,
/// nothing to redact: counts and rates only.
///
/// Reading it: average fetch against segment duration is
/// the verdict - a 6s segment that takes 7s to arrive can
/// never buffer, whatever the target says. Head time and
/// the redirect count are our fetch path's overhead
/// (redirect hops, a fresh TLS handshake per segment);
/// throughput against the stream's own bitrate is the
/// pipe. One honest caveat, stated in docs: a relayed
/// segment's fetch time can include the player reading
/// slowly, a prefetched one cannot.
nonisolated struct ProxyStreamNumbersV2: Equatable, Sendable {
    var fetches = 0
    var fetchSeconds: Double = 0
    var fetchBytes = 0
    var segmentSeconds: Double = 0
    var worstFetchSeconds: Double = 0
    var headSeconds: Double = 0
    var headSamples = 0
    var redirects = 0
    var ringHits = 0
    var ringMisses = 0
    var cancelledPrefetches = 0
    var heldSeconds: Double = 0
    var maxHeldSeconds: Double = 0
    var variantBitrate = 0
    var variantsOffered = 0
    var recoveries = 0

    mutating func noteFetch(bytes: Int, seconds: Double, duration: Double?,
                            redirected: Bool, headSeconds: Double? = nil) {
        guard bytes > 0, seconds > 0 else { return }
        fetches += 1
        fetchSeconds += seconds
        fetchBytes += bytes
        segmentSeconds += duration ?? 0
        worstFetchSeconds = max(worstFetchSeconds, seconds)
        if redirected { redirects += 1 }
        if let headSeconds, headSeconds >= 0 {
            self.headSeconds += headSeconds
            headSamples += 1
        }
    }

    var throughputBps: Double {
        fetchSeconds > 0 ? Double(fetchBytes) * 8 / fetchSeconds : 0
    }
    /// The stream's own rate: the declared variant when a
    /// master named one, else bytes over the seconds of
    /// picture they were (a single-variant Xtream channel
    /// declares nothing, and this is still its bitrate).
    var streamBps: Double {
        if variantBitrate > 0 { return Double(variantBitrate) }
        return segmentSeconds > 0 ? Double(fetchBytes) * 8 / segmentSeconds : 0
    }
    var arrivingSlowerThanPlaying: Bool {
        segmentSeconds > 0 && fetchSeconds > segmentSeconds
    }
    /// A quality ceiling for the recovery session, only
    /// when the pipe was measured under the declared
    /// variant with too little headroom to ever buffer.
    var stepDownCeiling: Int? {
        guard fetches >= 3, variantBitrate > 0, variantsOffered > 1,
              throughputBps > 0,
              throughputBps < Double(variantBitrate) * 1.15 else { return nil }
        return Int(throughputBps * 0.8)
    }

    var summary: String {
        func mbps(_ bps: Double) -> String { String(format: "%.1f Mbps", bps / 1_000_000) }
        var parts = ["stream numbers: \(fetches) segments fetched"]
        if fetches > 0 {
            var fetch = String(format: "avg fetch %.1fs", fetchSeconds / Double(fetches))
            if segmentSeconds > 0 {
                fetch += String(format: " for %.1fs segments", segmentSeconds / Double(fetches))
            }
            fetch += String(format: " (worst %.1fs)", worstFetchSeconds)
            parts.append(fetch)
        }
        if throughputBps > 0, streamBps > 0 {
            parts.append("\(mbps(throughputBps)) measured vs \(mbps(streamBps)) stream"
                + (variantsOffered > 0
                   ? " (\(variantsOffered) variant\(variantsOffered == 1 ? "" : "s") offered)"
                   : " (no master playlist, one quality)"))
        }
        if headSamples > 0 {
            parts.append("head avg \(Int((headSeconds / Double(headSamples) * 1000).rounded()))ms")
        }
        parts.append("\(redirects)/\(fetches) redirected to another host")
        parts.append("ring \(ringHits) hits/\(ringMisses) misses")
        parts.append(String(format: "held %.0fs now (best %.0fs)", heldSeconds, maxHeldSeconds))
        if cancelledPrefetches > 0 {
            parts.append("\(cancelledPrefetches) prefetches preempted by the player")
        }
        if recoveries > 0 { parts.append("\(recoveries) reconnect\(recoveries == 1 ? "" : "s")") }
        var line = parts.joined(separator: ", ")
        if arrivingSlowerThanPlaying {
            line += " - segments arrive slower than they play, so no buffer size can fix this pipe; only a lower quality, another source, or a faster route can"
        }
        return line
    }
}
