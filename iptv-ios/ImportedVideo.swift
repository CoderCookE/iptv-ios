// ImportedVideo.swift
//
// YouTube & Vimeo imports — Checkpoint 7.
//
// A video the user imported by pasting a URL (single video, YouTube
// playlist, or YouTube channel). Metadata (title, thumbnail, duration)
// comes from the platforms' public oEmbed endpoints and, for
// playlists/channels, the public playlist page — no API key anywhere,
// and no sign-in flow. Playback is native AVPlayer through the local
// proxy first: at play time the service resolves a DIRECT stream for
// the video (Vimeo's player config; YouTube's player API) and the
// native player plays it through the local proxy, exactly like a
// channel. The proxy runs on the device, so requests come from the
// user's own IP — that is what should avoid the web app's YouTube
// datacenter bot-wall ("Sign in to confirm you're not a bot"). Where
// a platform won't serve this device a stream, the player says so
// plainly instead of pretending. YouTube only: when resolving a
// direct stream fails, the video falls back to YouTube's
// privacy-enhanced embed (the Duck Player approach), and the UI
// says so plainly.
//
// `key` is "yt|<videoId>" or "vimeo|<videoId>"; videos from one
// playlist share a `playlistKey` ("ytpl|<listId>") and a
// `playlistTitle`, so a whole playlist can be removed at once.
// Nothing is bundled: on a fresh install this table is empty.

import Foundation
import SwiftData

/// Which platform an imported video came from.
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

/// One imported YouTube or Vimeo video, stored locally.
@Model
final class ImportedVideo {
    @Attribute(.unique) var key: String
    var platformRaw: String
    var videoId: String
    var title: String
    var posterURL: String
    var durationSec: Int
    var watchURL: String
    /// "" for a single video; "ytpl|<listId>" for a playlist member.
    var playlistKey: String
    /// "" for a single video; the playlist's title for a member.
    var playlistTitle: String
    var importedAt: Date

    var platform: ImportedVideoPlatform {
        get { ImportedVideoPlatform(rawValue: platformRaw) ?? .youtube }
        set { platformRaw = newValue.rawValue }
    }

    /// "Single videos" when this video came in on its own, else the
    /// playlist it came from — for grouping in Settings.
    var groupTitle: String {
        playlistTitle.isEmpty ? "Single videos" : playlistTitle
    }

    init(
        platform: ImportedVideoPlatform,
        videoId: String,
        title: String,
        posterURL: String = "",
        durationSec: Int = 0,
        watchURL: String,
        playlistKey: String = "",
        playlistTitle: String = "",
        importedAt: Date = Date()
    ) {
        self.key = "\(platform == .youtube ? "yt" : "vimeo")|\(videoId)"
        self.platformRaw = platform.rawValue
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
