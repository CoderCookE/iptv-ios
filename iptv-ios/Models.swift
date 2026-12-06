// Models.swift
//
// Data layer for the IPTV iOS app — Checkpoint 1.
// Mirrors the web app's SQLite tables (server/src/schema.ts in CoderCookE/iptv),
// but stored locally on device with SwiftData. No playlist is bundled:
// the playlists table starts empty and only ever holds playlists the user
// adds themselves (see README.md).

import Foundation
import SwiftData

/// live = HLS channels for the Guide, vod = direct film files for On Demand.
/// Matches the web app's playlist `kind` values.
enum PlaylistKind: String, Codable, CaseIterable {
    case live
    case vod

    var label: String {
        switch self {
        case .live: return "Live TV"
        case .vod: return "On Demand"
        }
    }
}

/// A playlist the user added. Mirrors the web app's `playlists` table.
/// There is no seed data: on a fresh install this table is empty.
@Model
final class UserPlaylist {
    @Attribute(.unique) var slug: String
    var name: String
    var url: String
    var kindRaw: String
    var isEnabled: Bool
    var country: String
    var category: String
    var epgURL: String
    var epgLabel: String
    var createdAt: Date
    /// When this playlist's channels were last fetched, and the last
    /// fetch error, if any. Nil until the first fetch (Checkpoint 2).
    var lastFetchedAt: Date?
    var lastFetchError: String?

    var kind: PlaylistKind {
        get { PlaylistKind(rawValue: kindRaw) ?? .live }
        set { kindRaw = newValue.rawValue }
    }

    init(
        slug: String,
        name: String,
        url: String,
        kind: PlaylistKind,
        isEnabled: Bool = true,
        country: String = "",
        category: String = "",
        epgURL: String = "",
        epgLabel: String = "",
        createdAt: Date = Date()
    ) {
        self.slug = slug
        self.name = name
        self.url = url
        self.kindRaw = kind.rawValue
        self.isEnabled = isEnabled
        self.country = country
        self.category = category
        self.epgURL = epgURL
        self.epgLabel = epgLabel
        self.createdAt = createdAt
        self.lastFetchedAt = nil
        self.lastFetchError = nil
    }
}

/// One parsed channel from a user's playlist. Mirrors one entry of the
/// web app's parsed guide (a row of its `parseGuidePlaylist` output).
/// Stored locally so the Guide loads without re-downloading on every
/// launch; re-fetched when the user pulls to refresh or re-enables the
/// playlist. `hasGuideData` is false for every channel until the EPG
/// checkpoint lands — it is never faked.
@Model
final class GuideChannel {
    @Attribute(.unique) var key: String
    var playlistSlug: String
    var name: String
    var rawName: String
    var tvgId: String
    var logoURL: String
    /// Categories joined with ";", as the web app stores them.
    var categoriesJoined: String
    var country: String
    var quality: String
    var streamURL: String
    var referer: String
    var userAgent: String
    /// Every origin for this channel, JSON-encoded (see
    /// StreamOriginCoding). Added in Checkpoint 3: earlier rows have
    /// "" here and fall back to the single streamURL below, so no
    /// stored channel is lost by the new field.
    var originsJSON: String = ""
    var hasGuideData: Bool
    var fetchedAt: Date

    /// All origins, best first. Falls back to the single stored
    /// streamURL for rows written before Checkpoint 3.
    var origins: [StreamOrigin] {
        let decoded = StreamOriginCoding.decode(originsJSON)
        if !decoded.isEmpty { return decoded }
        guard !streamURL.isEmpty else { return [] }
        return [StreamOrigin(url: streamURL, referer: referer, userAgent: userAgent)]
    }

    var categories: [String] {
        categoriesJoined.split(separator: ";").map { String($0) }
    }

    init(
        key: String,
        playlistSlug: String,
        name: String,
        rawName: String = "",
        tvgId: String = "",
        logoURL: String = "",
        categories: [String] = [],
        country: String = "",
        quality: String = "",
        streamURL: String,
        referer: String = "",
        userAgent: String = "",
        origins: [StreamOrigin] = [],
        hasGuideData: Bool = false,
        fetchedAt: Date = Date()
    ) {
        self.key = key
        self.playlistSlug = playlistSlug
        self.name = name
        self.rawName = rawName
        self.tvgId = tvgId
        self.logoURL = logoURL
        self.categoriesJoined = categories.joined(separator: ";")
        self.country = country
        self.quality = quality
        self.streamURL = streamURL
        self.referer = referer
        self.userAgent = userAgent
        self.originsJSON = StreamOriginCoding.encode(
            origins.isEmpty && !streamURL.isEmpty
                ? [StreamOrigin(url: streamURL, referer: referer, userAgent: userAgent)]
                : origins)
        self.hasGuideData = hasGuideData
        self.fetchedAt = fetchedAt
    }
}

/// A channel the user starred. Mirrors the web app's `favorites` table.
/// `key` is the merged channel key; name, tvg-id and a representative
/// stream URL are kept so the favorite is identifiable on its own.
@Model
final class Favorite {
    @Attribute(.unique) var key: String
    var name: String
    var tvgId: String
    var streamURL: String
    var createdAt: Date

    init(key: String, name: String, tvgId: String = "", streamURL: String = "", createdAt: Date = Date()) {
        self.key = key
        self.name = name
        self.tvgId = tvgId
        self.streamURL = streamURL
        self.createdAt = createdAt
    }
}

/// A channel the user played most recently, newest first.
/// Mirrors the web app's `recently_watched` table.
@Model
final class RecentlyWatched {
    @Attribute(.unique) var key: String
    var name: String
    var watchedAt: Date

    init(key: String, name: String, watchedAt: Date = Date()) {
        self.key = key
        self.name = name
        self.watchedAt = watchedAt
    }
}

/// Where the user left off in an on-demand film. Mirrors the web app's
/// `vod_resume` table. `itemJSON` is the film's display record (title,
/// year, poster, …) so Continue Watching can render before any film
/// list loads.
@Model
final class VodResume {
    @Attribute(.unique) var key: String
    var positionSeconds: Double
    var durationSeconds: Double
    var itemJSON: String
    var updatedAt: Date

    init(key: String, positionSeconds: Double = 0, durationSeconds: Double = 0, itemJSON: String = "", updatedAt: Date = Date()) {
        self.key = key
        self.positionSeconds = positionSeconds
        self.durationSeconds = durationSeconds
        self.itemJSON = itemJSON
        self.updatedAt = updatedAt
    }
}

/// Keys for the app's persisted settings, stored in UserDefaults.
/// These mirror the web app's `settings` table keys of the same names.
enum AppSettingsKey {
    static let lastTab = "lastTab"
    static let favoritesOnly = "favOnly"
    static let onlyGuideData = "onlyGuide"
    static let localOnly = "localOnly"
    static let hideUnplayable = "hideUnplayable"
    static let hideWebmOnly = "hideWebmOnly"
    static let adultVisible = "adultVisible"
    static let moviesOrTV = "vodMode" // "movies" or "tv"
}
