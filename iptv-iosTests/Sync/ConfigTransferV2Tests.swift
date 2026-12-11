// ConfigTransferV2Tests.swift
//
// Milestone 6 of the rebuild (docs/REBUILD.md B.7):
// config import / export onto v2, pinned against v1's
// rules —
//
//   - the auth decision: basic takes the password,
//     bearer takes the token, an unknown kind or a
//     missing secret means no auth (the playlist still
//     imports);
//   - import skips a playlist slug already present,
//     never duplicates it;
//   - `m3u` and unknown-type source entries never become
//     OnDemandSourceV2 rows;
//   - a re-import updates a source's config fields but
//     never its toggle or load stamps;
//   - the summary message is composed from the tallies,
//     including the no-sources addendum;
//   - export emits the effective toggle (profile map
//     wins), flags auth by kind only, synthesises the
//     `m3u` source entries for VOD playlists, and its
//     document decodes back through WebConfigFile;
//   - round trip: export → import into an empty store
//     restores the playlists and sources (sign-in
//     secrets do NOT come back — they were never in the
//     file; the kind flag is not an auth block).

import Foundation
import SwiftData
import Testing
@testable import iptv_ios

@Suite(.serialized)
@MainActor
struct ConfigTransferV2Tests {

    private func decode(_ json: String) throws -> WebConfigFile {
        try JSONDecoder().decode(WebConfigFile.self, from: Data(json.utf8))
    }

    // MARK: - Auth decision

    @Test func authDecisionRules() {
        let basic = ConfigImportV2.authDecision(for: WebConfigAuth(
            kind: "Basic", username: "user", password: "pw", token: nil))
        #expect(basic == ConfigImportV2.AuthDecision(kind: .basic, username: "user", secret: "pw"))

        let bearer = ConfigImportV2.authDecision(for: WebConfigAuth(
            kind: "bearer", username: nil, password: nil, token: "tok"))
        #expect(bearer == ConfigImportV2.AuthDecision(kind: .bearer, username: "", secret: "tok"))

        // Unknown kind, missing secret, and no block at
        // all all mean: import without auth.
        #expect(ConfigImportV2.authDecision(for: WebConfigAuth(
            kind: "digest", username: "u", password: "pw", token: nil)) == nil)
        #expect(ConfigImportV2.authDecision(for: WebConfigAuth(
            kind: "basic", username: "u", password: "", token: nil)) == nil)
        #expect(ConfigImportV2.authDecision(for: WebConfigAuth(
            kind: "basic", username: "u", password: nil, token: nil)) == nil)
        #expect(ConfigImportV2.authDecision(for: nil) == nil)
    }

    // MARK: - Import

    @Test func importAddsSkipsAndClassifies() throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        let existing = PlaylistV2(slug: "panel", name: "Panel", url: "https://panel.example/get.php", kind: .both)
        context.insert(existing)
        try context.save()

        let config = try decode("""
        {
          "version": 2,
          "playlists": [
            {"id": "panel", "name": "Panel Again", "url": "https://panel.example/get.php", "kind": "both"},
            {"id": "fresh", "name": "Fresh", "url": "https://fresh.example/list.m3u", "kind": "live",
             "auth": {"kind": "basic", "username": "u", "password": "pw"}}
          ],
          "onDemandSources": [
            {"id": "vod-fresh", "type": "m3u", "name": "Fresh VOD", "playlistId": "fresh"},
            {"id": "ia-feature", "type": "archive_collection", "name": "IA Feature",
             "mediaType": "movies", "licenseFilter": "none", "collection": "feature_films", "kind": "feature"},
            {"id": "mystery", "type": "carrier_pigeon", "name": "Nope"}
          ]
        }
        """)

        let summary = ConfigImportV2.importConfig(
            config,
            existingPlaylists: [existing], existingSources: [],
            context: context)

        #expect(summary.playlistsAdded == 1)
        #expect(summary.credentialsMoved == 1)
        #expect(summary.sourcesAdded == 1)
        #expect(summary.sourcesUpdated == 0)
        #expect(summary.fileHadNoSources == false)

        let playlists = try context.fetch(FetchDescriptor<PlaylistV2>())
        #expect(playlists.count == 2)
        let fresh = playlists.first { $0.slug == "fresh" }
        #expect(fresh?.authKind == .basic)
        #expect(fresh?.authUsername == "u")
        // The secret went to the Keychain, never the row:
        // the row carries kind + username only (there is
        // no secret field on PlaylistV2 at all — B.8.2).

        let sources = try context.fetch(FetchDescriptor<OnDemandSourceV2>())
        #expect(sources.count == 1)
        #expect(sources.first?.id == "ia-feature")
        #expect(sources.first?.collection == "feature_films")
    }

    @Test func reimportUpdatesConfigButKeepsToggleAndStamps() throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        let source = OnDemandSourceV2(
            id: "ia-feature", type: .archive_collection, name: "Old Name",
            isEnabled: false, collection: "feature_films")
        let stamp = Date(timeIntervalSince1970: 12345)
        source.lastFetchedAt = stamp
        context.insert(source)
        try context.save()

        let config = try decode("""
        {
          "version": 2,
          "playlists": [],
          "onDemandSources": [
            {"id": "ia-feature", "type": "archive_collection", "name": "New Name",
             "enabled": true, "mediaType": "movies", "licenseFilter": "publicdomain",
             "licenseFilterQuery": "licenseurl:*publicdomain*",
             "collection": "feature_films", "kind": "feature"}
          ]
        }
        """)

        let summary = ConfigImportV2.importConfig(
            config, existingPlaylists: [], existingSources: [source], context: context)

        #expect(summary.sourcesAdded == 0)
        #expect(summary.sourcesUpdated == 1)
        #expect(source.name == "New Name")
        #expect(source.licenseFilter == "publicdomain")
        // The user's own state survives a re-import.
        #expect(source.isEnabled == false)
        #expect(source.lastFetchedAt == stamp)
    }

    @Test func summaryMessageComposition() {
        var summary = ConfigImportV2.Summary()
        #expect(summary.message == "Nothing new to import — those playlists are already added.")
        summary.playlistsAdded = 2
        summary.credentialsMoved = 1
        summary.sourcesAdded = 3
        #expect(summary.message.contains("Imported 2 playlists"))
        #expect(summary.message.contains("credentials moved to the Keychain"))
        #expect(summary.message.contains("3 On Demand sources"))
        summary.fileHadNoSources = true
        #expect(summary.message.contains("no On Demand sources in it"))
    }

    // MARK: - Export + round trip

    @Test func exportBuildsEffectiveTogglesAndAuthFlags() throws {
        let live = PlaylistV2(slug: "live-1", name: "Live", url: "https://l.example/m.m3u", kind: .live)
        let vod = PlaylistV2(slug: "vod-1", name: "VOD", url: "https://v.example/m.m3u", kind: .vod,
                             authKind: .bearer, authUsername: "")
        let profile = ViewingProfileV2(name: "P")
        var settings = ProfileSettings()
        settings.sourceEnabled = ["vod-1": false]
        profile.settings = settings
        let source = OnDemandSourceV2(
            id: "nasa", type: .archive_api, name: "NASA", isEnabled: true,
            mediaType: "video", licenseFilter: "publicdomain",
            apiBaseUrl: "https://images-api.nasa.gov/search")
        source.setSeedQueries(["Apollo 11"])

        let result = ConfigExportV2.build(
            playlists: [live, vod], sources: [source], profile: profile)

        #expect(result.playlistCount == 2)
        #expect(result.authFlaggedCount == 1)
        // The VOD playlist synthesises an m3u source entry,
        // plus the stored NASA row.
        #expect(result.sourceCount == 2)

        let decoded = try decode(String(decoding: result.data, as: UTF8.self))
        #expect(decoded.playlists.count == 2)
        let exportedVod = decoded.playlists.first { $0.id == "vod-1" }
        // The profile map wins over the row's own switch.
        #expect(exportedVod?.enabled == false)
        // Auth is a flag: kind present, no secret anywhere.
        #expect(exportedVod?.auth?.kind == "bearer")
        #expect(exportedVod?.auth?.password == nil)
        #expect(exportedVod?.auth?.token == nil)
        let nasa = (decoded.onDemandSources ?? []).first { $0.id == "nasa" }
        #expect(nasa?.seedQueries == ["Apollo 11"])
        let m3u = (decoded.onDemandSources ?? []).first { $0.id == "vod-vod-1" }
        #expect(m3u?.type == "m3u")
        #expect(m3u?.playlistId == "vod-1")
    }

    @Test func exportImportRoundTripRestoresRows() throws {
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        let vod = PlaylistV2(slug: "vod-1", name: "VOD", url: "https://v.example/m.m3u", kind: .vod,
                             country: "US", authKind: .basic, authUsername: "u")
        let source = OnDemandSourceV2(
            id: "ia-docs", type: .archive_collection, name: "Docs",
            mediaType: "movies", licenseFilter: "publicdomain",
            licenseFilterQuery: "licenseurl:*publicdomain*",
            collection: "prelinger", kind: "docs")
        context.insert(vod)
        context.insert(source)
        try context.save()

        let exported = ConfigExportV2.build(playlists: [vod], sources: [source], profile: nil)
        let config = try decode(String(decoding: exported.data, as: UTF8.self))

        let empty = try RebuildSchema.makeContainer(inMemory: true)
        let emptyContext = ModelContext(empty)
        let summary = ConfigImportV2.importConfig(
            config, existingPlaylists: [], existingSources: [], context: emptyContext)

        #expect(summary.playlistsAdded == 1)
        #expect(summary.sourcesAdded == 1)
        // No credentials move on a round trip: the export
        // carried only the auth KIND flag, which is not an
        // auth block.
        #expect(summary.credentialsMoved == 0)
        let restored = try emptyContext.fetch(FetchDescriptor<PlaylistV2>())
        #expect(restored.first?.slug == "vod-1")
        // Spelled out: `== .none` on the optional chain
        // resolves to Optional.none (nil), so this asserted
        // the row was MISSING and failed on a correct row.
        #expect(restored.first?.authKind == PlaylistAuthKind.none)
        let restoredSources = try emptyContext.fetch(FetchDescriptor<OnDemandSourceV2>())
        #expect(restoredSources.first?.collection == "prelinger")
    }
}
