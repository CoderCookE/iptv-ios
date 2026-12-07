// tvOS: iPhone / iPad-only for now — compiled out on tvOS (see
// iptv-tv/ and the "Apple TV" section of README.md). The tvOS
// target shares this folder's sources, so this file must not pull
// iOS-only UI into it: share sheet, WKWebView, UIKit-only calls.
// Apple TV gets its own UI in iptv-tv/ instead.
#if os(iOS)
// ConfigExport.swift
//
// Exports the user's config in the web app's config/playlists.json
// format (version 2), so it can be saved to Files, copied to
// another phone, or re-imported after a reinstall. The export is
// the mirror of importConfig (SettingsView) + WebConfigFile
// (M3UValidator): the same fields import reads are the fields
// export writes, so export → import on a clean install restores
// the same playlists and the same source toggles.
//
// Deliberately NOT exported, ever:
// - sign-in passwords / tokens: a playlist that needs one is
//   marked with an `auth` flag only ({ "kind": "basic" } or
//   { "kind": "bearer" }) — no username, no secret. The secret
//   stays in the Keychain; a re-imported playlist has no sign-in
//   until the user types it again (import skips an auth block
//   with no secret, see importConfig).
// - the TMDB key: it lives in the Keychain, never in a file.
// - favourites and resume positions: they are watch state, not
//   config, and belong to this phone, not a config file.
// - the per-playlist VPN-only flag: the web schema has no field
//   for it, so a re-import loses it (the toggle defaults off).
//
// The `onDemandSources` array is the 13 sources from the web
// config: the Archive / API rows stored on the phone, plus one
// `m3u` entry per VOD playlist (vod + both kinds) — the URL lives
// only in `playlists`, referenced by playlistId, exactly as the
// web file does. Import skips `m3u` entries (they are the VOD
// playlists in `playlists`), so the synthesized entries round-trip
// without duplicating anything.

import Foundation
import SwiftUI
import UIKit

/// The exported document: version 2, same top-level shape as the
/// web app's config/playlists.json. No comment field — the web
/// file's comment is documentation, not data.
struct ExportedConfigFile: Encodable {
    var version: Int = 2
    var playlists: [ExportedConfigPlaylist]
    var onDemandSources: [ExportedConfigSource]
}

/// One playlist entry. Optional fields are omitted when empty,
/// matching the web file (a playlist with no EPG has no epgUrl
/// key at all); `auth` is present only as a flag, never with a
/// credential (see the file header).
struct ExportedConfigPlaylist: Encodable {
    var id: String
    var name: String
    var url: String
    var kind: String
    var enabled: Bool
    var country: String?
    var category: String?
    var epgUrl: String?
    var epgLabel: String?
    var auth: ExportedConfigAuthFlag?

    enum CodingKeys: String, CodingKey {
        case id, name, url, kind, enabled, country, category
        case epgUrl, epgLabel, auth
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(url, forKey: .url)
        try container.encode(kind, forKey: .kind)
        try container.encode(enabled, forKey: .enabled)
        try container.encodeIfPresent(country, forKey: .country)
        try container.encodeIfPresent(category, forKey: .category)
        try container.encodeIfPresent(epgUrl, forKey: .epgUrl)
        try container.encodeIfPresent(epgLabel, forKey: .epgLabel)
        try container.encodeIfPresent(auth, forKey: .auth)
    }
}

/// Auth flag only: the kind, so a reader of the file knows this
/// playlist needs a sign-in re-entered after re-importing. No
/// username, no password, no token.
struct ExportedConfigAuthFlag: Encodable {
    var kind: String
}

/// One entry of `onDemandSources`, matching the web config's
/// frozen schema field for field. `licenseFilterQuery` is written
/// as null when there is none (the web file does the same); the
/// type-specific fields are omitted when they do not apply.
struct ExportedConfigSource: Encodable {
    var id: String
    var type: String
    var name: String
    var enabled: Bool
    var mediaType: String
    var licenseFilter: String
    var licenseFilterQuery: String?
    var notes: String
    var playlistId: String?
    var collection: String?
    var kind: String?
    var apiBaseUrl: String?
    var seedQueries: [String]?

    enum CodingKeys: String, CodingKey {
        case id, type, name, enabled, mediaType, licenseFilter
        case licenseFilterQuery, notes, playlistId, collection
        case kind, apiBaseUrl, seedQueries
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(type, forKey: .type)
        try container.encode(name, forKey: .name)
        try container.encode(enabled, forKey: .enabled)
        try container.encode(mediaType, forKey: .mediaType)
        try container.encode(licenseFilter, forKey: .licenseFilter)
        try container.encode(licenseFilterQuery, forKey: .licenseFilterQuery)
        try container.encode(notes, forKey: .notes)
        try container.encodeIfPresent(playlistId, forKey: .playlistId)
        try container.encodeIfPresent(collection, forKey: .collection)
        try container.encodeIfPresent(kind, forKey: .kind)
        try container.encodeIfPresent(apiBaseUrl, forKey: .apiBaseUrl)
        try container.encodeIfPresent(seedQueries, forKey: .seedQueries)
    }
}

enum ConfigExporter {
    struct Result {
        /// The JSON document, ready to write to playlists.json.
        let data: Data
        let playlistCount: Int
        let sourceCount: Int
        /// Playlists carrying an auth flag (sign-in to re-enter
        /// after re-importing).
        let authFlaggedCount: Int
    }

    /// Build the export from the stored rows. `enabled` is the
    /// effective toggle — the active profile's per-source map when
    /// there is one, else the row's own switch — so the file
    /// restores what the user currently sees switched on.
    static func build(
        playlists: [UserPlaylist],
        sources: [OnDemandSource],
        profile: ViewingProfile?
    ) -> Result {
        let exportedPlaylists = playlists.map { playlist in
            ExportedConfigPlaylist(
                id: playlist.slug,
                name: playlist.name,
                url: playlist.url,
                kind: playlist.kind.rawValue,
                enabled: ProfileStore.isPlaylistEnabled(playlist, profile: profile),
                country: playlist.country.isEmpty ? nil : playlist.country,
                category: playlist.category.isEmpty ? nil : playlist.category,
                epgUrl: playlist.epgURL.isEmpty ? nil : playlist.epgURL,
                epgLabel: playlist.epgLabel.isEmpty ? nil : playlist.epgLabel,
                auth: playlist.authKind == .none
                    ? nil
                    : ExportedConfigAuthFlag(kind: playlist.authKind.rawValue)
            )
        }

        var exportedSources: [ExportedConfigSource] = []
        var emittedSourceIds = Set<String>()
        // The `m3u` entries first, as in the web file: one per VOD
        // playlist (vod + both — a `both` playlist's films feed On
        // Demand too). A stored `m3u` row pointing at the same
        // playlist wins over a synthesized entry, so no playlist
        // is ever listed twice.
        let storedM3uPlaylistIds = Set(sources.compactMap { source in
            source.type == .m3u ? source.playlistId : nil
        })
        for playlist in playlists where playlist.kind.isVod {
            guard !storedM3uPlaylistIds.contains(playlist.slug) else { continue }
            let id = "vod-\(playlist.slug)"
            guard !emittedSourceIds.contains(id) else { continue }
            emittedSourceIds.insert(id)
            exportedSources.append(ExportedConfigSource(
                id: id,
                type: "m3u",
                name: playlist.name,
                enabled: ProfileStore.isPlaylistEnabled(playlist, profile: profile),
                mediaType: "movies",
                licenseFilter: "none",
                licenseFilterQuery: nil,
                notes: "",
                playlistId: playlist.slug,
                collection: nil,
                kind: nil,
                apiBaseUrl: nil,
                seedQueries: nil
            ))
        }
        for source in sources {
            guard !emittedSourceIds.contains(source.id) else { continue }
            emittedSourceIds.insert(source.id)
            exportedSources.append(ExportedConfigSource(
                id: source.id,
                type: source.type.rawValue,
                name: source.name,
                enabled: ProfileStore.isSourceEnabled(
                    id: source.id, fallback: source.isEnabled, profile: profile),
                mediaType: source.mediaType,
                licenseFilter: source.licenseFilter,
                licenseFilterQuery: source.licenseFilterQuery,
                notes: source.notes,
                playlistId: source.playlistId,
                collection: source.collection,
                kind: source.kind,
                apiBaseUrl: source.apiBaseUrl,
                seedQueries: source.seedQueries.isEmpty ? nil : source.seedQueries
            ))
        }

        let document = ExportedConfigFile(
            playlists: exportedPlaylists,
            onDemandSources: exportedSources
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        // Encoding these plain structs cannot fail; fall back to an
        // empty v2 document rather than crashing if it ever did.
        let data = (try? encoder.encode(document))
            ?? Data("{\"onDemandSources\":[],\"playlists\":[],\"version\":2}".utf8)
        return Result(
            data: data,
            playlistCount: exportedPlaylists.count,
            sourceCount: exportedSources.count,
            authFlaggedCount: exportedPlaylists.filter { $0.auth != nil }.count
        )
    }
}

/// The iOS share sheet (UIActivityViewController) as a SwiftUI
/// sheet: no ShareLink item exists until Export builds the file,
/// so the sheet is driven by a button tap, not by a link. The
/// file URL points at the temp playlists.json Export wrote; the
/// sheet offers Save to Files, Copy, AirDrop, and the rest.
struct ActivityView: UIViewControllerRepresentable {
    let activityItems: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: activityItems, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

#endif // os(iOS)
