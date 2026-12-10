// SetupCopyServiceTests.swift
//
// Milestone 10 (docs/REBUILD.md B.6): the one-time
// setup-data copy, pinned against a fixture legacy
// store built with raw SQL in the exact Core Data
// layout (Z<ENTITY> tables, Z<FIELD> columns, dates
// as seconds since 2001-01-01):
//
//   - all four setup entities copy field-by-field —
//     playlists, On Demand sources, viewing profiles,
//     watch-provider prefs — and fetch bookkeeping
//     does NOT copy (rows start never-fetched);
//   - the collision rule: an existing v2 row always
//     wins; the copy only fills gaps and never
//     modifies a row that is already there;
//   - the durable marker makes the second run a
//     no-op, and the legacy store file is removed
//     after a successful copy;
//   - no legacy store at all is a clean no-op that
//     still marks the copy done;
//   - an unreadable store copies nothing, sets no
//     marker, and leaves the copy retryable;
//   - rows missing their unique key are skipped and
//     counted, never fatal.

import Foundation
import SwiftData
import Testing
import SQLite3
@testable import iptv_ios

@Suite(.serialized)
struct SetupCopyServiceTests {

    // MARK: Fixture plumbing

    /// Build a legacy store file with the given SQL
    /// statements executed in order, in a fresh temp
    /// directory. Returns the store URL.
    private func makeLegacyStore(_ statements: [String]) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("setup-copy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("default.store")
        var db: OpaquePointer?
        guard sqlite3_open(url.path, &db) == SQLITE_OK, let db else {
            throw NSError(domain: "SetupCopyFixture", code: 1)
        }
        defer { sqlite3_close(db) }
        for statement in statements {
            guard sqlite3_exec(db, statement, nil, nil, nil) == SQLITE_OK else {
                throw NSError(domain: "SetupCopyFixture", code: 2)
            }
        }
        return url
    }

    private func makeDefaults() -> UserDefaults {
        let suite = "setup-copy-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    private static let playlistTable = """
        CREATE TABLE ZUSERPLAYLIST (
          Z_PK INTEGER PRIMARY KEY, Z_ENT INTEGER, Z_OPT INTEGER,
          ZSLUG VARCHAR, ZNAME VARCHAR, ZURL VARCHAR, ZKINDRAW VARCHAR,
          ZISENABLED INTEGER, ZCOUNTRY VARCHAR, ZCATEGORY VARCHAR,
          ZEPGURL VARCHAR, ZEPGLABEL VARCHAR, ZAUTHKINDRAW VARCHAR,
          ZAUTHUSERNAME VARCHAR, ZVPNONLY INTEGER, ZCREATEDAT TIMESTAMP,
          ZLASTFETCHEDAT TIMESTAMP, ZLASTFETCHERROR VARCHAR,
          ZEPGLASTFETCHEDAT TIMESTAMP, ZEPGLASTFETCHERROR VARCHAR)
        """

    private static let onDemandTable = """
        CREATE TABLE ZONDEMANDSOURCE (
          Z_PK INTEGER PRIMARY KEY, Z_ENT INTEGER, Z_OPT INTEGER,
          ZID VARCHAR, ZTYPERAW VARCHAR, ZNAME VARCHAR, ZISENABLED INTEGER,
          ZMEDIATYPE VARCHAR, ZLICENSEFILTER VARCHAR,
          ZLICENSEFILTERQUERY VARCHAR, ZNOTES VARCHAR, ZPLAYLISTID VARCHAR,
          ZCOLLECTION VARCHAR, ZKIND VARCHAR, ZAPIBASEURL VARCHAR,
          ZSEEDQUERIESJSON VARCHAR, ZCREATEDAT TIMESTAMP,
          ZLASTFETCHEDAT TIMESTAMP, ZLASTFETCHERROR VARCHAR)
        """

    private static let profileTable = """
        CREATE TABLE ZVIEWINGPROFILE (
          Z_PK INTEGER PRIMARY KEY, Z_ENT INTEGER, Z_OPT INTEGER,
          ZID VARCHAR, ZNAME VARCHAR, ZCREATEDAT TIMESTAMP,
          ZSETTINGSJSON VARCHAR)
        """

    private static let providerPrefTable = """
        CREATE TABLE ZWATCHPROVIDERPREF (
          Z_PK INTEGER PRIMARY KEY, Z_ENT INTEGER, Z_OPT INTEGER,
          ZPROVIDERID INTEGER, ZNAME VARCHAR, ZISENABLED INTEGER,
          ZLASTSEENCATEGORY VARCHAR)
        """

    private static let stamp: Double = 786_000_000

    // MARK: The full copy

    @Test func copiesAllFourEntitiesFieldByField() async throws {
        let legacyURL = try makeLegacyStore([
            Self.playlistTable, Self.onDemandTable,
            Self.profileTable, Self.providerPrefTable,
            """
            INSERT INTO ZUSERPLAYLIST
              (ZSLUG, ZNAME, ZURL, ZKINDRAW, ZISENABLED, ZCOUNTRY,
               ZCATEGORY, ZEPGURL, ZEPGLABEL, ZAUTHKINDRAW, ZAUTHUSERNAME,
               ZVPNONLY, ZCREATEDAT, ZLASTFETCHEDAT, ZLASTFETCHERROR,
               ZEPGLASTFETCHEDAT, ZEPGLASTFETCHERROR)
            VALUES
              ('user-main', 'Main List', 'https://example.com/list.m3u',
               'both', 1, 'US', 'News', 'https://example.com/epg.xml',
               'Main EPG', 'basic', 'eric', 1, \(Self.stamp),
               \(Self.stamp), 'old error', \(Self.stamp), 'old epg error')
            """,
            """
            INSERT INTO ZONDEMANDSOURCE
              (ZID, ZTYPERAW, ZNAME, ZISENABLED, ZMEDIATYPE,
               ZLICENSEFILTER, ZLICENSEFILTERQUERY, ZNOTES, ZPLAYLISTID,
               ZCOLLECTION, ZKIND, ZAPIBASEURL, ZSEEDQUERIESJSON,
               ZCREATEDAT, ZLASTFETCHEDAT, ZLASTFETCHERROR)
            VALUES
              ('ia-feature', 'archive_collection', 'Feature Films', 0,
               'movies', 'publicdomain', 'license:pd', 'a note', NULL,
               'feature_films', 'feature', NULL, '["noir","western"]',
               \(Self.stamp), \(Self.stamp), 'old error')
            """,
            """
            INSERT INTO ZVIEWINGPROFILE
              (ZID, ZNAME, ZCREATEDAT, ZSETTINGSJSON)
            VALUES
              ('profile-1', 'Family', \(Self.stamp),
               '{"sourceEnabled":{"user-main":true}}')
            """,
            """
            INSERT INTO ZWATCHPROVIDERPREF
              (ZPROVIDERID, ZNAME, ZISENABLED, ZLASTSEENCATEGORY)
            VALUES (8, 'Netflix', 0, 'Subscription'), (212, 'Hoopla', 1, 'Free')
            """,
        ])
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let defaults = makeDefaults()
        let service = SetupCopyService(
            container: container, legacyStoreURL: legacyURL, defaults: defaults)

        let report = await service.copyIfNeeded()

        #expect(!report.ranOnMainThread)
        #expect(!report.alreadyDone)
        #expect(report.legacyStoreFound)
        #expect(!report.failed)
        #expect(report.playlistsInserted == 1)
        #expect(report.onDemandSourcesInserted == 1)
        #expect(report.profilesInserted == 1)
        #expect(report.providerPrefsInserted == 2)
        #expect(report.rowsSkippedMalformed == 0)
        #expect(report.legacyStoreRemoved)
        #expect(!FileManager.default.fileExists(atPath: legacyURL.path))
        #expect(defaults.bool(forKey: SetupCopyService.doneKey))

        let context = ModelContext(container)
        let playlists = try context.fetch(FetchDescriptor<PlaylistV2>())
        let playlist = try #require(playlists.first)
        #expect(playlist.slug == "user-main")
        #expect(playlist.name == "Main List")
        #expect(playlist.url == "https://example.com/list.m3u")
        #expect(playlist.kind == .both)
        #expect(playlist.isEnabled)
        #expect(playlist.country == "US")
        #expect(playlist.category == "News")
        #expect(playlist.epgURL == "https://example.com/epg.xml")
        #expect(playlist.epgLabel == "Main EPG")
        #expect(playlist.authKind == .basic)
        #expect(playlist.authUsername == "eric")
        #expect(playlist.vpnOnly)
        #expect(playlist.createdAt
            == Date(timeIntervalSinceReferenceDate: Self.stamp))
        // Bookkeeping does not copy.
        #expect(playlist.lastFetchedAt == nil)
        #expect(playlist.lastFetchError == nil)
        #expect(playlist.epgLastFetchedAt == nil)
        #expect(playlist.epgLastFetchError == nil)

        let sources = try context.fetch(FetchDescriptor<OnDemandSourceV2>())
        let source = try #require(sources.first)
        #expect(source.id == "ia-feature")
        #expect(source.type == .archive_collection)
        #expect(source.name == "Feature Films")
        #expect(!source.isEnabled)
        #expect(source.mediaType == "movies")
        #expect(source.licenseFilter == "publicdomain")
        #expect(source.licenseFilterQuery == "license:pd")
        #expect(source.notes == "a note")
        #expect(source.collection == "feature_films")
        #expect(source.kind == "feature")
        #expect(source.seedQueries == ["noir", "western"])
        #expect(source.lastFetchedAt == nil)
        #expect(source.lastFetchError == nil)

        let profiles = try context.fetch(FetchDescriptor<ViewingProfileV2>())
        let profile = try #require(profiles.first)
        #expect(profile.id == "profile-1")
        #expect(profile.name == "Family")
        #expect(profile.settingsJSON
            == "{\"sourceEnabled\":{\"user-main\":true}}")

        let prefs = try context.fetch(FetchDescriptor<WatchProviderPrefV2>())
        #expect(prefs.count == 2)
        let netflix = try #require(prefs.first { $0.providerId == 8 })
        #expect(netflix.name == "Netflix")
        #expect(!netflix.isEnabled)
        #expect(netflix.lastSeenCategory == "Subscription")
    }

    // MARK: The collision rule

    @Test func existingV2RowsAlwaysWin() async throws {
        let legacyURL = try makeLegacyStore([
            Self.playlistTable,
            """
            INSERT INTO ZUSERPLAYLIST (ZSLUG, ZNAME, ZURL, ZKINDRAW,
                                       ZISENABLED, ZCREATEDAT)
            VALUES ('user-main', 'Legacy Name', 'https://example.com/old.m3u',
                    'live', 1, \(Self.stamp)),
                   ('user-other', 'Other List', 'https://example.com/other.m3u',
                    'vod', 0, \(Self.stamp))
            """,
        ])
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let context = ModelContext(container)
        context.insert(PlaylistV2(
            slug: "user-main", name: "My Edited Name",
            url: "https://example.com/new.m3u", kind: .live))
        try context.save()

        let service = SetupCopyService(
            container: container, legacyStoreURL: legacyURL,
            defaults: makeDefaults())
        let report = await service.copyIfNeeded()

        #expect(report.playlistsInserted == 1)
        #expect(report.playlistsSkippedExisting == 1)

        let playlists = try context.fetch(FetchDescriptor<PlaylistV2>())
        #expect(playlists.count == 2)
        let kept = try #require(playlists.first { $0.slug == "user-main" })
        #expect(kept.name == "My Edited Name")
        #expect(kept.url == "https://example.com/new.m3u")
        let copied = try #require(playlists.first { $0.slug == "user-other" })
        #expect(copied.name == "Other List")
        #expect(copied.kind == .vod)
        #expect(!copied.isEnabled)
    }

    // MARK: Once-only and interruption behaviour

    @Test func secondRunIsANoOp() async throws {
        let legacyURL = try makeLegacyStore([
            Self.playlistTable,
            """
            INSERT INTO ZUSERPLAYLIST (ZSLUG, ZNAME, ZURL, ZKINDRAW,
                                       ZISENABLED, ZCREATEDAT)
            VALUES ('user-main', 'Main', 'https://example.com/l.m3u',
                    'live', 1, \(Self.stamp))
            """,
        ])
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let defaults = makeDefaults()
        let service = SetupCopyService(
            container: container, legacyStoreURL: legacyURL, defaults: defaults)

        let first = await service.copyIfNeeded()
        #expect(first.playlistsInserted == 1)

        let second = await service.copyIfNeeded()
        #expect(second.alreadyDone)
        #expect(second.playlistsInserted == 0)

        let context = ModelContext(container)
        let count = try context.fetchCount(FetchDescriptor<PlaylistV2>())
        #expect(count == 1)
    }

    @Test func noLegacyStoreMarksDoneWithoutCopying() async throws {
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent("setup-copy-\(UUID().uuidString)")
            .appendingPathComponent("default.store")
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let defaults = makeDefaults()
        let service = SetupCopyService(
            container: container, legacyStoreURL: missing, defaults: defaults)

        let report = await service.copyIfNeeded()
        #expect(!report.legacyStoreFound)
        #expect(!report.failed)
        #expect(report.playlistsInserted == 0)
        #expect(defaults.bool(forKey: SetupCopyService.doneKey))

        let again = await service.copyIfNeeded()
        #expect(again.alreadyDone)
    }

    @Test func unreadableStoreCopiesNothingAndStaysRetryable() async throws {
        // A directory where the store file should be:
        // present, but not a readable database.
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("setup-copy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let defaults = makeDefaults()
        let service = SetupCopyService(
            container: container, legacyStoreURL: directory, defaults: defaults)

        let report = await service.copyIfNeeded()
        #expect(report.legacyStoreFound)
        #expect(report.failed)
        #expect(report.playlistsInserted == 0)
        #expect(!defaults.bool(forKey: SetupCopyService.doneKey))
    }

    @Test func rowsMissingTheirKeyAreSkippedAndCounted() async throws {
        let legacyURL = try makeLegacyStore([
            Self.playlistTable, Self.providerPrefTable,
            """
            INSERT INTO ZUSERPLAYLIST (ZSLUG, ZNAME, ZURL, ZKINDRAW,
                                       ZISENABLED, ZCREATEDAT)
            VALUES (NULL, 'No Slug', 'https://example.com/x.m3u',
                    'live', 1, \(Self.stamp)),
                   ('user-ok', 'Fine', 'https://example.com/y.m3u',
                    'live', 1, \(Self.stamp))
            """,
            """
            INSERT INTO ZWATCHPROVIDERPREF
              (ZPROVIDERID, ZNAME, ZISENABLED, ZLASTSEENCATEGORY)
            VALUES (NULL, 'No Id', 1, 'Free'), (99, 'Kanopy', 1, 'Free')
            """,
        ])
        let container = try RebuildSchema.makeContainer(inMemory: true)
        let service = SetupCopyService(
            container: container, legacyStoreURL: legacyURL,
            defaults: makeDefaults())

        let report = await service.copyIfNeeded()
        #expect(!report.failed)
        #expect(report.playlistsInserted == 1)
        #expect(report.providerPrefsInserted == 1)
        #expect(report.rowsSkippedMalformed == 2)
    }
}
