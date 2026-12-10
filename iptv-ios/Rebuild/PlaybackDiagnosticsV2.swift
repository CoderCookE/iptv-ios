// PlaybackDiagnosticsV2.swift
//
// The shared half of the per-play diagnostic record —
// Milestone 7 of the rebuild (docs/REBUILD.md B.5).
// The record itself is v1's PlayDiagnostic, carried
// over unchanged (PlayDiagnostics.swift); what lives
// here is the failure text both AVPlayer models used
// to carry as two near-identical copies: the error
// chain walk and the plain-language failure lines.
//
// B.5's diagnostics parity rule is the reason this is
// shared rather than copied a third and fourth time:
// every player model in v2 — AVPlayer and VLC, live
// and film — records every state change as a step and
// keeps the record's proxy-log section current DURING
// the play (the VLC models' f3fb9f53 discipline, now
// applied to the AVPlayer models too, whose v1 copies
// only refreshed the log at finish). The step / record
// mechanics stay per-model (they publish the model's
// own @Published record); the text rules live here,
// once, so the four models can never drift apart on
// what a -16848 means.

import Foundation

/// Which surface a failure belongs to — the two
/// wordings v1 kept (stream host / playlist for live,
/// file host / file for films).
enum PlaybackSubjectV2 {
    case live
    case film

    var hostNoun: String {
        switch self {
        case .live: return "stream host"
        case .film: return "file host"
        }
    }
}

enum PlaybackFailureTextV2 {

    /// The full error chain as one string
    /// ("NSURLErrorDomain -1008 → NSOSStatusErrorDomain
    /// -16848"), plus the URL the player was loading
    /// when it failed (a local proxy URL, never an
    /// upstream URL). Ported from v1's PlayerViewModel,
    /// including its hard-won note: AVPlayer surfaces
    /// the OSStatus as NSOSStatusErrorDomain, not
    /// CoreMediaErrorDomain — matching only the latter
    /// left the -16848 branch below dead in v1's first
    /// version.
    nonisolated static func errorChain(
        _ error: Error?, currentPlayURL: URL?
    ) -> (chain: String, failingURL: String) {
        var chain: [(domain: String, code: Int)] = []
        var current: Error? = error
        while let nsError = current as NSError?, chain.count < 6 {
            chain.append((nsError.domain, nsError.code))
            current = nsError.userInfo[NSUnderlyingErrorKey] as? Error
        }
        let chainText = chain.map { "\($0.domain) \($0.code)" }.joined(separator: " → ")
        var failing = ""
        if let nsError = error as NSError? {
            if let url = nsError.userInfo[NSURLErrorFailingURLStringErrorKey] as? String {
                failing = url
            } else if let url = nsError.userInfo["NSErrorFailingURLStringKey"] as? String {
                failing = url
            }
        }
        if failing.isEmpty, let url = currentPlayURL {
            failing = url.absoluteString
        }
        return (chainText, failing)
    }

    /// Plain-language failure, with the cause
    /// distinguished — v1's branches, verbatim: the
    /// local proxy answering 502, the player unable to
    /// load through the proxy, no connection to the
    /// proxy, or the host timing out. The underlying
    /// error codes are appended so a repeat can be
    /// diagnosed instead of guessed at. `failedHost`
    /// names the host of the origin that just failed.
    nonisolated static func describe(
        _ error: Error?, subject: PlaybackSubjectV2, failedHost: String? = nil,
        upstreamVerdict: String? = nil
    ) -> String {
        var chain: [(domain: String, code: Int)] = []
        var current: Error? = error
        while let nsError = current as NSError?, chain.count < 5 {
            chain.append((nsError.domain, nsError.code))
            current = nsError.userInfo[NSUnderlyingErrorKey] as? Error
        }
        let codes = chain.map { "\($0.domain) \($0.code)" }.joined(separator: " → ")
        let suffix = codes.isEmpty ? "" : " (\(codes))"
        if chain.contains(where: {
            ($0.domain == "NSOSStatusErrorDomain" || $0.domain == "CoreMediaErrorDomain")
                && $0.code == -16848
        }) {
            // -16848 is a server error: HTTP 502 Bad
            // Gateway (Bitmovin's iOS system-error
            // table). In this app that means the local
            // proxy answered 502 for the playlist / file
            // or a segment — the host didn't give it
            // something playable — and AVPlayer surfaces
            // that as -1008 chained to -16848. It is a
            // proxy / upstream failure, not a decode
            // failure and not a session failure.
            let hostText = failedHost.map { " for \($0)" } ?? ""
            let payload = subject == .live ? "a playable playlist or segment" : "a playable file or segment"
            if let upstreamVerdict, !upstreamVerdict.isEmpty {
                return "The local proxy couldn't get \(payload)\(hostText): \(upstreamVerdict)\(suffix)"
            }
            return "The local proxy answered with a server error (HTTP 502)\(hostText) — the \(subject.hostNoun) didn't give it \(payload).\(suffix)"
        }
        if chain.contains(where: { $0.domain == NSURLErrorDomain && $0.code == NSURLErrorResourceUnavailable }) {
            // -1008 means the player couldn't load the
            // resource through the proxy — it does NOT
            // by itself mean the play session had ended
            // (v1 once said that; the session was fine).
            let payload = subject == .live
                ? "this stream through the local proxy — the playlist or its first segments couldn't be read"
                : "this film through the local proxy — the file or its first segments couldn't be read"
            return "The player couldn't load \(payload). Retry starts a fresh session.\(suffix)"
        }
        if chain.contains(where: { $0.domain == NSURLErrorDomain && $0.code == NSURLErrorCannotConnectToHost }) {
            return "The player couldn't connect to the local proxy on this device. Retry starts a fresh session.\(suffix)"
        }
        if chain.contains(where: { $0.domain == NSURLErrorDomain && $0.code == NSURLErrorTimedOut }) {
            return "The \(subject.hostNoun) took too long to answer.\(suffix)"
        }
        let detail = error?.localizedDescription ?? "The player rejected the stream."
        return "\(detail)\(suffix)"
    }

    /// The 414 addendum both v1 models appended when
    /// the attempt's proxy log shows the host answering
    /// 414 URI Too Long (Pluto's stitcher URLs): the
    /// player only ever reports -1008 → -16848, so
    /// without this the 414 is invisible in the error
    /// line itself. The proxy retries a 414 once without
    /// query parameters; this line means that retry
    /// failed too (or the URL had no query to strip).
    nonisolated static let uriTooLongAddendum =
        " The stream host answered 414 URI Too Long for the variant/audio playlist — its address was too long for the host to accept."
}

/// Which surface a full AVPlayer view shows. A
/// terminal error ALWAYS wins over a player object:
/// a failed AVPlayerItem left on screen is a blank
/// VideoPlayer with AVKit's little red error icon,
/// and the plain error + Retry never shows (Eric,
/// Apple TV, Dec 10 2026 — TVPlayerView checked the
/// player first, and the models kept the dead player
/// after terminal failure). The models now also clear
/// the dead player; this decision is the belt to that
/// braces, shared so TV and the iPhone sheets can
/// never drift apart on it.
enum AvPlayerSurfaceV2: Equatable {
    case error
    case player
    case loading

    static func decide(errorMessage: String?, hasPlayer: Bool) -> AvPlayerSurfaceV2 {
        if errorMessage != nil { return .error }
        return hasPlayer ? .player : .loading
    }
}
