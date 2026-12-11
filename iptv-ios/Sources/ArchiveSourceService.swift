// ArchiveSourceService.swift
//
// Loads the Archive / API On Demand sources into the v2
// catalog — Milestone 6 of the rebuild (docs/REBUILD.md
// B.7, as amended in M6: Archive/API loading is part of
// source management).
//
// The fetch + parse half is v1's OnDemandSourceLoader,
// carried over rule for rule — same Internet Archive
// advancedsearch query (collection + mediatype + the
// config's own license clause + the playable-format
// ingest rule), same two-half search for a
// "publicdomain-or-unlicensed" source, same pickIaFile
// ranking, same NASA seed-query walk and ~medium-first
// MP4 pick, same per-load bounds (50 items per Archive
// collection, first 50 per NASA seed query, resolve
// batches of 8). Nothing about what loads, or in what
// order, changes.
//
// What changes is everything the traces indicted:
//   - v1's loader was @MainActor and merged into the
//     view's context; this is an actor (B.3.1) with a
//     probe on every result (B.3.2), single-flight per
//     source id (B.3.4).
//   - v1's already-stored check materialised EVERY film
//     into a [key: film] dictionary on the main context.
//     Here it is one indexed FilmSourceV2 fetch for this
//     source's records — a set of film keys, nothing else.
//   - The merge writes through M2's FilmIngestSession —
//     the one film writer — in its ADDITIVE form:
//     prepare + applyChunk, deliberately WITHOUT
//     finish(). finish() is the playlist-replace step
//     (drop what the new file no longer holds); v1's
//     Archive refresh never removed a source's stored
//     titles, and neither does this. Cross-source
//     duplicates are DedupeService's job, as designed.
//   - The caller hands the service a VALUE spec, never
//     the @Model row (v1's own rule: only Sendable values
//     cross into load work). The row's load stamps are
//     written by the service on its own context, success
//     or failure, so a failed load says so on the row
//     exactly as v1's did.

import Foundation
import SwiftData

/// One Archive / API source's load inputs, as values —
/// built by the caller from the OnDemandSourceV2 row on
/// its own context.
struct ArchiveSourceSpecV2: Sendable, Equatable {
    var id: String
    var type: OnDemandSourceType
    var name: String
    var mediaType: String
    var licenseFilter: String
    var licenseFilterQuery: String?
    var collection: String?
    var apiBaseUrl: String?
    var seedQueries: [String]

    init(_ source: OnDemandSourceV2) {
        id = source.id
        type = source.type
        name = source.name
        mediaType = source.mediaType
        licenseFilter = source.licenseFilter
        licenseFilterQuery = source.licenseFilterQuery
        collection = source.collection
        apiBaseUrl = source.apiBaseUrl
        seedQueries = source.seedQueries
    }

    init(id: String, type: OnDemandSourceType, name: String,
         mediaType: String = "movies", licenseFilter: String = "none",
         licenseFilterQuery: String? = nil, collection: String? = nil,
         apiBaseUrl: String? = nil, seedQueries: [String] = []) {
        self.id = id
        self.type = type
        self.name = name
        self.mediaType = mediaType
        self.licenseFilter = licenseFilter
        self.licenseFilterQuery = licenseFilterQuery
        self.collection = collection
        self.apiBaseUrl = apiBaseUrl
        self.seedQueries = seedQueries
    }

    /// The group label resolved films carry (v1:
    /// filmGroup is the source's name).
    var filmGroup: String { name }
}

/// The outcome of one source refresh: how many titles
/// were newly resolved on this run, and the B.3 probe.
struct ArchiveLoadResult: Equatable, Sendable {
    var resolvedCount: Int = 0
    var ranOnMainThread: Bool = false
}

actor ArchiveSourceService {
    private let container: ModelContainer
    let probe = ExecutorProbe()

    /// Single-flight per source id (B.3.4): a second
    /// refresh for a source already loading joins the
    /// in-flight run instead of starting a parallel one.
    private var inFlight: [String: Task<ArchiveLoadResult, Error>] = [:]

    /// Rows per Archive collection per load, and NASA
    /// items kept per seed query (v1's bounds, kept: a
    /// phone cannot ingest whole collections).
    static let archiveRowsPerLoad = 50
    static let nasaItemsPerSeedQuery = 50
    /// Metadata / asset-list fetches in flight at once.
    static let resolveBatchSize = 8

    init(container: ModelContainer) {
        self.container = container
    }

    // MARK: - Refresh

    /// Fetch one Archive / API source's titles and merge
    /// them into the v2 catalog. Returns the number of
    /// titles newly resolved on this run (0 when the page
    /// held nothing new). Throws on a network failure or
    /// when the source yields no playable title at all —
    /// the source row carries the failure either way (see
    /// stamp). `m3u` sources are not loaded here: they are
    /// playlists, and the GuideLoadRunner loads them.
    func refresh(spec: ArchiveSourceSpecV2) async throws -> ArchiveLoadResult {
        if let task = inFlight[spec.id] {
            return try await task.value
        }
        let task = Task { try await self.performRefresh(spec: spec) }
        inFlight[spec.id] = task
        defer { inFlight[spec.id] = nil }
        return try await task.value
    }

    private func performRefresh(spec: ArchiveSourceSpecV2) async throws -> ArchiveLoadResult {
        probe.record()
        do {
            let resolved: Int
            switch spec.type {
            case .m3u:
                resolved = 0
            case .archive_collection:
                resolved = try await refreshArchiveCollection(spec)
            case .archive_api:
                resolved = try await refreshArchiveAPI(spec)
            }
            if spec.type != .m3u {
                stamp(sourceId: spec.id, fetchedAt: Date(), error: nil)
            }
            return ArchiveLoadResult(
                resolvedCount: resolved,
                ranOnMainThread: probe.lastRunOnMainThread ?? true)
        } catch {
            stamp(sourceId: spec.id, fetchedAt: nil, error: error.localizedDescription)
            throw error
        }
    }

    /// Write one source row's load stamps on a fresh
    /// context (the row is user-scale, B.3.3). A nil
    /// fetchedAt leaves the previous stamp alone — a
    /// failed refresh must not make a loaded source look
    /// never-loaded.
    private func stamp(sourceId: String, fetchedAt: Date?, error: String?) {
        let context = ModelContext(container)
        let row = (try? context.fetch(FetchDescriptor<OnDemandSourceV2>(
            predicate: #Predicate { $0.id == sourceId })))?.first
        guard let row else { return }
        if let fetchedAt { row.lastFetchedAt = fetchedAt }
        row.lastFetchError = error
        try? context.save()
    }

    // MARK: - Already-stored check

    /// The film keys that already carry a resolved file
    /// from this source — one indexed fetch of the
    /// source's own FilmSourceV2 records. (v1 fetched
    /// every film in the catalog into a dictionary to
    /// answer this; the records answer it directly.)
    private func storedFilmKeys(sourceId: String) -> Set<String> {
        let context = ModelContext(container)
        let rows = (try? context.fetch(FetchDescriptor<FilmSourceV2>(
            predicate: #Predicate { $0.sourceSlug == sourceId }))) ?? []
        return Set(rows.map(\.filmKey))
    }

    // MARK: - Archive collections

    private func refreshArchiveCollection(_ spec: ArchiveSourceSpecV2) async throws -> Int {
        // A/V Geeks ("publicdomain-or-unlicensed") cannot
        // be one query: archive.org's Solr answers 0 to the
        // combined clause (verified live Dec 6, 2026), so
        // the two halves run as separate searches and
        // merge most-downloaded first (v1's rule, kept).
        let items: [IaSearchItemV2]
        if spec.licenseFilter == "publicdomain-or-unlicensed" {
            items = try await Self.fetchIAItemsPDOrUnlicensed(spec: spec, rows: Self.archiveRowsPerLoad)
        } else {
            items = try await Self.fetchIAItems(spec: spec, page: 0, rows: Self.archiveRowsPerLoad)
        }
        guard !items.isEmpty else { throw OnDemandSourceError.emptySource }
        let stored = storedFilmKeys(sourceId: spec.id)
        let pending = items.filter {
            !stored.contains(FilmParserV2.mergeKey(title: $0.title, year: $0.year))
        }
        var parsed: [ParsedFilmV2] = []
        for batch in Self.batches(pending, size: Self.resolveBatchSize) {
            let resolved = await withTaskGroup(of: ParsedFilmV2?.self) { taskGroup in
                for item in batch {
                    let sourceId = spec.id
                    let group = spec.filmGroup
                    taskGroup.addTask {
                        await Self.resolveIAFilm(item: item, sourceId: sourceId, group: group)
                    }
                }
                var out: [ParsedFilmV2] = []
                for await film in taskGroup {
                    if let film { out.append(film) }
                }
                return out
            }
            parsed.append(contentsOf: resolved)
        }
        if parsed.isEmpty {
            // Nothing new resolved. If the page's titles
            // were already stored, that is a successful
            // (if empty) refresh; if nothing was ever
            // stored, the source yielded no playable title.
            guard pending.count < items.count else {
                throw OnDemandSourceError.emptySource
            }
            return 0
        }
        try await applyAdditive(parsed, slug: spec.id)
        return parsed.count
    }

    // MARK: - NASA API

    private func refreshArchiveAPI(_ spec: ArchiveSourceSpecV2) async throws -> Int {
        guard let base = spec.apiBaseUrl, !base.isEmpty else {
            throw OnDemandSourceError.missingField("apiBaseUrl")
        }
        let stored = storedFilmKeys(sourceId: spec.id)
        var parsed: [ParsedFilmV2] = []
        var hadStored = false
        var firstError: Error?
        for query in spec.seedQueries {
            let items: [NasaSearchItemV2]
            do {
                items = try await Self.fetchNasaItems(
                    apiBaseUrl: base, seedQuery: query, page: 1, pageSize: 100)
            } catch {
                // One seed query failing must not lose the others.
                if firstError == nil { firstError = error }
                continue
            }
            let pending = Array(items.prefix(Self.nasaItemsPerSeedQuery)).filter { item in
                let storedAlready = stored.contains(
                    FilmParserV2.mergeKey(title: item.title, year: item.year))
                if storedAlready { hadStored = true }
                return !storedAlready
            }
            for batch in Self.batches(pending, size: Self.resolveBatchSize) {
                let resolved = await withTaskGroup(of: ParsedFilmV2?.self) { taskGroup in
                    for item in batch {
                        let sourceId = spec.id
                        let group = spec.filmGroup
                        taskGroup.addTask {
                            await Self.resolveNasaFilm(item: item, sourceId: sourceId, group: group)
                        }
                    }
                    var out: [ParsedFilmV2] = []
                    for await film in taskGroup {
                        if let film { out.append(film) }
                    }
                    return out
                }
                parsed.append(contentsOf: resolved)
            }
        }
        if parsed.isEmpty {
            if hadStored { return 0 }
            if let firstError { throw firstError }
            throw OnDemandSourceError.emptySource
        }
        try await applyAdditive(parsed, slug: spec.id)
        return parsed.count
    }

    // MARK: - The additive merge

    /// Apply resolved films through M2's FilmIngestSession
    /// in its additive form: prepare + applyChunk, NO
    /// finish() — see the file header for why finish (the
    /// playlist-replace step) must not run for an Archive
    /// refresh.
    private func applyAdditive(_ parsed: [ParsedFilmV2], slug: String) async throws {
        let session = FilmIngestSession(slug: slug, container: container)
        await session.prepare()
        try await session.applyChunk(parsed)
    }

    // MARK: - Fetch / resolve (v1's rules, ported)

    static func batches<T>(_ items: [T], size: Int) -> [[T]] {
        guard size > 0, !items.isEmpty else { return [] }
        return stride(from: 0, to: items.count, by: size).map {
            Array(items[$0..<min($0 + size, items.count)])
        }
    }

    /// One page of an Archive collection, most-downloaded
    /// first — v1's fetchIAItems: collection + mediatype,
    /// plus the source's exact licenseFilterQuery when it
    /// has one (or `licenseOverride` for one half of a
    /// split search), plus the playable-format ingest
    /// rule. Docs whose own format list names no playable
    /// video format are dropped.
    static func fetchIAItems(
        spec: ArchiveSourceSpecV2, page: Int, rows: Int,
        licenseOverride: String? = nil
    ) async throws -> [IaSearchItemV2] {
        guard let collection = spec.collection, !collection.isEmpty else {
            throw OnDemandSourceError.missingField("collection")
        }
        var q = "collection:\(collection) AND mediatype:\(spec.mediaType)"
        if let clause = licenseOverride ?? spec.licenseFilterQuery, !clause.isEmpty {
            q += " AND \(clause)"
        }
        q += " AND format:(\"MPEG4\" OR \"WebM\" OR \"Ogg Video\" OR \"h.264\" OR \"h.264 IA\")"
        var components = URLComponents(string: "https://archive.org/advancedsearch.php")!
        components.queryItems = [
            URLQueryItem(name: "q", value: q),
            URLQueryItem(name: "fl[]", value: "identifier"),
            URLQueryItem(name: "fl[]", value: "title"),
            URLQueryItem(name: "fl[]", value: "year"),
            URLQueryItem(name: "fl[]", value: "collection"),
            URLQueryItem(name: "fl[]", value: "format"),
            URLQueryItem(name: "fl[]", value: "downloads"),
            URLQueryItem(name: "rows", value: String(rows)),
            URLQueryItem(name: "start", value: String(page * rows)),
            URLQueryItem(name: "sort[]", value: "downloads desc"),
            URLQueryItem(name: "output", value: "json"),
        ]
        guard let url = components.url else {
            throw OnDemandSourceError.missingField("collection")
        }
        guard let json = try await fetchJSON(url: url) as? [String: Any],
              let response = json["response"] as? [String: Any],
              let docs = response["docs"] as? [[String: Any]]
        else { return [] }
        return docs.compactMap { doc in
            guard let identifier = doc["identifier"] as? String, !identifier.isEmpty,
                  playableIAFormat(doc["format"] as? [String])
            else { return nil }
            let title = (doc["title"] as? String) ?? identifier
            return IaSearchItemV2(
                identifier: identifier, title: title,
                year: iaYear(doc["year"]), downloads: iaDownloads(doc["downloads"]))
        }
    }

    /// The two halves of a "publicdomain-or-unlicensed"
    /// source, merged most-downloaded first and capped at
    /// `rows`, so the per-load bound is unchanged.
    static func fetchIAItemsPDOrUnlicensed(
        spec: ArchiveSourceSpecV2, rows: Int
    ) async throws -> [IaSearchItemV2] {
        let pd = try await fetchIAItems(
            spec: spec, page: 0, rows: rows,
            licenseOverride: "licenseurl:*publicdomain*")
        let unlicensed = try await fetchIAItems(
            spec: spec, page: 0, rows: rows,
            licenseOverride: "-licenseurl:[* TO *]")
        return mergePDOrUnlicensed(pd: pd, unlicensed: unlicensed, rows: rows)
    }

    /// The pure half of the split search: dedupe by
    /// identifier, most-downloaded first, cap at `rows`.
    static func mergePDOrUnlicensed(
        pd: [IaSearchItemV2], unlicensed: [IaSearchItemV2], rows: Int
    ) -> [IaSearchItemV2] {
        var seen: Set<String> = []
        var merged: [IaSearchItemV2] = []
        for item in (pd + unlicensed).sorted(by: { $0.downloads > $1.downloads }) {
            guard seen.insert(item.identifier).inserted else { continue }
            merged.append(item)
        }
        return Array(merged.prefix(rows))
    }

    private static func iaDownloads(_ raw: Any?) -> Int {
        if let number = raw as? NSNumber { return number.intValue }
        if let text = raw as? String { return Int(text) ?? 0 }
        return 0
    }

    /// The web app's ingest check on a doc's own format
    /// list: MPEG4 / h.264 (MP4/M4V), WebM, or Ogg Video.
    static func playableIAFormat(_ formats: [String]?) -> Bool {
        guard let formats else { return false }
        return formats.contains {
            let lower = $0.lowercased()
            return lower.contains("mpeg4") || lower.contains("h.264")
                || lower.contains("webm") || lower.contains("ogg video")
        }
    }

    private static func iaYear(_ raw: Any?) -> Int {
        if let number = raw as? NSNumber { return number.intValue }
        if let text = raw as? String { return Int(text) ?? 0 }
        return 0
    }

    /// Resolve one Archive item to its playable file and
    /// map it to a parsed film (nil when the item has no
    /// playable video file). The poster is the Archive's
    /// own item thumbnail.
    static func resolveIAFilm(
        item: IaSearchItemV2, sourceId: String, group: String
    ) async -> ParsedFilmV2? {
        guard let resolved = await resolveIAItem(identifier: item.identifier) else { return nil }
        let poster = "https://archive.org/services/img/\(item.identifier)"
        return parsedFilm(
            title: item.title, year: item.year, group: group,
            durationSec: resolved.durationSec, posterURL: poster,
            source: ParsedFilmSourceV2(
                url: resolved.url, format: resolved.format, sourceSlug: sourceId,
                posterURL: poster, durationSec: resolved.durationSec,
                userAgent: "", referer: ""))
    }

    /// The pure mapping from a resolved file to the parsed
    /// film value the ingest session consumes — key from
    /// the shared merge rule, genres from the group label,
    /// the one source attached.
    static func parsedFilm(
        title: String, year: Int, group: String,
        durationSec: Int, posterURL: String, source: ParsedFilmSourceV2
    ) -> ParsedFilmV2 {
        ParsedFilmV2(
            key: FilmParserV2.mergeKey(title: title, year: year),
            title: title, year: year, group: group,
            genres: FilmGenresV2.genres(forGroup: group),
            durationSec: durationSec, posterURL: posterURL,
            sources: [source])
    }

    struct IaResolved: Equatable, Sendable {
        var url: String
        var format: String
        var durationSec: Int
    }

    static func resolveIAItem(identifier: String) async -> IaResolved? {
        guard isValidIAIdentifier(identifier),
              let url = URL(string: "https://archive.org/metadata/\(identifier)")
        else { return nil }
        guard let json = try? await fetchJSON(url: url) as? [String: Any],
              let files = json["files"] as? [[String: Any]],
              let picked = pickIaFile(files)
        else { return nil }
        return IaResolved(
            url: iaFileUrl(identifier: identifier, fileName: picked.name),
            format: picked.ext, durationSec: picked.lengthSec)
    }

    /// The web app's identifier rule: starts alphanumeric,
    /// then alphanumerics and . _ @ - only.
    static func isValidIAIdentifier(_ identifier: String) -> Bool {
        guard let first = identifier.first, first.isLetter || first.isNumber else { return false }
        return identifier.allSatisfy {
            $0.isLetter || $0.isNumber || $0 == "." || $0 == "_" || $0 == "@" || $0 == "-"
        }
    }

    /// Download URL for an Archive file; path segments are
    /// encoded individually so files in subfolders resolve
    /// too.
    static func iaFileUrl(identifier: String, fileName: String) -> String {
        let path = fileName.split(separator: "/")
            .map { String($0).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String($0) }
            .joined(separator: "/")
        return "https://archive.org/download/\(identifier)/\(path)"
    }

    /// IA file lengths come as seconds ("5753.46") or
    /// "HH:MM:SS" strings.
    static func iaLengthSec(_ raw: Any?) -> Int {
        switch raw {
        case let number as NSNumber:
            return Int(number.doubleValue.rounded())
        case let text as String:
            if text.contains(":") {
                let parts = text.split(separator: ":")
                var total = 0
                for part in parts {
                    guard let value = Int(part) else { return 0 }
                    total = total * 60 + value
                }
                return total
            }
            return Int((Double(text) ?? 0).rounded())
        default:
            return 0
        }
    }

    struct IaCandidate: Equatable {
        var name: String
        var ext: String
        var size: Int
        var lengthSec: Int
        var is512kb: Bool
        var isOriginal: Bool

        /// Web app's pickIaFile rank, smallest wins: MP4,
        /// then M4V, then WEBM, then OGV; a full-quality
        /// derivative beats a 512kb one and an original;
        /// then the longest file, then the largest.
        var rank: (Int, Int, Int, Int, Int) {
            let extRank: Int
            switch ext {
            case "mp4": extRank = 0
            case "m4v": extRank = 1
            case "webm": extRank = 2
            default: extRank = 3
            }
            return (extRank, is512kb ? 1 : 0, isOriginal ? 1 : 0, -lengthSec, -size)
        }
    }

    /// Pick the file a player should play for an Archive
    /// item. Nil when the item has no playable video file.
    static func pickIaFile(_ files: [[String: Any]]) -> IaCandidate? {
        var candidates: [IaCandidate] = []
        for file in files {
            guard let name = file["name"] as? String, !name.isEmpty,
                  let range = name.range(
                    of: "\\.(mp4|m4v|webm|ogv)$",
                    options: [.regularExpression, .caseInsensitive])
            else { continue }
            let ext = String(name[range].dropFirst()).lowercased()
            let format = (file["format"] as? String) ?? ""
            let size: Int
            if let number = file["size"] as? NSNumber { size = number.intValue }
            else if let text = file["size"] as? String { size = Int(text) ?? 0 }
            else { size = 0 }
            candidates.append(IaCandidate(
                name: name, ext: ext, size: size,
                lengthSec: iaLengthSec(file["length"]),
                is512kb: name.range(of: "512kb", options: .caseInsensitive) != nil
                    || format.range(of: "512kb", options: .caseInsensitive) != nil,
                isOriginal: (file["source"] as? String) == "original"))
        }
        return candidates.min { $0.rank < $1.rank }
    }

    // MARK: - NASA search / resolve

    /// One page of one NASA seed query — v1's
    /// fetchNasaItems: page_size=100 as the config's
    /// loading rules specify. No browse-all endpoint
    /// exists, so the seed queries are the catalog.
    static func fetchNasaItems(
        apiBaseUrl: String, seedQuery: String, page: Int, pageSize: Int
    ) async throws -> [NasaSearchItemV2] {
        var components = URLComponents(string: apiBaseUrl)
        guard components != nil else {
            throw OnDemandSourceError.missingField("apiBaseUrl")
        }
        components?.queryItems = [
            URLQueryItem(name: "q", value: seedQuery),
            URLQueryItem(name: "media_type", value: "video"),
            URLQueryItem(name: "page", value: String(page)),
            URLQueryItem(name: "page_size", value: String(pageSize)),
        ]
        guard let url = components?.url else {
            throw OnDemandSourceError.missingField("apiBaseUrl")
        }
        guard let json = try await fetchJSON(url: url) as? [String: Any],
              let collection = json["collection"] as? [String: Any],
              let items = collection["items"] as? [[String: Any]]
        else { return [] }
        return items.compactMap { item in
            guard let data = (item["data"] as? [[String: Any]])?.first,
                  let nasaId = data["nasa_id"] as? String, !nasaId.isEmpty
            else { return nil }
            let title = (data["title"] as? String) ?? nasaId
            let year = Int(((data["date_created"] as? String) ?? "").prefix(4)) ?? 0
            let links = (item["links"] as? [[String: Any]]) ?? []
            let poster = links.first { ($0["render"] as? String) == "image" }?["href"] as? String
                ?? links.first?["href"] as? String
                ?? ""
            return NasaSearchItemV2(nasaId: nasaId, title: title, year: year, posterURL: poster)
        }
    }

    /// Resolve one NASA video to its direct MP4 and map it
    /// to a parsed film. Nil when the asset has no MP4.
    static func resolveNasaFilm(
        item: NasaSearchItemV2, sourceId: String, group: String
    ) async -> ParsedFilmV2? {
        guard let fileURL = await resolveNasaItem(nasaId: item.nasaId) else { return nil }
        return parsedFilm(
            title: item.title, year: item.year, group: group,
            durationSec: 0, posterURL: item.posterURL,
            source: ParsedFilmSourceV2(
                url: fileURL, format: "mp4", sourceSlug: sourceId,
                posterURL: item.posterURL, durationSec: 0,
                userAgent: "", referer: ""))
    }

    /// The web app's resolveNasaItem pick: ~medium first,
    /// then ~small, ~mobile, ~orig, else the first MP4.
    static func pickNasaFile(_ urls: [String]) -> String? {
        let mp4s = urls
            .filter {
                $0.range(of: "\\.mp4($|\\?)", options: [.regularExpression, .caseInsensitive]) != nil
            }
            .map { $0.hasPrefix("http://") ? "https://" + $0.dropFirst("http://".count) : $0 }
        return mp4s.first { $0.range(of: "~medium\\.mp4", options: [.regularExpression, .caseInsensitive]) != nil }
            ?? mp4s.first { $0.range(of: "~small\\.mp4", options: [.regularExpression, .caseInsensitive]) != nil }
            ?? mp4s.first { $0.range(of: "~mobile\\.mp4", options: [.regularExpression, .caseInsensitive]) != nil }
            ?? mp4s.first { $0.range(of: "~orig\\.mp4", options: [.regularExpression, .caseInsensitive]) != nil }
            ?? mp4s.first
    }

    static func resolveNasaItem(nasaId: String) async -> String? {
        let encoded = nasaId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? nasaId
        guard let url = URL(string: "https://images-assets.nasa.gov/video/\(encoded)/collection.json"),
              let json = try? await fetchJSON(url: url) as? [Any]
        else { return nil }
        return pickNasaFile(json.compactMap { $0 as? String })
    }

    // MARK: - JSON fetch

    /// GET JSON with the app's user agent. Throws on a
    /// transport failure or a non-200 answer. (v1's
    /// fetchJSON, verbatim.)
    static func fetchJSON(url: URL) async throws -> Any {
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.setValue("IPTV-iOS/1.0", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            throw OnDemandSourceError.requestFailed(underlying: error)
        }
        guard let http = response as? HTTPURLResponse else {
            throw OnDemandSourceError.requestFailed(underlying: URLError(.badServerResponse))
        }
        guard http.statusCode == 200 else {
            throw OnDemandSourceError.badStatus(http.statusCode)
        }
        do {
            return try JSONSerialization.jsonObject(with: data)
        } catch {
            throw OnDemandSourceError.requestFailed(underlying: error)
        }
    }
}

/// One Archive search hit: identifier, title, year,
/// download count (for merging the two halves of a
/// publicdomain-or-unlicensed source, most-downloaded
/// first).
struct IaSearchItemV2: Equatable, Sendable {
    var identifier: String
    var title: String
    var year: Int
    var downloads: Int = 0
}

/// One NASA search hit: asset id, title, year, poster.
struct NasaSearchItemV2: Equatable, Sendable {
    var nasaId: String
    var title: String
    var year: Int
    var posterURL: String
}

// MARK: - Source load errors (moved from v1's
// OnDemandSourceLoader.swift at M10)

enum OnDemandSourceError: LocalizedError {
    case missingField(String)
    case badStatus(Int)
    case requestFailed(underlying: Error)
    case emptySource

    var errorDescription: String? {
        switch self {
        case .missingField(let field):
            return "That source is missing its \(field) in the config file."
        case .badStatus(let code):
            return "The server answered with status \(code) instead of 200."
        case .requestFailed(let underlying):
            return "Couldn't fetch that source: \(underlying.localizedDescription)"
        case .emptySource:
            return "That source answered but returned no playable titles."
        }
    }
}
