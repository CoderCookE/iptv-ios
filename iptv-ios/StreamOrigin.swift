// StreamOrigin.swift
//
// One playable source for a channel — Checkpoint 3.
//
// A channel can have several origins (the same name / tvg-id served
// from different hosts or playlists). The player tries them in order
// and says plainly when a later origin is what got it playing. The
// Referer / User-Agent each origin needs comes from the playlist's
// #EXTVLCOPT lines (Checkpoint 2) and is sent to the origin by the
// local proxy — the player itself never talks to the origin directly.
//
// No YouTube stream extraction lives here: this is only the origins a
// user's own playlists declare.

import Foundation

/// One upstream stream URL plus the headers its host demands.
struct StreamOrigin: Codable, Equatable, Hashable, Sendable {
    var url: String
    var referer: String
    var userAgent: String
    /// The `Authorization` header value for this origin, from its
    /// playlist's Keychain secret (see PlaylistAuthKind). "" means
    /// no auth. Sent by the local proxy only, and never logged —
    /// the proxy log records host and path only. Rows stored before
    /// this field decode with "" (Synthesized Codable uses
    /// decodeIfPresent for defaulted properties), so no stored
    /// channel is lost.
    var authorization: String = ""

    init(url: String, referer: String = "", userAgent: String = "", authorization: String = "") {
        self.url = url
        self.referer = referer
        self.userAgent = userAgent
        self.authorization = authorization
    }

    var host: String {
        URL(string: url)?.host ?? url
    }
}

/// The live routing decision — the live half of the one
/// routing definition (see PlaybackRouting for films): a
/// stream URL whose path ends in .ts routes to the VLC
/// player (a raw transport stream is the one common live
/// format AVPlayer refuses outright); everything else —
/// .m3u8, extensionless panel URLs, anything else — routes
/// to AVPlayer, which resolves it by content type. Decided
/// from the URL's path only, so query strings (panel tokens)
/// can't change the answer.
enum LivePlaybackRouting {
    static func engine(forURL url: String) -> PlaybackEngine {
        let path = URL(string: url)?.path.lowercased() ?? url.lowercased()
        return path.hasSuffix(".ts") ? .vlc : .avPlayer
    }

    /// The engine for a channel: its first origin decides —
    /// origins are best-first, and a playback session tries
    /// them in order within the one engine (each player falls
    /// through its own origins the same way).
    static func engine(forOrigins origins: [StreamOrigin]) -> PlaybackEngine {
        // VLC only when EVERY origin is raw .ts (Dec 11,
        // 2026, Web Young jumpy on the A8): one HLS or
        // extensionless origin anywhere means the native
        // player - hardware decode - gets the channel
        // first, and the bounded fallback still hands a
        // real failure to VLC. The B1 probe never routed
        // anything; it is advisory, after playback starts.
        guard !origins.isEmpty else { return .avPlayer }
        return origins.allSatisfy { engine(forURL: $0.url) == .vlc }
            ? .vlc : .avPlayer
    }
}

extension StreamOrigin {
    /// The player engine this live origin routes to (see
    /// LivePlaybackRouting).
    var playbackEngine: PlaybackEngine {
        LivePlaybackRouting.engine(forURL: url)
    }
}

enum StreamOriginCoding {

    /// Encode origins for storage in GuideChannel.originsJSON.
    static func encode(_ origins: [StreamOrigin]) -> String {
        guard let data = try? JSONEncoder().encode(origins) else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }

    /// Decode originsJSON. Returns [] when the JSON is absent or bad —
    /// callers fall back to the channel's single streamURL then.
    static func decode(_ json: String) -> [StreamOrigin] {
        guard !json.isEmpty,
              let data = json.data(using: .utf8),
              let origins = try? JSONDecoder().decode([StreamOrigin].self, from: data)
        else { return [] }
        return origins.filter { !$0.url.isEmpty }
    }
}

enum ChannelMerge {

    /// Key that groups duplicate listings of the same channel: the
    /// playlist plus the tvg-id when there is one, else the cleaned
    /// name. The stream URL is deliberately NOT part of the key —
    /// that is what stopped duplicates merging in Checkpoint 2.
    static func key(playlistSlug: String, tvgId: String, name: String) -> String {
        if !tvgId.isEmpty { return "\(playlistSlug)|\(tvgId)" }
        return "\(playlistSlug)|\(name.lowercased())"
    }
}
