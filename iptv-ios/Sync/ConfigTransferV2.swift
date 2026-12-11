// ConfigTransferV2.swift
//
// Config import / export onto the v2 store — Milestone 6
// of the rebuild (docs/REBUILD.md B.7). v1's behaviour
// (SettingsView.importConfig + ConfigExporter.build)
// carried onto PlaylistV2 / OnDemandSourceV2, rule for
// rule:
//
// Import:
//   - a playlist whose slug is already present is
//     skipped, never duplicated or overwritten;
//   - an `auth` block's secret moves to the Keychain on
//     import — only the kind and username land on the
//     row (B.8.2: no credential material on a stored
//     row, ever). An unknown kind, or a kind with no
//     secret, imports without auth;
//   - `onDemandSources`: only non-`m3u` types become
//     OnDemandSourceV2 rows (the m3u entries are the
//     playlists above); an unknown type is skipped. A
//     re-import UPDATES an existing source's config
//     fields but never clobbers its toggle or load state;
//   - the summary message is v1's wording, including the
//     "no On Demand sources in this file" addendum.
//
// Export:
//   - the same ExportedConfigFile document v1 builds
//     (version 2, the web config's frozen shape), with
//     `enabled` as the EFFECTIVE toggle — the active
//     profile's per-source map when there is one, else
//     the row's own switch — and auth present only as a
//     kind flag, never a credential.
//
// The auth decision and the export builder are pure
// value functions so the tests pin them without a store
// or a Keychain; the import itself is user-scale row
// work on the caller's (main) context, per B.3.3.
//
// Shared since M11d. This file was whole-file
// #if os(iOS) because the export document types lived
// in v1's ConfigExport.swift beside the UIKit share
// sheet; M10 moved those types INTO this file (below)
// and the share sheet into SettingsViewV2, which left
// nothing UIKit here — Foundation, SwiftData, the
// shared WebConfig types (M3UValidator.swift) and
// KeychainHelper, all of which the TV target already
// compiles. Checked before un-gating, as M11c checked
// the film model. M11d adds the URL import at the
// bottom: the TV has no Files app and no paste, so
// fetching the same playlists.json from an address
// Eric hosts is its first-class path in (the iPhone
// gets the same row; the file picker stays iPhone).

import Foundation
import SwiftData

enum ConfigImportV2 {

    /// What one config `auth` block means, decided purely:
    /// the kind to store on the row, the username, and the
    /// secret to move to the Keychain. Nil when the block
    /// carries nothing usable (no block, unknown kind, or
    /// a kind with no secret) — the playlist still
    /// imports, without auth.
    struct AuthDecision: Equatable, Sendable {
        var kind: PlaylistAuthKind
        var username: String
        var secret: String
    }

    static func authDecision(for auth: WebConfigAuth?) -> AuthDecision? {
        guard let auth else { return nil }
        let kind = PlaylistAuthKind(rawValue: auth.kind?.lowercased() ?? "") ?? .none
        let secret = kind == .basic ? auth.password : auth.token
        guard kind != .none, let secret, !secret.isEmpty else { return nil }
        return AuthDecision(kind: kind, username: auth.username ?? "", secret: secret)
    }

    /// Tallies of one import, plus the user-facing
    /// message composed from them (v1's wording).
    struct Summary: Equatable, Sendable {
        var playlistsAdded: Int = 0
        var credentialsMoved: Int = 0
        var sourcesAdded: Int = 0
        var sourcesUpdated: Int = 0
        /// The file carried no `onDemandSources` at all —
        /// the message gains the addendum pointing at the
        /// "Not imported yet" Add buttons.
        var fileHadNoSources: Bool = false

        var message: String {
            var parts: [String] = []
            if playlistsAdded > 0 {
                parts.append("\(playlistsAdded) playlist\(playlistsAdded == 1 ? "" : "s")")
            }
            if credentialsMoved > 0 {
                parts.append("\(credentialsMoved) with credentials moved to the Keychain — delete the config file from this phone")
            }
            if sourcesAdded > 0 {
                parts.append("\(sourcesAdded) On Demand source\(sourcesAdded == 1 ? "" : "s")")
            }
            if sourcesUpdated > 0 {
                parts.append("updated \(sourcesUpdated) On Demand source\(sourcesUpdated == 1 ? "" : "s")")
            }
            var text = parts.isEmpty
                ? "Nothing new to import — those playlists are already added."
                : "Imported \(parts.joined(separator: ", "))."
            if fileHadNoSources {
                text += " This config file has no On Demand sources in it — the web app's Archive and NASA sources are listed under “Not imported yet” below, with Add buttons."
            }
            return text
        }
    }

    /// Import one decoded config file into the v2 store.
    /// `existingPlaylists` / `existingSources` are the
    /// caller's fetched rows (the Settings @Query lists);
    /// new rows are inserted into `context` and returned
    /// rows are the ones to re-read after the save.
    @MainActor
    static func importConfig(
        _ config: WebConfigFile,
        existingPlaylists: [PlaylistV2],
        existingSources: [OnDemandSourceV2],
        context: ModelContext
    ) -> Summary {
        var summary = Summary()
        summary.fileHadNoSources = (config.onDemandSources ?? []).isEmpty

        for entry in config.playlists {
            let slug = entry.id.isEmpty ? UUID().uuidString : entry.id
            guard !existingPlaylists.contains(where: { $0.slug == slug }) else { continue }
            let playlist = PlaylistV2(
                slug: slug,
                name: entry.name,
                url: entry.url,
                kind: PlaylistKind(rawValue: entry.kind ?? "live") ?? .live,
                isEnabled: entry.enabled ?? true,
                country: entry.country ?? "",
                category: entry.category ?? "",
                epgURL: entry.epgUrl ?? "",
                epgLabel: entry.epgLabel ?? "",
                // Trimmed by the row's init; a legacy config
                // without the keys imports with none.
                refererOverride: entry.refererOverride ?? "",
                userAgentOverride: entry.userAgentOverride ?? ""
            )
            // An import is an add: on for the importing
            // profile (as the file had it), not for
            // everyone (SourceEnablementV2).
            playlist.addedByProfileId = SourceEnablementV2.currentProfileId()
            context.insert(playlist)
            summary.playlistsAdded += 1
            if let decision = authDecision(for: entry.auth) {
                playlist.authKind = decision.kind
                playlist.authUsername = decision.username
                KeychainHelper.setPlaylistSecret(decision.secret, forSlug: slug)
                summary.credentialsMoved += 1
            }
        }

        for entry in config.onDemandSources ?? [] {
            guard let type = OnDemandSourceType(rawValue: entry.type),
                  type != .m3u
            else { continue }
            if let existing = existingSources.first(where: { $0.id == entry.id }) {
                existing.type = type
                existing.name = entry.name
                existing.mediaType = entry.mediaType ?? "movies"
                existing.licenseFilter = entry.licenseFilter ?? "none"
                existing.licenseFilterQuery = entry.licenseFilterQuery
                existing.notes = entry.notes ?? ""
                existing.collection = entry.collection
                existing.kind = entry.kind
                existing.apiBaseUrl = entry.apiBaseUrl
                existing.setSeedQueries(entry.seedQueries ?? [])
                summary.sourcesUpdated += 1
            } else {
                let source = OnDemandSourceV2(
                    id: entry.id,
                    type: type,
                    name: entry.name,
                    isEnabled: entry.enabled ?? true,
                    mediaType: entry.mediaType ?? "movies",
                    licenseFilter: entry.licenseFilter ?? "none",
                    licenseFilterQuery: entry.licenseFilterQuery,
                    notes: entry.notes ?? "",
                    playlistId: entry.playlistId,
                    collection: entry.collection,
                    kind: entry.kind,
                    apiBaseUrl: entry.apiBaseUrl
                )
                source.setSeedQueries(entry.seedQueries ?? [])
                source.addedByProfileId = SourceEnablementV2.currentProfileId()
                context.insert(source)
                summary.sourcesAdded += 1
            }
        }
        try? context.save()
        return summary
    }
}

enum ConfigExportV2 {

    /// Build the export document from v2 rows — v1
    /// ConfigExporter.build's construction, with the
    /// effective-toggle rule read through the v2 profile
    /// seam. Returns v1's Result type: the JSON data plus
    /// the counts the Settings message is composed from.
    static func build(
        playlists: [PlaylistV2],
        sources: [OnDemandSourceV2],
        profile: ViewingProfileV2?
    ) -> ConfigExporter.Result {
        let exportedPlaylists = playlists.map { playlist in
            ExportedConfigPlaylist(
                id: playlist.slug,
                name: playlist.name,
                // Sanitized like sync (Dec 10 redaction
                // sweep): the export says sign-in
                // passwords are left out, but a get.php
                // address carries one in its query and
                // this used to write the address whole.
                url: SetupSyncLogicV2.sanitizedAddress(playlist.url),
                kind: playlist.kind.rawValue,
                enabled: ProfileStoreV2.isPlaylistEnabled(playlist, profile: profile),
                country: playlist.country.isEmpty ? nil : playlist.country,
                category: playlist.category.isEmpty ? nil : playlist.category,
                epgUrl: playlist.epgURL.isEmpty ? nil : SetupSyncLogicV2.sanitizedAddress(playlist.epgURL),
                epgLabel: playlist.epgLabel.isEmpty ? nil : playlist.epgLabel,
                refererOverride: playlist.headerOverrides.referer.isEmpty
                    ? nil : playlist.headerOverrides.referer,
                userAgentOverride: playlist.headerOverrides.userAgent.isEmpty
                    ? nil : playlist.headerOverrides.userAgent,
                auth: playlist.authKind == .none
                    ? nil
                    : ExportedConfigAuthFlag(kind: playlist.authKind.rawValue)
            )
        }

        var exportedSources: [ExportedConfigSource] = []
        var emittedSourceIds = Set<String>()
        // The `m3u` entries first, as in the web file: one
        // per VOD playlist (vod + both — a `both` playlist's
        // films feed On Demand too). A stored `m3u` row
        // pointing at the same playlist wins over a
        // synthesized entry, so no playlist is ever listed
        // twice.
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
                enabled: ProfileStoreV2.isPlaylistEnabled(playlist, profile: profile),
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
                enabled: ProfileStoreV2.isSourceEnabled(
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
        // Encoding these plain structs cannot fail; fall
        // back to an empty v2 document rather than crashing
        // if it ever did (v1's fallback, kept).
        let data = (try? encoder.encode(document))
            ?? Data("{\"onDemandSources\":[],\"playlists\":[],\"version\":2}".utf8)
        return ConfigExporter.Result(
            data: data,
            playlistCount: exportedPlaylists.count,
            sourceCount: exportedSources.count,
            authFlaggedCount: exportedPlaylists.filter { $0.auth != nil }.count
        )
    }

    /// The export confirmation message (v1's wording):
    /// what went in, what needs a sign-in re-entered, and
    /// what was deliberately left out.
    static func message(for result: ConfigExporter.Result) -> String {
        var message = "Exported \(result.playlistCount) playlist\(result.playlistCount == 1 ? "" : "s")"
        message += " and \(result.sourceCount) On Demand source\(result.sourceCount == 1 ? "" : "s")"
        message += " to playlists.json — save it to Files or copy it, then import it on a clean install to restore them."
        if result.authFlaggedCount > 0 {
            message += " \(result.authFlaggedCount) playlist\(result.authFlaggedCount == 1 ? "" : "s") need\(result.authFlaggedCount == 1 ? "s" : "") a sign-in re-entered after re-importing."
        }
        message += " Left out on purpose: sign-in passwords and tokens, the TMDB key, favorites, and resume positions."
        return message
    }
}

// MARK: - Exported config document (moved from v1's
// ConfigExport.swift at M10)

/// The exported document types and the exporter's
/// result, moved here at the M10 cutover: they are the
/// config FILE FORMAT (version 2, the web app's
/// config/playlists.json shape), shared by definition.
// v1's ConfigExporter.build(...) over the v1 models
// does not move — ConfigTransferV2 above carries the
// construction over v2 rows (its header has the
// story); only the Result value and the document
// structs live on.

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
    /// Manual header overrides, omitted when none — plain
    /// header strings, never credentials, so unlike the
    /// sign-in they travel in the file whole.
    var refererOverride: String?
    var userAgentOverride: String?
    var auth: ExportedConfigAuthFlag?

    enum CodingKeys: String, CodingKey {
        case id, name, url, kind, enabled, country, category
        case epgUrl, epgLabel, refererOverride, userAgentOverride, auth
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
        try container.encodeIfPresent(refererOverride, forKey: .refererOverride)
        try container.encodeIfPresent(userAgentOverride, forKey: .userAgentOverride)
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
}

// MARK: - Import from a URL (M11d)

/// Fetch a config document from an address the user
/// typed, then hand it to the SAME decode + import the
/// file picker uses — one format, one validation, one
/// set of secret rules (an `auth` block's secret moves
/// to the Keychain and never lands on a row; an export
/// never carries one). This is the TV's config path:
/// tvOS has no Files app, no paste, and no share sheet,
/// so "put playlists.json somewhere this TV can reach
/// and type the short address" is the mechanism that
/// is genuinely real without a backend. Since later
/// in M11d the targets share one iCloud store and
/// definitions sync on their own (SetupSyncV2), so this
/// is the backup / by-hand path — and still the only
/// one that can carry a sign-in, in a file the user
/// moves themselves. The local proxy stays
/// loopback-only by design; a LAN listener would be a
/// new, authenticated surface, not a reuse.
///
/// The address is never logged and never stored: a
/// config URL can carry a token in its query, and the
/// proxy log's host+path discipline (PlayDiagnostics)
/// is not weakened for a Settings convenience. The
/// fetch is ephemeral (no cache, no cookies), capped,
/// and time-bounded; plain http is allowed because a
/// LAN address is the realistic case, and the screen
/// says plainly what that means for a file that may
/// carry credentials.
enum ConfigURLImportV2 {

    /// A config is a list of sources, not a catalog:
    /// two megabytes is thousands of playlists. Anything
    /// bigger is the wrong address (a playlist file, a
    /// web page's bundle), and the fetch stops rather
    /// than buffering it.
    nonisolated static let maxBytes = 2_000_000

    enum Failure: Error, Equatable, LocalizedError {
        case invalidAddress
        case unsupportedScheme(String)
        case httpStatus(Int)
        case tooLarge
        case notAConfig
        case emptyConfig

        var errorDescription: String? {
            switch self {
            case .invalidAddress:
                return "That does not look like an address. Type the full address of the config file, like https://example.com/playlists.json or http://192.168.1.20:8000/playlists.json"
            case .unsupportedScheme(let scheme):
                return "“\(scheme)” addresses cannot be fetched here — the config has to be at an http or https address."
            case .httpStatus(let status):
                return "The address answered HTTP \(status), not the config file. Check the address and that the file is still being served."
            case .tooLarge:
                return "That address returned more than 2 MB — a config file is a short list of sources, so this is probably a playlist or a web page, not playlists.json."
            case .notAConfig:
                return "That address did not return a config file this app understands (the version 2 playlists.json shape). Nothing was imported."
            case .emptyConfig:
                return "That config file lists no playlists and no On Demand sources, so there was nothing to import."
            }
        }
    }

    /// The typed text as a fetchable URL, decided purely.
    /// A missing scheme is filled in the way the address
    /// reads: a LAN address (an IP, localhost, a .local
    /// name) is http — nobody has a certificate for
    /// 192.168.1.20 — anything else is https. Typing on a
    /// TV remote is painful enough without demanding the
    /// scheme too. An explicit scheme is honoured, and
    /// only http / https fetch.
    nonisolated static func validatedURL(_ text: String) throws -> URL {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(" ") else {
            throw Failure.invalidAddress
        }
        let candidate: String
        if trimmed.contains("://") {
            candidate = trimmed
        } else {
            let host = trimmed.split(separator: "/").first.map(String.init) ?? trimmed
            let bareHost = host.split(separator: ":").first.map(String.init) ?? host
            let isLocal = bareHost == "localhost"
                || bareHost.hasSuffix(".local")
                || bareHost.allSatisfy { $0.isNumber || $0 == "." }
            candidate = (isLocal ? "http://" : "https://") + trimmed
        }
        guard let url = URL(string: candidate),
              let scheme = url.scheme?.lowercased(),
              let host = url.host, !host.isEmpty
        else { throw Failure.invalidAddress }
        guard scheme == "http" || scheme == "https" else {
            throw Failure.unsupportedScheme(scheme)
        }
        return url
    }

    /// Decode fetched bytes as the one config format.
    /// A document with nothing in it is an error the
    /// screen can say, not a successful import of zero
    /// sources.
    nonisolated static func decode(_ data: Data) throws -> WebConfigFile {
        guard data.count <= maxBytes else { throw Failure.tooLarge }
        guard let config = try? JSONDecoder().decode(WebConfigFile.self, from: data)
        else { throw Failure.notAConfig }
        guard !config.playlists.isEmpty || !(config.onDemandSources ?? []).isEmpty
        else { throw Failure.emptyConfig }
        return config
    }

    /// Fetch the document, off the main actor, stopping
    /// at the cap instead of buffering whatever the
    /// address serves. Returns bytes only; decode and
    /// the store import stay with the caller, on the
    /// caller's context (B.3.3).
    @concurrent
    nonisolated static func fetchData(from url: URL) async throws -> Data {
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let session = URLSession(configuration: .ephemeral)
        let (bytes, response) = try await session.bytes(for: request)
        if let http = response as? HTTPURLResponse,
           !(200..<300).contains(http.statusCode) {
            throw Failure.httpStatus(http.statusCode)
        }
        var data = Data()
        for try await byte in bytes {
            data.append(byte)
            if data.count > maxBytes { throw Failure.tooLarge }
        }
        return data
    }
}
