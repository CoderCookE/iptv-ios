// PlayDiagnostics.swift
//
// Playback diagnostics — the fix for "the only context we get is one
// line". When a channel fails, Eric used to see a single plain-language
// line plus a bare error chain, with no way to tell whether the proxy
// fetched the playlist, what CODECS it declared, whether the audio
// rendition was relayed, which origin failed, or what the player
// actually rejected. This file keeps two records:
//
// - ProxyLog: the last 200 requests the local proxy made (time, method,
//   host, path, status, bytes, note), kept for the session, viewable
//   in Settings → Tools → Proxy log and copyable. Only hosts and paths
//   are logged — never a full upstream URL, query string, or any
//   credential — so nothing sensitive can leak into a pasted log.
// - PlayDiagnostic: one record per play attempt (channel, proxy
//   session id, each step with a timestamp, each origin tried in order
//   with its result, the AVPlayer error chain with the failing URL,
//   and the proxy-log entries from that attempt). Shown in the player
//   under an expandable Details section with a Copy diagnostics
//   button, so the whole record can be pasted to Atlas.
//
// CoreMedia -16848, seen on 90's Kids and on the channel in the
// Dec 6 screenshot as
// "NSURLErrorDomain -1008 → NSOSStatusErrorDomain -16848": per
// Bitmovin's iOS system-error table, -16848 is a server error —
// HTTP 502 Bad Gateway. That is, the proxy answered 502 for the
// playlist or a segment (upstream down / not a playlist / unreachable),
// and AVPlayer surfaces the proxy's 502 as -1008 (resource
// unavailable) chained to -16848. It is a proxy/upstream
// failure, not a decode failure and not a session failure — and the
// proxy log is what shows which host answered what. The error text
// in PlayerViewModel says so plainly now, instead of blaming the
// session or the decoder.
// The domain matters: the chain arrives as NSOSStatusErrorDomain,
// not CoreMediaErrorDomain — PlayerViewModel used to match only the
// latter, so its specific 502 message never fired and the generic
// -1008 message showed instead. Both domains are matched there now.

import Combine
import Foundation

// MARK: - Redaction (the diagnostics boundary)

/// One redaction function for everything a diagnostic
/// can show, copy or export (Dec 10, 2026: a pasted
/// proxy log carried a panel sign-in in clear text).
/// The log already dropped query strings and called
/// that safe — but an Xtream panel puts the sign-in in
/// the PATH (/live/<user>/<pass>/<id>.m3u8), so
/// host+path was the leak, in the file whose header
/// promised nothing sensitive could reach a pasted
/// log. Applied at the boundary, not at each call
/// site's discretion: hostAndPath, every ProxyLog
/// append (path, host and note — error text can carry
/// an address), and the whole diagnostic record on
/// the way out. What survives is what diagnosis needs:
/// host, shape (/live/•••/•••/10352635.m3u8), status,
/// bytes, session ids. Pure and nonisolated; the tests
/// drive it with invented credentials only.
nonisolated enum DiagnosticsRedaction {
    /// Credential path segments, sensitive query values,
    /// URL userinfo and auth header values, wherever
    /// they appear in the text.
    static func redact(_ text: String) -> String {
        var out = text
        // Xtream VOD/live shapes: the two segments after
        // the marker are the sign-in; the id after them
        // stays, it is what the log is about.
        out = replace(
            "(?i)(/(?:live|movie|series)/)[^/\\s?#]+/[^/\\s?#]+/",
            with: "$1•••/•••/", in: out)
        // Sensitive query values (get.php, xmltv.php,
        // player_api and the generic names). The name
        // stays, the value goes.
        out = replace(
            "(?i)([?&](?:username|user|password|passwd|pass|token|auth|api[_-]?key|key|secret|credential)=)[^&\\s#]*",
            with: "$1•••", in: out)
        // URL userinfo, however spelled.
        out = replace("(://)[^/@\\s]+@", with: "$1•••@", in: out)
        // Auth values in prose or error text. Header
        // NAMES were already all the proxy logged; this
        // is the backstop for text nobody here wrote.
        out = replace(
            "(?i)\\b(Bearer|Basic)\\s+[A-Za-z0-9._~+/=-]+",
            with: "$1 •••", in: out)
        out = replace(
            "(?i)(Authorization\\s*[:=]\\s*)\\S+",
            with: "$1•••", in: out)
        return out
    }

    private static func replace(_ pattern: String, with template: String, in text: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        return regex.stringByReplacingMatches(
            in: text, range: NSRange(text.startIndex..., in: text),
            withTemplate: template)
    }
}

// MARK: - Proxy log

/// One request the local proxy made (or answered), for the log.
struct ProxyLogEntry: Identifiable, Equatable {
    let id = UUID()
    let time: Date
    let method: String
    /// Origin host (e.g. "jmp2.uk"), or "local proxy" for local answers.
    let host: String
    /// Path only — never a query string, so a proxied upstream URL's
    /// base64 payload (or anything in a query) is never logged.
    let path: String
    let status: Int?
    let bytes: Int
    let note: String
    /// Which play session asked (first 8 of its id), or
    /// "" outside one. The log is process-wide and a
    /// retired session answers for a 15-second grace,
    /// so without this a channel surf read as one
    /// session serving two channels (Eric, Dec 10,
    /// 2026: another channel's segments inside a failed
    /// channel's diagnostics - cosmetic in the serving,
    /// fatal to reading the log).
    var sessionTag: String = ""

    var timeText: String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter.string(from: time)
    }

    var statusText: String {
        guard let status else { return "—" }
        return "\(status)"
    }

    /// One plain-text line, for the copyable log.
    var line: String {
        var parts = "\(timeText)\(sessionTag.isEmpty ? "" : " [\(sessionTag)]") \(method) \(host)\(path) → \(statusText)"
        if bytes > 0 { parts += " (\(bytes) bytes)" }
        if !note.isEmpty { parts += " — \(note)" }
        return parts
    }

    /// Host + path only, from a URL. Query strings and fragments are
    /// dropped; a URL with no host keeps its path only.
    ///
    /// Googlevideo is the exception that proves why (Dec 10, 2026,
    /// when YouTube live channels started resolving to real
    /// manifests): its manifest and segment addresses carry the
    /// session in the PATH — this device's own IP address, an
    /// expiry, and a signature, hundreds of characters of it. A
    /// diagnostics record is made to be pasted, so a googlevideo
    /// path is cut to what identifies the request's kind
    /// ("/api/manifest/hls_variant/…", "/videoplayback/…") and the
    /// rest never reaches the log.
    static func hostAndPath(of url: URL) -> (host: String, path: String) {
        let host = url.host ?? ""
        let path = url.path.isEmpty ? "/" : url.path
        let lowered = host.lowercased()
        guard lowered == "googlevideo.com" || lowered.hasSuffix(".googlevideo.com")
        else { return (host, DiagnosticsRedaction.redact(path)) }
        let segments = url.pathComponents.filter { $0 != "/" }
        let kept = segments.first == "api" ? Array(segments.prefix(3)) : Array(segments.prefix(1))
        return (host, "/" + kept.joined(separator: "/") + "/…")
    }
}

/// The proxy log: the last 200 entries, in memory for the session.
/// 200, not 50: a live channel's playlist refreshes and segments
/// can push the first playlist fetch of a failing attempt out of a
/// 50-entry log before the diagnostic snapshot is taken, leaving
/// the record without the very request that failed.
/// Thread-safe: the proxy runs on its own queue, the UI reads on main.
/// The session the current proxy request belongs to,
/// carried by the task so every fetch, relay and
/// prefetch it spawns is tagged without threading an id
/// through a dozen signatures.
nonisolated enum ProxyLogContextV2 {
    @TaskLocal static var sessionTag: String?
}

final class ProxyLog: ObservableObject {
    static let shared = ProxyLog()
    static let maxEntries = 200

    @Published private(set) var entries: [ProxyLogEntry] = []
    private var stored: [ProxyLogEntry] = []
    private let lock = NSLock()

    private init() {}

    func append(method: String, host: String, path: String,
                status: Int?, bytes: Int, note: String = "",
                sessionTag: String? = nil) {
        // The boundary: whatever a caller hands in —
        // a path, an error's localizedDescription with
        // an address inside it — is redacted before it
        // is stored, so no display or copy path can
        // forget.
        let entry = ProxyLogEntry(
            time: Date(), method: method,
            host: DiagnosticsRedaction.redact(host),
            path: DiagnosticsRedaction.redact(path),
            status: status, bytes: bytes,
            note: DiagnosticsRedaction.redact(note),
            sessionTag: sessionTag ?? ProxyLogContextV2.sessionTag ?? "")
        lock.lock()
        stored.append(entry)
        if stored.count > Self.maxEntries {
            stored.removeFirst(stored.count - Self.maxEntries)
        }
        let snapshot = stored
        lock.unlock()
        // The published array is only ever touched on main, so
        // SwiftUI views observing this update safely.
        if Thread.isMainThread {
            self.entries = snapshot
        } else {
            DispatchQueue.main.async { self.entries = snapshot }
        }
    }

    /// Convenience: log one upstream fetch by URL, host + path only.
    func appendUpstream(method: String = "GET", url: URL, status: Int?,
                        bytes: Int, note: String = "") {
        let (host, path) = ProxyLogEntry.hostAndPath(of: url)
        append(method: method, host: host, path: path, status: status, bytes: bytes, note: note)
    }

    /// A snapshot of the entries, for building a diagnostic record.
    func snapshot() -> [ProxyLogEntry] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    /// Entries since a time (e.g. the start of one play attempt).
    func entries(since date: Date) -> [ProxyLogEntry] {
        snapshot().filter { $0.time >= date }
    }

    /// One opening's lines: its sessions' tags, nothing
    /// a retired session fetched beside it - and every
    /// UNTAGGED line, marked by having no tag (Dec 10,
    /// 2026, Web Young: a session created and then an
    /// empty log). The tag is set inside the proxy
    /// handler after the session lookup, so a 410, a
    /// listener problem or any line logged outside that
    /// scope was being filtered out of the very
    /// diagnostics meant to explain a no-start.
    /// Diagnostics fail open, never vanish.
    func entries(since date: Date, sessionTags: Set<String>) -> [ProxyLogEntry] {
        snapshot().filter {
            $0.time >= date
                && ($0.sessionTag.isEmpty || sessionTags.contains($0.sessionTag))
        }
    }

    /// The proxy's most recent 502 verdict (Dec 10):
    /// the error screen carries what the host answered
    /// itself instead of sending Eric to Settings.
    /// Already redacted at append.
    func lastFailureNote(within seconds: TimeInterval = 120) -> String? {
        snapshot().reversed().first {
            $0.status == 502 && Date().timeIntervalSince($0.time) < seconds
                && !$0.note.isEmpty
        }?.note
    }

    func clear() {
        lock.lock()
        stored = []
        lock.unlock()
        if Thread.isMainThread {
            self.entries = []
        } else {
            DispatchQueue.main.async { self.entries = [] }
        }
    }

    var text: String {
        let lines = snapshot().map(\.line)
        return lines.isEmpty
            ? "Proxy log is empty — no requests yet."
            : lines.joined(separator: "\n")
    }
}

// MARK: - Per-play diagnostic record

/// One step of a play attempt, with when it happened.
struct DiagnosticStep: Equatable {
    let time: Date
    let label: String
    let detail: String

    var line: String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return detail.isEmpty
            ? "\(formatter.string(from: time))  \(label)"
            : "\(formatter.string(from: time))  \(label) — \(detail)"
    }
}

/// One origin tried during a play attempt, and how it ended.
struct DiagnosticOriginAttempt: Equatable {
    let index: Int
    let host: String
    /// "playing", "failed: …", or "not tried".
    let result: String
}

/// Everything about one play attempt, in plain text, so a failure
/// can be diagnosed from the Details view alone — no guessing.
struct PlayDiagnostic: Equatable {
    let channelName: String
    var sessionId: String
    let startedAt: Date
    var steps: [DiagnosticStep] = []
    var originAttempts: [DiagnosticOriginAttempt] = []
    /// e.g. "NSURLErrorDomain -1008 → NSOSStatusErrorDomain -16848".
    var errorChain: String = ""
    /// The URL AVPlayer was loading when it failed (a local proxy
    /// URL, never an upstream URL with credentials).
    var failingURL: String = ""
    var proxyLog: [ProxyLogEntry] = []

    /// The short failure record a TV error screen can
    /// show whole (no copy button on a remote): the
    /// player error chain plus the last proxy-log lines
    /// for this attempt — enough to tell a 403 upstream
    /// from an ATS refusal from a proxy that was never
    /// asked, from a photo of the screen. Hosts + paths
    /// only, like the rest of the record.
    var failureSummary: String {
        var lines: [String] = []
        if !errorChain.isEmpty {
            lines.append("Player error: \(errorChain)")
        }
        if proxyLog.isEmpty {
            lines.append("Proxy: no requests recorded for this attempt — the player never asked the proxy, or the attempt ended before it could.")
        } else {
            lines.append("Proxy (last \(min(proxyLog.count, 6)) of \(proxyLog.count)):")
            lines.append(contentsOf: proxyLog.suffix(6).map { "  " + $0.line })
        }
        return DiagnosticsRedaction.redact(lines.joined(separator: "\n"))
    }

    /// The full record as plain text, for Copy diagnostics.
    var text: String {
        var lines: [String] = []
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        lines.append("Channel: \(channelName)")
        lines.append("Build: \(RebuildInfo.buildStamp) · \(RebuildInfo.configuration)")
        lines.append("Started: \(formatter.string(from: startedAt))")
        if !sessionId.isEmpty {
            lines.append("Proxy session: \(sessionId)")
        }
        lines.append("")
        lines.append("Steps:")
        lines.append(contentsOf: steps.isEmpty ? ["  (no steps recorded)"] : steps.map { "  " + $0.line })
        lines.append("")
        lines.append("Origins tried:")
        lines.append(contentsOf: originAttempts.isEmpty
            ? ["  (none)"]
            : originAttempts.map { "  \($0.index + 1). \($0.host) — \($0.result)" })
        lines.append("")
        if !errorChain.isEmpty {
            lines.append("Player error: \(errorChain)")
        }
        if !failingURL.isEmpty {
            lines.append("Failing URL: \(failingURL)")
        }
        if !errorChain.isEmpty || !failingURL.isEmpty {
            lines.append("")
        }
        lines.append("Proxy log (this attempt):")
        lines.append(contentsOf: proxyLog.isEmpty
            ? ["  (no proxy requests recorded for this attempt)"]
            : proxyLog.map { "  " + $0.line })
        return DiagnosticsRedaction.redact(lines.joined(separator: "\n"))
    }
}
