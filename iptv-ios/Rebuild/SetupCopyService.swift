// SetupCopyService.swift
//
// Milestone 10 (docs/REBUILD.md B.6): the one-time
// setup-data copy. At the first v2 launch after the
// cutover, the user's SETUP data is copied from the
// v1 store into the v2 store — playlists, On Demand
// sources, viewing profiles, and watch-provider
// preferences, the four config entities whose v2
// shapes deliberately mirror v1's fields 1:1.
// Catalog and activity data do NOT copy: channels,
// films, and programmes re-import on first load, and
// favourites, resume positions, and recently-watched
// start fresh (B.6, Eric's calls Dec 8, 2026).
//
// How the legacy store is read: by the time this runs
// in a shipped build, the v1 SwiftData model classes
// no longer exist in the binary (M10 deletes them in
// the same release), so the copy cannot open the v1
// store through SwiftData. It reads the store FILE
// directly, read-only, through SQLite3 — the v1 store
// is a Core Data SQLite database (tables Z<ENTITY>,
// columns Z<FIELD>, dates as seconds since
// 2001-01-01). Table and column names are matched by
// normalisation (strip the Z prefix, uppercase, drop
// non-alphanumerics), so the reader tolerates the
// exact capitalisation Core Data chose. Anything
// missing — the file, a table, a column — degrades to
// "nothing to copy for that entity", never a crash:
// this runs on the launch path of an app whose owner
// just wants their sources back. (This mechanism is
// recorded as an M10 amendment to B.6, whose text
// says "read-only against the v1 models"; the copy's
// guarantees — setup only, field-by-field, secrets
// never through a store — are unchanged.)
//
// The collision rule (B.6 is silent; the conservative
// reading, recorded in the M10 note): a v2 row the
// user has since created or edited ALWAYS wins. The
// copy inserts only rows whose unique key (playlist
// slug, source id, profile id, provider id) is absent
// from the v2 store, and never modifies an existing
// row. Combined with the durable done marker, that
// makes the copy idempotent under interruption: the
// marker is set only after the inserts save, so an
// interrupted copy retries whole on the next launch
// and the retry can only fill gaps.
//
// Fetch bookkeeping does not copy. B.6 says so
// explicitly for playlists ("never fetched"); for On
// Demand sources B.6 is silent, and the same reading
// is taken (also recorded): the stamps describe a
// catalog that does not exist in the v2 store, so
// carrying them would mark sources loaded that have
// no films. Copied rows start never-fetched and load
// through the ordinary paths.
//
// Secrets never move through this service: no
// credential material is read or written here.
// Playlist auth KIND and username copy (they are
// ordinary row fields, as in v1); the secrets
// themselves stay in the Keychain, whose identifiers
// v1 and v2 share verbatim (service
// com.codercooke.iptv-ios, playlist secrets at
// playlist-auth-<slug>, TMDB key at tmdb-api-key), so
// a copied playlist's saved sign-in simply works.
// Settings need no copy: UserDefaults persist across
// the store swap and the iCloud-KV subset is
// store-independent.
//
// After a successful copy the legacy store file is
// removed (B.6's end state: the v1 store file goes
// once the copy has run). Removal failure is reported
// but not fatal — the marker already prevents a
// re-copy.

import Foundation
import SwiftData
import SQLite3

/// What one copy pass did — per entity, inserted vs
/// already-present, so the outcome is never a silent
/// aggregate.
struct SetupCopyReportV2: Equatable, Sendable {
    /// The durable marker was already set: this pass
    /// did nothing (a leftover store file, if any, is
    /// still cleaned up).
    var alreadyDone: Bool = false
    /// A legacy store file existed at the expected
    /// location.
    var legacyStoreFound: Bool = false
    /// The store existed but could not be read, or the
    /// save failed: nothing was copied and the marker
    /// was NOT set, so the next launch retries.
    var failed: Bool = false
    var playlistsInserted: Int = 0
    var playlistsSkippedExisting: Int = 0
    var onDemandSourcesInserted: Int = 0
    var onDemandSourcesSkippedExisting: Int = 0
    var profilesInserted: Int = 0
    var profilesSkippedExisting: Int = 0
    var providerPrefsInserted: Int = 0
    var providerPrefsSkippedExisting: Int = 0
    /// Legacy rows skipped because a required field
    /// (the unique key, or a playlist's name / URL) was
    /// missing — counted, never silently dropped.
    var rowsSkippedMalformed: Int = 0
    /// The legacy store file was removed after the
    /// copy (or was already gone).
    var legacyStoreRemoved: Bool = false
    var ranOnMainThread: Bool = false
}

/// One scalar cell from the legacy store.
private enum LegacyScalar {
    case int(Int64)
    case real(Double)
    case text(String)
    case null
}

/// The legacy store, read whole into values: tables
/// keyed by normalised entity name, rows as
/// normalised-field-name → scalar dictionaries. The
/// four config tables are user-scale, so a whole read
/// is the honest shape (the same reasoning as B.1's
/// justified blobs).
private struct LegacyStoreSnapshot {
    var tables: [String: [[String: LegacyScalar]]] = [:]

    func rows(forEntity entity: String) -> [[String: LegacyScalar]] {
        tables[SetupCopyNaming.normalised(entity)] ?? []
    }
}

private enum SetupCopyNaming {
    /// "ZUSERPLAYLIST" → "USERPLAYLIST";
    /// "UserPlaylist" → "USERPLAYLIST";
    /// "ZEPGURL" → "EPGURL"; "epgURL" → "EPGURL".
    static func normalised(_ name: String) -> String {
        var value = name
        if value.hasPrefix("Z") || value.hasPrefix("z") {
            value = String(value.dropFirst())
        }
        return value.uppercased().filter { $0.isLetter || $0.isNumber }
    }
}

private enum LegacyStoreReader {
    /// Read the store at `url` read-only. Returns nil
    /// when the file cannot be opened as a database at
    /// all; a readable database with missing tables
    /// yields a snapshot with fewer (or no) tables.
    static func read(url: URL) -> LegacyStoreSnapshot? {
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY
        guard sqlite3_open_v2(url.path, &db, flags, nil) == SQLITE_OK,
              let db else {
            if let db { sqlite3_close(db) }
            return nil
        }
        defer { sqlite3_close(db) }

        var snapshot = LegacyStoreSnapshot()
        for table in tableNames(db: db) {
            let entity = SetupCopyNaming.normalised(table)
            guard ["USERPLAYLIST", "ONDEMANDSOURCE",
                   "VIEWINGPROFILE", "WATCHPROVIDERPREF"]
                .contains(entity) else { continue }
            snapshot.tables[entity] = readRows(db: db, table: table)
        }
        return snapshot
    }

    private static func tableNames(db: OpaquePointer) -> [String] {
        var names: [String] = []
        var statement: OpaquePointer?
        let sql = "SELECT name FROM sqlite_master WHERE type = 'table'"
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else { return names }
        defer { sqlite3_finalize(statement) }
        while sqlite3_step(statement) == SQLITE_ROW {
            if let text = sqlite3_column_text(statement, 0) {
                names.append(String(cString: text))
            }
        }
        return names
    }

    private static func readRows(db: OpaquePointer, table: String) -> [[String: LegacyScalar]] {
        let columns = columnNames(db: db, table: table)
        guard !columns.isEmpty else { return [] }
        var statement: OpaquePointer?
        let escaped = table.replacingOccurrences(of: "\"", with: "\"\"")
        let sql = "SELECT * FROM \"\(escaped)\""
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else { return [] }
        defer { sqlite3_finalize(statement) }

        var rows: [[String: LegacyScalar]] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            var row: [String: LegacyScalar] = [:]
            for (index, column) in columns.enumerated() {
                let key = SetupCopyNaming.normalised(column)
                switch sqlite3_column_type(statement, Int32(index)) {
                case SQLITE_INTEGER:
                    row[key] = .int(sqlite3_column_int64(statement, Int32(index)))
                case SQLITE_FLOAT:
                    row[key] = .real(sqlite3_column_double(statement, Int32(index)))
                case SQLITE_TEXT:
                    if let text = sqlite3_column_text(statement, Int32(index)) {
                        row[key] = .text(String(cString: text))
                    } else {
                        row[key] = .null
                    }
                default:
                    row[key] = .null
                }
            }
            rows.append(row)
        }
        return rows
    }

    private static func columnNames(db: OpaquePointer, table: String) -> [String] {
        var names: [String] = []
        var statement: OpaquePointer?
        let escaped = table.replacingOccurrences(of: "\"", with: "\"\"")
        let sql = "PRAGMA table_info(\"\(escaped)\")"
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else { return names }
        defer { sqlite3_finalize(statement) }
        while sqlite3_step(statement) == SQLITE_ROW {
            if let text = sqlite3_column_text(statement, 1) {
                names.append(String(cString: text))
            }
        }
        return names
    }
}

// MARK: - Row field access

private extension Dictionary where Key == String, Value == LegacyScalar {
    func string(_ field: String) -> String? {
        if case .text(let value)? = self[SetupCopyNaming.normalised(field)] {
            return value
        }
        return nil
    }

    func string(_ field: String, fallback: String) -> String {
        string(field) ?? fallback
    }

    func bool(_ field: String, fallback: Bool) -> Bool {
        if case .int(let value)? = self[SetupCopyNaming.normalised(field)] {
            return value != 0
        }
        return fallback
    }

    func int(_ field: String) -> Int? {
        if case .int(let value)? = self[SetupCopyNaming.normalised(field)] {
            return Int(value)
        }
        return nil
    }

    func date(_ field: String) -> Date? {
        switch self[SetupCopyNaming.normalised(field)] {
        case .real(let seconds)?:
            return Date(timeIntervalSinceReferenceDate: seconds)
        case .int(let seconds)?:
            return Date(timeIntervalSinceReferenceDate: Double(seconds))
        default:
            return nil
        }
    }
}

// MARK: - The service

actor SetupCopyService {
    /// The durable once-only marker. A plain
    /// UserDefaults key owned by this service — NOT an
    /// AppSettingsKey case, so it never enters the
    /// settings surface or the iCloud-KV sync payload.
    static let doneKey = "iptv.rebuild.setupCopyDone.v1"

    private let container: ModelContainer
    private let legacyStoreURL: URL?
    private let defaults: UserDefaults
    let probe = ExecutorProbe()

    init(container: ModelContainer,
         legacyStoreURL: URL? = SetupCopyService.defaultLegacyStoreURL(),
         defaults: UserDefaults = .standard) {
        self.container = container
        self.legacyStoreURL = legacyStoreURL
        self.defaults = defaults
    }

    /// Where the v1 store lives: the unnamed
    /// ModelConfiguration v1's app entry used puts the
    /// store at Application Support/default.store in
    /// the app's own sandbox (the TV app reads its own
    /// sandbox's file — the TV's setup is its own, as
    /// it always was).
    static func defaultLegacyStoreURL() -> URL? {
        FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent("default.store")
    }

    /// Run the copy if it has never completed. Safe to
    /// call on every launch: after the first success it
    /// is a marker check (plus leftover-file cleanup).
    func copyIfNeeded() async -> SetupCopyReportV2 {
        probe.record()
        var report = SetupCopyReportV2(
            ranOnMainThread: probe.lastRunOnMainThread ?? false)

        if defaults.bool(forKey: Self.doneKey) {
            report.alreadyDone = true
            report.legacyStoreRemoved = removeLegacyStoreIfPresent()
            return report
        }

        guard let url = legacyStoreURL,
              FileManager.default.fileExists(atPath: url.path) else {
            // No legacy store: a fresh install (or the
            // file already went). The v1 layer is gone
            // from this binary, so no store can appear
            // later — the copy is done by definition.
            defaults.set(true, forKey: Self.doneKey)
            report.legacyStoreRemoved = true
            return report
        }
        report.legacyStoreFound = true

        guard let snapshot = LegacyStoreReader.read(url: url) else {
            // Present but unreadable: copy nothing, set
            // no marker, retry next launch.
            report.failed = true
            return report
        }

        let context = ModelContext(container)
        copyPlaylists(from: snapshot, into: context, report: &report)
        copyOnDemandSources(from: snapshot, into: context, report: &report)
        copyProfiles(from: snapshot, into: context, report: &report)
        copyProviderPrefs(from: snapshot, into: context, report: &report)

        do {
            try context.save()
        } catch {
            context.rollback()
            var failed = SetupCopyReportV2(
                ranOnMainThread: report.ranOnMainThread)
            failed.legacyStoreFound = true
            failed.failed = true
            return failed
        }

        defaults.set(true, forKey: Self.doneKey)
        report.legacyStoreRemoved = removeLegacyStoreIfPresent()
        return report
    }

    // MARK: Per-entity copies (insert-missing only)

    private func copyPlaylists(from snapshot: LegacyStoreSnapshot,
                               into context: ModelContext,
                               report: inout SetupCopyReportV2) {
        let existing = Set(((try? context.fetch(
            FetchDescriptor<PlaylistV2>())) ?? []).map(\.slug))
        for row in snapshot.rows(forEntity: "UserPlaylist") {
            guard let slug = row.string("slug"), !slug.isEmpty,
                  let name = row.string("name"),
                  let url = row.string("url") else {
                report.rowsSkippedMalformed += 1
                continue
            }
            guard !existing.contains(slug) else {
                report.playlistsSkippedExisting += 1
                continue
            }
            let playlist = PlaylistV2(
                slug: slug,
                name: name,
                url: url,
                kind: PlaylistKind(rawValue: row.string("kindRaw", fallback: "")) ?? .live,
                isEnabled: row.bool("isEnabled", fallback: true),
                country: row.string("country", fallback: ""),
                category: row.string("category", fallback: ""),
                epgURL: row.string("epgURL", fallback: ""),
                epgLabel: row.string("epgLabel", fallback: ""),
                authKind: PlaylistAuthKind(rawValue: row.string("authKindRaw", fallback: "")) ?? .none,
                authUsername: row.string("authUsername", fallback: ""),
                vpnOnly: row.bool("vpnOnly", fallback: false),
                createdAt: row.date("createdAt") ?? Date())
            // Fetch bookkeeping deliberately NOT
            // copied: the row starts never-fetched
            // (B.6, explicit for playlists).
            context.insert(playlist)
            report.playlistsInserted += 1
        }
    }

    private func copyOnDemandSources(from snapshot: LegacyStoreSnapshot,
                                     into context: ModelContext,
                                     report: inout SetupCopyReportV2) {
        let existing = Set(((try? context.fetch(
            FetchDescriptor<OnDemandSourceV2>())) ?? []).map(\.id))
        for row in snapshot.rows(forEntity: "OnDemandSource") {
            guard let id = row.string("id"), !id.isEmpty,
                  let name = row.string("name") else {
                report.rowsSkippedMalformed += 1
                continue
            }
            guard !existing.contains(id) else {
                report.onDemandSourcesSkippedExisting += 1
                continue
            }
            let source = OnDemandSourceV2(
                id: id,
                type: OnDemandSourceType(rawValue: row.string("typeRaw", fallback: "")) ?? .archive_collection,
                name: name,
                isEnabled: row.bool("isEnabled", fallback: true),
                mediaType: row.string("mediaType", fallback: "movies"),
                licenseFilter: row.string("licenseFilter", fallback: "none"),
                licenseFilterQuery: row.string("licenseFilterQuery"),
                notes: row.string("notes", fallback: ""),
                playlistId: row.string("playlistId"),
                collection: row.string("collection"),
                kind: row.string("kind"),
                apiBaseUrl: row.string("apiBaseUrl"),
                seedQueriesJSON: row.string("seedQueriesJSON", fallback: ""),
                createdAt: row.date("createdAt") ?? Date())
            // Bookkeeping reset, as for playlists
            // (B.6 silent here; the conservative
            // reading — the stamps describe a catalog
            // the v2 store does not hold).
            context.insert(source)
            report.onDemandSourcesInserted += 1
        }
    }

    private func copyProfiles(from snapshot: LegacyStoreSnapshot,
                              into context: ModelContext,
                              report: inout SetupCopyReportV2) {
        let existing = Set(((try? context.fetch(
            FetchDescriptor<ViewingProfileV2>())) ?? []).map(\.id))
        for row in snapshot.rows(forEntity: "ViewingProfile") {
            guard let id = row.string("id"), !id.isEmpty,
                  let name = row.string("name") else {
                report.rowsSkippedMalformed += 1
                continue
            }
            guard !existing.contains(id) else {
                report.profilesSkippedExisting += 1
                continue
            }
            context.insert(ViewingProfileV2(
                id: id,
                name: name,
                createdAt: row.date("createdAt") ?? Date(),
                settingsJSON: row.string("settingsJSON", fallback: "")))
            report.profilesInserted += 1
        }
    }

    private func copyProviderPrefs(from snapshot: LegacyStoreSnapshot,
                                   into context: ModelContext,
                                   report: inout SetupCopyReportV2) {
        let existing = Set(((try? context.fetch(
            FetchDescriptor<WatchProviderPrefV2>())) ?? []).map(\.providerId))
        for row in snapshot.rows(forEntity: "WatchProviderPref") {
            guard let providerId = row.int("providerId") else {
                report.rowsSkippedMalformed += 1
                continue
            }
            guard !existing.contains(providerId) else {
                report.providerPrefsSkippedExisting += 1
                continue
            }
            context.insert(WatchProviderPrefV2(
                providerId: providerId,
                name: row.string("name", fallback: ""),
                isEnabled: row.bool("isEnabled", fallback: true),
                lastSeenCategory: row.string("lastSeenCategory", fallback: "")))
            report.providerPrefsInserted += 1
        }
    }

    // MARK: Legacy file cleanup

    /// Remove the legacy store and its SQLite
    /// sidecars. Returns true when nothing of the
    /// store remains afterwards (or never existed).
    private func removeLegacyStoreIfPresent() -> Bool {
        guard let url = legacyStoreURL else { return true }
        let manager = FileManager.default
        var allRemoved = true
        for suffix in ["", "-wal", "-shm"] {
            let path = url.path + suffix
            guard manager.fileExists(atPath: path) else { continue }
            do {
                try manager.removeItem(atPath: path)
            } catch {
                allRemoved = false
            }
        }
        return allRemoved
    }
}
