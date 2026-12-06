// OnDemandSourceLoader.swift
//
// Loads the Archive / API On Demand sources (the `onDemandSources`
// entries of type `archive_collection` and `archive_api` from the
// web app's config/playlists.json, version 2) into the unified
// VodFilm catalog. The `m3u` entries are NOT loaded here — they are
// VOD UserPlaylists and keep loading through PlaylistLoader.
//
// Mirrors the web app's server actions in CoderCookE/iptv
// (server/src/actions.ts), same queries, same file picking:
//
// - archive_collection: the Internet Archive advancedsearch API
//   (https://archive.org/advancedsearch.php, output=json) with
//   q = `collection:{collection} AND mediatype:{mediaType}` plus
//   ` AND {licenseFilterQuery}` when the config gives one, plus the
//   web app's ingest rule ` AND format:("MPEG4" OR "WebM" OR
//   "Ogg Video" OR "h.264" OR "h.264 IA")`. Results come back most
//   downloaded first. Each item resolves to its playable file via
//   the Archive metadata API (archive.org/metadata/{identifier}),
//   preferring MP4 — exactly the web app's pickIaFile: MP4, then
//   M4V, then WEBM, then OGV; within a format a full-quality
//   derivative beats a 512kb one and an original, then the longest
//   file, then the largest. An item with no playable video file
//   never enters the catalog.
// - archive_api (NASA): GET {apiBaseUrl}?q={seedQuery}&media_type
//   =video&page_size=100&page={n} for each seed query, and each
//   asset's files from
//   https://images-assets.nasa.gov/video/{nasa_id}/collection.json,
//   picking the ~medium MP4, else ~small, ~mobile, ~orig, else the
//   first MP4 — the web app's resolveNasaItem order.
//
// The web app's combined IA search ("all") is NOT a separate
// source — it is the union of the 9 archive_collection entries,
// and the catalog deduplicates by title + year (see
// VodParser.mergeKey), so the same title from several collections
// or an M3U playlist is one card, MP4 preferred.
//
// Bounds (a phone cannot ingest whole collections — feature_films
// alone is ~30k items, vhsvault ~127k): one search page (50 items,
// most-downloaded first) per Archive collection per load, and the
// first 50 results of page 1 per NASA seed query. A refresh
// re-runs the same first page and merges: titles already stored
// with a resolved file for this source are NOT re-resolved, so a
// pull-to-refresh stays cheap. Metadata / asset-list fetches run
// in batches of 8. No playlist URLs are invented for Archive
// sources — the only URLs stored are the ones archive.org and
// NASA themselves return.

import Foundation
import SwiftData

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

enum OnDemandSourceLoader {

    /// One Archive search hit: identifier, title, year, download
    /// count (for merging the two halves of a
    /// publicdomain-or-unlicensed source, most-downloaded first).
    struct IaSearchItem {
        var identifier: String
        var title: String
        var year: Int
        var downloads: Int = 0
    }

    /// One NASA search hit: asset id, title, year, poster.
    struct NasaSearchItem {
        var nasaId: String
        var title: String
        var year: Int
        var posterURL: String
    }

    /// Rows per Archive collection per load, and NASA items kept
    /// per seed query. See the file header for why these are caps.
    static let archiveRowsPerLoad = 50
    static let nasaItemsPerSeedQuery = 50
    /// Metadata / asset-list fetches in flight at once.
    static let resolveBatchSize = 8

    // MARK: - Refresh

    /// Fetch one Archive / API source's titles and merge them into
    /// the stored catalog. Returns the number of titles newly
    /// resolved on this run (0 when the page held nothing new).
    /// Throws on a network failure or when the source yields no
    /// playable title at all, leaving the stored titles untouched.
    /// `m3u` sources are not loaded here (see the file header).
    @MainActor
    static func refresh(_ source: OnDemandSource, context: ModelContext) async throws -> Int {
        switch source.type {
        case .m3u:
            return 0
        case .archive_collection:
            return try await refreshArchiveCollection(source, context: context)
        case .archive_api:
            return try await refreshArchiveAPI(source, context: context)
        }
    }

    /// Re-fetch every enabled Archive / API source. One source
    /// failing does not stop the others; failures are recorded on
    /// each source, as refreshAllVod does for playlists.
    @MainActor
    static func refreshAll(_ sources: [OnDemandSource], context: ModelContext) async {
        for source in sources where source.isEnabled && source.type != .m3u {
            do {
                _ = try await refresh(source, context: context)
            } catch {
                source.lastFetchError = error.localizedDescription
                try? context.save()
            }
        }
    }

    // MARK: - Archive collections

    @MainActor
    private static func refreshArchiveCollection(
        _ source: OnDemandSource, context: ModelContext
    ) async throws -> Int {
        // A/V Geeks ("publicdomain-or-unlicensed") cannot be one
        // query: archive.org's Solr answers 0 to
        // `(licenseurl:*publicdomain* OR -licenseurl:[* TO *])`
        // (verified live Dec 6, 2026 — the two halves alone return
        // 411 and 1,936), so the web app's identical clause returns
        // 0 there too. Run the two halves as separate searches and
        // merge them most-downloaded first instead.
        let items: [IaSearchItem]
        if source.licenseFilter == "publicdomain-or-unlicensed" {
            items = try await fetchIAItemsPDOrUnlicensed(source: source, rows: archiveRowsPerLoad)
        } else {
            items = try await fetchIAItems(source: source, page: 0, rows: archiveRowsPerLoad)
        }
        guard !items.isEmpty else { throw OnDemandSourceError.emptySource }
        let storedByKey = storedFilmsByKey(context: context)
        let sourceId = source.id
        let group = source.filmGroup
        let pending = items.filter { item in
            !alreadyStored(
                key: VodParser.mergeKey(title: item.title, year: item.year),
                sourceId: sourceId, storedByKey: storedByKey)
        }
        var parsed: [VodParser.ParsedFilm] = []
        for batch in batches(pending, size: resolveBatchSize) {
            let resolved = await withTaskGroup(of: VodParser.ParsedFilm?.self) { taskGroup in
                for item in batch {
                    // Only Sendable values cross into the task: the
                    // source row itself is a @Model object and must
                    // not be captured.
                    taskGroup.addTask {
                        await resolveIAFilm(item: item, sourceId: sourceId, group: group)
                    }
                }
                var out: [VodParser.ParsedFilm] = []
                for await film in taskGroup {
                    if let film { out.append(film) }
                }
                return out
            }
            parsed.append(contentsOf: resolved)
        }
        if parsed.isEmpty {
            // Nothing new resolved. If the page's titles were
            // already stored, that is a successful (if empty)
            // refresh; if nothing was ever stored, the source
            // yielded no playable title.
            guard pending.count < items.count else {
                throw OnDemandSourceError.emptySource
            }
            source.lastFetchedAt = Date()
            source.lastFetchError = nil
            try? context.save()
            return 0
        }
        PlaylistLoader.mergeParsedFilms(parsed, context: context)
        source.lastFetchedAt = Date()
        source.lastFetchError = nil
        try context.save()
        return parsed.count
    }

    // MARK: - NASA API

    @MainActor
    private static func refreshArchiveAPI(
        _ source: OnDemandSource, context: ModelContext
    ) async throws -> Int {
        guard let base = source.apiBaseUrl, !base.isEmpty else {
            throw OnDemandSourceError.missingField("apiBaseUrl")
        }
        let storedByKey = storedFilmsByKey(context: context)
        let sourceId = source.id
        let group = source.filmGroup
        var parsed: [VodParser.ParsedFilm] = []
        var hadStored = false
        var firstError: Error?
        for query in source.seedQueries {
            let items: [NasaSearchItem]
            do {
                items = try await fetchNasaItems(
                    apiBaseUrl: base, seedQuery: query, page: 1, pageSize: 100)
            } catch {
                // One seed query failing must not lose the others.
                if firstError == nil { firstError = error }
                continue
            }
            let pending = Array(items.prefix(nasaItemsPerSeedQuery)).filter { item in
                let stored = alreadyStored(
                    key: VodParser.mergeKey(title: item.title, year: item.year),
                    sourceId: sourceId, storedByKey: storedByKey)
                if stored { hadStored = true }
                return !stored
            }
            for batch in batches(pending, size: resolveBatchSize) {
                let resolved = await withTaskGroup(of: VodParser.ParsedFilm?.self) { taskGroup in
                    for item in batch {
                        taskGroup.addTask {
                            await resolveNasaFilm(item: item, sourceId: sourceId, group: group)
                        }
                    }
                    var out: [VodParser.ParsedFilm] = []
                    for await film in taskGroup {
                        if let film { out.append(film) }
                    }
                    return out
                }
                parsed.append(contentsOf: resolved)
            }
        }
        if parsed.isEmpty {
            if hadStored {
                source.lastFetchedAt = Date()
                source.lastFetchError = nil
                try? context.save()
                return 0
            }
            if let firstError { throw firstError }
            throw OnDemandSourceError.emptySource
        }
        PlaylistLoader.mergeParsedFilms(parsed, context: context)
        source.lastFetchedAt = Date()
        source.lastFetchError = nil
        try context.save()
        return parsed.count
    }

    // MARK: - Stored-film lookup

    /// Stored films by merge key, for the already-stored check.
    @MainActor
    private static func storedFilmsByKey(context: ModelContext) -> [String: VodFilm] {
        guard let stored = try? context.fetch(FetchDescriptor<VodFilm>()) else { return [:] }
        var byKey: [String: VodFilm] = [:]
        for film in stored { byKey[film.key] = film }
        return byKey
    }

    /// True when the film is already stored with a resolved file
    /// from this source — re-resolving it would only repeat the
    /// metadata fetch for the same URL.
    private static func alreadyStored(
        key: String, sourceId: String, storedByKey: [String: VodFilm]
    ) -> Bool {
        guard let film = storedByKey[key] else { return false }
        return film.sources.contains { $0.playlistSlug == sourceId }
    }

    private static func batches<T>(_ items: [T], size: Int) -> [[T]] {
        guard size > 0, !items.isEmpty else { return [] }
        return stride(from: 0, to: items.count, by: size).map {
            Array(items[$0..<min($0 + size, items.count)])
        }
    }

    // MARK: - Internet Archive search

    /// One page of an Archive collection, most-downloaded first —
    /// the web app's searchArchive with no search words. The query
    /// is the config's own rule: collection + mediatype, plus the
    /// source's exact licenseFilterQuery when it has one, plus the
    /// web app's playable-format ingest rule. Docs whose own
    /// format list names no playable video format are dropped,
    /// exactly as the web app post-filters them.
    /// `licenseOverride` replaces the source's license clause for
    /// one call (see fetchIAItemsPDOrUnlicensed).
    static func fetchIAItems(
        source: OnDemandSource, page: Int, rows: Int,
        licenseOverride: String? = nil
    ) async throws -> [IaSearchItem] {
        guard let collection = source.collection, !collection.isEmpty else {
            throw OnDemandSourceError.missingField("collection")
        }
        var q = "collection:\(collection) AND mediatype:\(source.mediaType)"
        if let clause = licenseOverride ?? source.licenseFilterQuery, !clause.isEmpty {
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
            return IaSearchItem(identifier: identifier, title: title, year: iaYear(doc["year"]), downloads: iaDownloads(doc["downloads"]))
        }
    }

    /// The two halves of a "publicdomain-or-unlicensed" source
    /// (A/V Geeks): public-domain-marked items plus items with no
    /// licence claim at all. Each half is one search; the merged
    /// list is most-downloaded first and capped at `rows`, so the
    /// per-load bound is unchanged.
    static func fetchIAItemsPDOrUnlicensed(
        source: OnDemandSource, rows: Int
    ) async throws -> [IaSearchItem] {
        let pd = try await fetchIAItems(
            source: source, page: 0, rows: rows,
            licenseOverride: "licenseurl:*publicdomain*")
        let unlicensed = try await fetchIAItems(
            source: source, page: 0, rows: rows,
            licenseOverride: "-licenseurl:[* TO *]")
        var seen: Set<String> = []
        var merged: [IaSearchItem] = []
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

    /// The web app's ingest check on a doc's own format list:
    /// MPEG4 / h.264 (MP4/M4V), WebM, or Ogg Video.
    private static func playableIAFormat(_ formats: [String]?) -> Bool {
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

    // MARK: - Internet Archive resolve

    /// Resolve one Archive item to a playable file, the web app's
    /// resolveArchiveItem: the metadata API, then pickIaFile. Nil
    /// when the item has no playable video file. The film's poster
    /// is the Archive's own item thumbnail.
    private static func resolveIAFilm(
        item: IaSearchItem, sourceId: String, group: String
    ) async -> VodParser.ParsedFilm? {
        guard let resolved = await resolveIAItem(identifier: item.identifier) else { return nil }
        let poster = "https://archive.org/services/img/\(item.identifier)"
        let filmSource = VodFilmSource(
            url: resolved.url, format: resolved.format, playlistSlug: sourceId,
            posterURL: poster, durationSec: resolved.durationSec)
        let key = VodParser.mergeKey(title: item.title, year: item.year)
        return VodParser.ParsedFilm(
            key: key, title: item.title, year: item.year, group: group,
            genres: VodFilmGenres.genres(forGroup: group),
            durationSec: resolved.durationSec, posterURL: poster,
            fileURL: resolved.url, userAgent: "", referer: "",
            format: resolved.format, sources: [filmSource])
    }

    struct IaResolved {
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

    /// The web app's identifier rule: starts alphanumeric, then
    /// alphanumerics and . _ @ - only.
    private static func isValidIAIdentifier(_ identifier: String) -> Bool {
        guard let first = identifier.first, first.isLetter || first.isNumber else { return false }
        return identifier.allSatisfy {
            $0.isLetter || $0.isNumber || $0 == "." || $0 == "_" || $0 == "@" || $0 == "-"
        }
    }

    /// Download URL for an Archive file; path segments are encoded
    /// individually so files in subfolders resolve too.
    private static func iaFileUrl(identifier: String, fileName: String) -> String {
        let path = fileName.split(separator: "/")
            .map { String($0).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String($0) }
            .joined(separator: "/")
        return "https://archive.org/download/\(identifier)/\(path)"
    }

    /// IA file lengths come as seconds ("5753.46") or "HH:MM:SS"
    /// strings.
    private static func iaLengthSec(_ raw: Any?) -> Int {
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

    private struct IaCandidate {
        var name: String
        var ext: String
        var size: Int
        var lengthSec: Int
        var is512kb: Bool
        var isOriginal: Bool

        /// Web app's pickIaFile rank, smallest wins: MP4, then
        /// M4V, then WEBM, then OGV; a full-quality derivative
        /// beats a 512kb one and an original; then the longest
        /// file, then the largest.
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

    /// Pick the file a player should play for an Archive item.
    /// Nil when the item has no playable video file.
    private static func pickIaFile(_ files: [[String: Any]]) -> IaCandidate? {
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

    // MARK: - NASA search

    /// One page of one NASA seed query — the web app's
    /// listNasaVideos, except page_size=100 as the config's
    /// loading rules specify. No browse-all endpoint exists, so
    /// the seed queries are the catalog.
    static func fetchNasaItems(
        apiBaseUrl: String, seedQuery: String, page: Int, pageSize: Int
    ) async throws -> [NasaSearchItem] {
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
            return NasaSearchItem(nasaId: nasaId, title: title, year: year, posterURL: poster)
        }
    }

    // MARK: - NASA resolve

    /// Resolve one NASA video to its direct MP4, the web app's
    /// resolveNasaItem: the asset list at
    /// images-assets.nasa.gov/video/{nasa_id}/collection.json,
    /// ~medium first, then ~small, ~mobile, ~orig, else the first
    /// MP4. Nil when the asset has no MP4.
    private static func resolveNasaFilm(
        item: NasaSearchItem, sourceId: String, group: String
    ) async -> VodParser.ParsedFilm? {
        guard let fileURL = await resolveNasaItem(nasaId: item.nasaId) else { return nil }
        let filmSource = VodFilmSource(
            url: fileURL, format: "mp4", playlistSlug: sourceId,
            posterURL: item.posterURL, durationSec: 0)
        let key = VodParser.mergeKey(title: item.title, year: item.year)
        return VodParser.ParsedFilm(
            key: key, title: item.title, year: item.year, group: group,
            genres: VodFilmGenres.genres(forGroup: group),
            durationSec: 0, posterURL: item.posterURL,
            fileURL: fileURL, userAgent: "", referer: "",
            format: "mp4", sources: [filmSource])
    }

    static func resolveNasaItem(nasaId: String) async -> String? {
        let encoded = nasaId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? nasaId
        guard let url = URL(string: "https://images-assets.nasa.gov/video/\(encoded)/collection.json"),
              let json = try? await fetchJSON(url: url) as? [Any]
        else { return nil }
        let mp4s = json.compactMap { $0 as? String }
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

    // MARK: - JSON fetch

    /// GET JSON with the app's user agent. Throws on a transport
    /// failure or a non-200 answer.
    private static func fetchJSON(url: URL) async throws -> Any {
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

/// The web app's frozen config v2 Archive / API On Demand sources
/// (the `onDemandSources` of config/playlists.json in
/// CoderCookE/iptv, version 2) — the 9 Internet Archive collections
/// plus the NASA API source. Copied here verbatim: ids, names,
/// collections, kinds, media types, licence filters and the NASA
/// search base + seed queries.
///
/// Why this list lives in the app at all: the app ships with no
/// playlists, and these 10 sources only ever existed as rows once
/// a version-2 config file was imported. Eric imported a file
/// without them (an older copy with no `onDemandSources` array),
/// so Settings showed only the 3 M3U sources and nothing anywhere
/// said the other 10 were missing — the import just said
/// "Imported N playlists". This catalogue lets Settings list the
/// sources that were never imported, with an Add button that
/// creates the row from the definition below — no config file
/// needed for these ten. No M3U playlist URL is bundled here:
/// the 3 M3U sources still come only from a config import or Add
/// Playlist, and nothing here is a credential. If the web app's
/// frozen config ever changes, update this list with it.
enum KnownOnDemandSources {

    struct Entry: Identifiable {
        var id: String
        var type: OnDemandSourceType
        var name: String
        var mediaType: String
        var licenseFilter: String
        var licenseFilterQuery: String?
        var collection: String?
        var kind: String?
        var apiBaseUrl: String?
        var seedQueries: [String]

        /// Short kind label for the Settings row subtitle — the
        /// same mapping as OnDemandSource.kindLabel.
        var kindLabel: String {
            switch type {
            case .m3u: return "Playlist"
            case .archive_collection: return "Internet Archive"
            case .archive_api: return "NASA API"
            }
        }

        /// The stored row this definition becomes when the user
        /// taps Add. Switched on, never loaded yet.
        func makeSource() -> OnDemandSource {
            OnDemandSource(
                id: id,
                type: type,
                name: name,
                isEnabled: true,
                mediaType: mediaType,
                licenseFilter: licenseFilter,
                licenseFilterQuery: licenseFilterQuery,
                notes: "",
                collection: collection,
                kind: kind,
                apiBaseUrl: apiBaseUrl,
                seedQueries: seedQueries
            )
        }
    }

    static let all: [Entry] = [
        Entry(id: "ia-feature", type: .archive_collection,
              name: "Internet Archive · Feature Films",
              mediaType: "movies", licenseFilter: "none",
              licenseFilterQuery: nil,
              collection: "feature_films", kind: "feature",
              apiBaseUrl: nil, seedQueries: []),
        Entry(id: "ia-tv", type: .archive_collection,
              name: "Internet Archive · TV",
              mediaType: "movies", licenseFilter: "none",
              licenseFilterQuery: nil,
              collection: "television", kind: "tv",
              apiBaseUrl: nil, seedQueries: []),
        Entry(id: "ia-cartoons", type: .archive_collection,
              name: "Internet Archive · Cartoons & Animation",
              mediaType: "movies", licenseFilter: "none",
              licenseFilterQuery: nil,
              collection: "animationandcartoons", kind: "cartoons",
              apiBaseUrl: nil, seedQueries: []),
        Entry(id: "ia-docs", type: .archive_collection,
              name: "Internet Archive · Prelinger / Documentaries",
              mediaType: "movies", licenseFilter: "publicdomain",
              licenseFilterQuery: "licenseurl:*publicdomain*",
              collection: "prelinger", kind: "docs",
              apiBaseUrl: nil, seedQueries: []),
        Entry(id: "ia-classictv", type: .archive_collection,
              name: "Internet Archive · Classic TV",
              mediaType: "movies", licenseFilter: "publicdomain",
              licenseFilterQuery: "licenseurl:*publicdomain*",
              collection: "classic_tv", kind: "classictv",
              apiBaseUrl: nil, seedQueries: []),
        Entry(id: "ia-vhsvault", type: .archive_collection,
              name: "Internet Archive · VHS Vault",
              mediaType: "movies", licenseFilter: "publicdomain",
              licenseFilterQuery: "licenseurl:*publicdomain*",
              collection: "vhsvault", kind: "vhsvault",
              apiBaseUrl: nil, seedQueries: []),
        Entry(id: "ia-fedflix", type: .archive_collection,
              name: "Internet Archive · FedFlix / US Government Films",
              mediaType: "movies", licenseFilter: "publicdomain",
              licenseFilterQuery: "licenseurl:*publicdomain*",
              collection: "FedFlix", kind: "fedflix",
              apiBaseUrl: nil, seedQueries: []),
        Entry(id: "ia-avgeeks", type: .archive_collection,
              name: "Internet Archive · A/V Geeks Ephemeral Films",
              mediaType: "movies",
              licenseFilter: "publicdomain-or-unlicensed",
              licenseFilterQuery: "(licenseurl:*publicdomain* OR -licenseurl:[* TO *])",
              collection: "avgeeks", kind: "avgeeks",
              apiBaseUrl: nil, seedQueries: []),
        Entry(id: "ia-newsreels", type: .archive_collection,
              name: "Internet Archive · Universal Newsreels",
              mediaType: "movies", licenseFilter: "publicdomain",
              licenseFilterQuery: "licenseurl:*publicdomain*",
              collection: "universal_newsreels", kind: "newsreels",
              apiBaseUrl: nil, seedQueries: []),
        Entry(id: "nasa", type: .archive_api,
              name: "NASA Image & Video Library",
              mediaType: "video", licenseFilter: "publicdomain",
              licenseFilterQuery: nil,
              collection: nil, kind: nil,
              apiBaseUrl: "https://images-api.nasa.gov/search",
              seedQueries: ["Apollo 11", "Mars rover",
                            "International Space Station",
                            "Earth from space", "Hubble",
                            "rocket launch"]),
    ]

    static func entry(for id: String) -> Entry? {
        all.first { $0.id == id }
    }
}
