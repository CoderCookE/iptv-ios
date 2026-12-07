// GuideM3UExport.swift
//
// Exports the channels currently shown in the Guide as a plain
// #EXTM3U playlist file (guide.m3u), so the loaded guide can be
// saved to Files, copied to another phone, or opened in another
// player (e.g. VLC) — parity audit gap #7, which was web-only.
//
// What goes in, per channel (one entry per channel, first origin
// only — the origin the player would try first; extra origins are
// fallbacks for this app's player, not separate channels, so
// writing them as duplicate entries would list the same channel
// twice in the other player):
// - #EXTINF with tvg-id, tvg-logo and group-title (first category,
//   "Uncategorized" when the channel has none), then the stream URL.
// - #EXTVLCOPT:http-referrer / http-user-agent lines when the
//   channel carries them, exactly as the playlists the app imports
//   carry them (see M3UParser) — without them a header-gated
//   channel will not play in the other player either.
//
// Deliberately NOT written, ever:
// - any Authorization header / sign-in: StreamOrigin.authorization
//   is never read here, so a channel that needs a sign-in exports
//   with its URL only and will need the sign-in added again in the
//   other player. The file is plain text, like any playlist.
// - the TMDB key, favourites, or resume positions: none of those
//   are guide data and none belong in a playlist file.
//
// The caller decides which channels to pass in: GuideView passes
// visibleChannels, so the file holds exactly the channels on
// screen — enabled sources for the active profile, with the
// Guide's country / category / search / toggle filters in force —
// and the confirmation message says so. Channels with no playable
// origin are skipped (they have no URL to write).

import Foundation

enum GuideM3UExporter {
    struct Result {
        /// The #EXTM3U document, ready to write to guide.m3u.
        let text: String
        /// Channels actually written (playable ones).
        let channelCount: Int
        /// Channels passed in that had no playable origin and were
        /// skipped — named in the confirmation so the count is
        /// never a silent surprise.
        let skippedCount: Int
    }

    /// Build the playlist from the channels given. The order is
    /// the caller's order (GuideView passes visibleChannels, which
    /// is name-sorted); nothing is re-sorted here.
    static func build(channels: [GuideChannel]) -> Result {
        var lines: [String] = ["#EXTM3U"]
        var written = 0
        var skipped = 0
        for channel in channels {
            guard let origin = channel.origins.first(where: { !$0.url.isEmpty }) else {
                skipped += 1
                continue
            }
            let group = channel.categories.first ?? "Uncategorized"
            lines.append(
                "#EXTINF:-1"
                + " tvg-id=\"\(escapeAttribute(channel.tvgId))\""
                + " tvg-logo=\"\(escapeAttribute(channel.logoURL))\""
                + " group-title=\"\(escapeAttribute(group))\""
                + ",\(escapeDisplayName(channel.name))"
            )
            if !origin.referer.isEmpty {
                lines.append("#EXTVLCOPT:http-referrer=\(escapeHeaderValue(origin.referer))")
            }
            if !origin.userAgent.isEmpty {
                lines.append("#EXTVLCOPT:http-user-agent=\(escapeHeaderValue(origin.userAgent))")
            }
            lines.append(origin.url)
            written += 1
        }
        return Result(text: lines.joined(separator: "\n") + "\n", channelCount: written, skippedCount: skipped)
    }

    /// Attribute values are double-quoted in #EXTINF, so a quote
    /// inside one would break the line — and a newline inside one
    /// would break the file. Both are replaced, never dropped
    /// silently into a broken line.
    private static func escapeAttribute(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\"", with: "'")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
    }

    /// The display name is everything after the last comma on the
    /// #EXTINF line, so a newline in it would split the entry.
    private static func escapeDisplayName(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
    }

    /// #EXTVLCOPT values run to the end of the line, so only a
    /// newline in one would break the file.
    private static func escapeHeaderValue(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
    }
}
