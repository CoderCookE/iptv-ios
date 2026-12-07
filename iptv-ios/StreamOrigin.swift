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
