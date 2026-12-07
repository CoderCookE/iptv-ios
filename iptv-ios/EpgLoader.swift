// EpgLoader.swift
//
// Fetches each playlist's XMLTV guide and stores its programmes —
// Checkpoint 6.
//
// The EPG URL comes only from a playlist the user added: it is the
// URL that playlist itself declared (its `epgURL` / `epgLabel`,
// captured from the playlist's own #EXTM3U header or its config
// import in Checkpoint 1). Nothing is bundled: a playlist with no
// EPG URL simply has no guide data, and the Guide says so.
//
// The web app's config lists these guides for its own playlists —
// epg.kanya.io US guide, Matt Huisman's Pluto/Samsung/Plex/Roku
// XMLTV, TDTChannels TV.xml.gz, i.mjh.nz XMLTV files — and a user
// who imports that config gets the same URLs on their own
// playlists. This file never hard-codes any of them.
//
// Automatic refreshes are throttled to once per 30 minutes per
// playlist, so opening the Guide does not re-download a guide on
// every launch; pull-to-refresh forces a fresh download. A failed
// fetch never wipes the programmes already stored: the old rows
// stay and the error is recorded on the playlist, so the Guide
// keeps showing yesterday's data instead of going blank.

import Foundation
import SwiftData

enum EpgLoader {

    /// Automatic refreshes skip a playlist fetched this recently.
    static let autoRefreshInterval: TimeInterval = 30 * 60

    /// Fetch one playlist's guide and store its programmes.
    /// Returns the number of programmes stored. Throws on a network
    /// or parse failure, leaving the previously stored programmes
    /// untouched. `force` ignores the 30-minute throttle.
    @MainActor
    static func refresh(
        _ playlist: UserPlaylist,
        context: ModelContext,
        force: Bool = false
    ) async throws -> Int {
        guard !playlist.epgURL.isEmpty else { return 0 }
        if !force,
           let last = playlist.epgLastFetchedAt,
           Date().timeIntervalSince(last) < autoRefreshInterval {
            return 0
        }
        // Download + gunzip + XML-parse off the main thread: a
        // multi-megabyte XMLTV guide parsed synchronously on the
        // main actor blocked the UI for seconds — the same freeze
        // the playlist parse had, in the step that runs right
        // after the channels finish loading. Only plain values
        // cross into the detached task — never the @Model row.
        let epgURL = playlist.epgURL
        let epgAuthorization = KeychainHelper.authorizationHeader(for: playlist)
        let entries = try await Task.detached {
            try await fetchProgrammes(
                urlString: epgURL,
                // The guide URL belongs to this playlist, so it gets
                // the playlist's sign-in too — a guide behind the same
                // Basic auth used to fetch with no Authorization at
                // all and answer 403.
                authorization: epgAuthorization)
        }.value
        // Only this playlist's channels lose their old programmes:
        // another playlist's guide may list the same channel id.
        let slug = playlist.slug
        let channelIds = Set(
            (try? context.fetch(FetchDescriptor<GuideChannel>(
                predicate: #Predicate { $0.playlistSlug == slug }
            )))?.map { EpgParser.normalizeChannelId($0.tvgId) } ?? []
        )
        deleteProgrammes(forChannelIds: channelIds, context: context)
        let now = Date()
        // Insert in batches with a save and a yield between them,
        // like a playlist ingest: a 60k-programme guide inserted
        // and saved in one transaction on the main actor blocked
        // the UI for the whole of it, and the single save then
        // re-rendered the Guide over every stored programme.
        for start in stride(from: 0, to: entries.count, by: 5000) {
            try Task.checkCancellation()
            let end = min(start + 5000, entries.count)
            for entry in entries[start..<end] {
                context.insert(EpgProgramme(
                    channelId: entry.channelId,
                    title: entry.title,
                    desc: entry.desc,
                    start: entry.start,
                    end: entry.end,
                    fetchedAt: now
                ))
            }
            try context.save()
            await Task.yield()
        }
        updateHasGuideData(for: playlist, context: context)
        playlist.epgLastFetchedAt = now
        playlist.epgLastFetchError = nil
        try context.save()
        return entries.count
    }

    /// Refresh every enabled live playlist that declares a guide.
    /// One playlist failing does not stop the others; failures are
    /// recorded on each playlist.
    @MainActor
    static func refreshAll(
        _ playlists: [UserPlaylist],
        context: ModelContext,
        force: Bool = false
    ) async {
        pruneStaleProgrammes(context: context)
        // Callers pass the already-filtered list (the Guide's live
        // playlists for the active profile) — no isEnabled re-check
        // here, for the same reason as PlaylistLoader.refreshAll.
        for playlist in playlists where playlist.kind.isLive {
            do {
                _ = try await refresh(playlist, context: context, force: force)
            } catch {
                playlist.epgLastFetchError = error.localizedDescription
                try? context.save()
            }
        }
    }

    /// Refresh the guides of playlists that have never been fetched.
    /// Used when the Guide opens, so a first visit loads guide data
    /// without re-downloading on every launch.
    @MainActor
    static func refreshMissing(
        _ playlists: [UserPlaylist],
        context: ModelContext
    ) async {
        let missing = playlists.filter {
            $0.kind.isLive
                && !$0.epgURL.isEmpty && $0.epgLastFetchedAt == nil
        }
        guard !missing.isEmpty else { return }
        await refreshAll(missing, context: context)
    }

    // MARK: - Fetching

    /// Download and parse one guide. A ".gz" URL that will not
    /// gunzip is retried with ".gz" stripped — some guides serve
    /// plain XML at that address.
    static func fetchProgrammes(urlString: String, authorization: String? = nil) async throws -> [EpgProgrammeEntry] {
        let data = try await fetchData(urlString: urlString, authorization: authorization)
        let parsed = EpgParser.parse(data: data)
        if !parsed.isEmpty { return parsed }
        if urlString.hasSuffix(".gz") {
            let plainURL = String(urlString.dropLast(".gz".count))
            let plainData = try await fetchData(urlString: plainURL, authorization: authorization)
            return EpgParser.parse(data: plainData)
        }
        return parsed
    }

    private static func fetchData(urlString: String, authorization: String? = nil) async throws -> Data {
        guard let url = URL(string: urlString.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https"
        else {
            throw EpgError.invalidURL
        }
        var request = URLRequest(url: url, timeoutInterval: 60)
        request.setValue("IPTV-iOS/1.0", forHTTPHeaderField: "User-Agent")
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        if let authorization, !authorization.isEmpty {
            request.setValue(authorization, forHTTPHeaderField: "Authorization")
        }
        let (data, response): (Data, URLResponse)
        do {
            // AuthenticatedFetch, not URLSession.shared: its delegate
            // re-adds Authorization on a same-host redirect, which
            // URLSession.shared strips (see AuthenticatedFetch.swift).
            (data, response) = try await AuthenticatedFetch.data(for: request)
        } catch {
            throw EpgError.requestFailed(underlying: error)
        }
        guard let http = response as? HTTPURLResponse else {
            throw EpgError.requestFailed(underlying: URLError(.badServerResponse))
        }
        guard http.statusCode == 200 else {
            throw EpgError.badStatus(http.statusCode)
        }
        guard !data.isEmpty else {
            throw EpgError.emptyGuide
        }
        return data
    }

    // MARK: - Storage

    /// Mark each of one playlist's channels as having guide data or
    /// not, from the programmes now stored for its channel ids.
    @MainActor
    static func updateHasGuideData(for playlist: UserPlaylist, context: ModelContext) {
        let slug = playlist.slug
        guard let channels = try? context.fetch(FetchDescriptor<GuideChannel>(
            predicate: #Predicate { $0.playlistSlug == slug }
        )) else { return }
        let now = Date()
        let windowEnd = now.addingTimeInterval(12 * 3600)
        // Only programmes in the useful window AND for this
        // playlist's own channel ids: the window-only fetch built
        // the set from every playlist's programmes in the window —
        // with several guides stored, most of that set could never
        // match a channel here. The id set is fetched in chunks
        // (see idChunks): one IN list for a very large playlist
        // can exceed SQLite's variable limit and fail the fetch.
        let channelIds = Set(channels.map { EpgParser.normalizeChannelId($0.tvgId) })
        var withData = Set<String>()
        for chunk in idChunks(channelIds) {
            if let stored = try? context.fetch(FetchDescriptor<EpgProgramme>(
                predicate: #Predicate { $0.end > now && $0.start < windowEnd && chunk.contains($0.channelId) }
            )) {
                withData.formUnion(stored.map(\.channelId))
            }
        }
        for channel in channels {
            // Only touch rows whose value actually changes:
            // writing hasGuideData on every channel of a large
            // playlist dirtied all of them and paid for a full
            // re-render of the Guide on the next save.
            let value = withData.contains(
                EpgParser.normalizeChannelId(channel.tvgId))
            if channel.hasGuideData != value {
                channel.hasGuideData = value
            }
        }
    }

    /// A channel-id set split into chunks small enough for one
    /// predicate IN list each (SQLite caps the number of variables
    /// per query, and a large playlist's id set can exceed it).
    private static func idChunks(_ ids: Set<String>) -> [Set<String>] {
        guard ids.count > 5000 else { return ids.isEmpty ? [] : [ids] }
        let list = Array(ids)
        return stride(from: 0, to: list.count, by: 5000).map {
            Set(list[$0..<min($0 + 5000, list.count)])
        }
    }

    /// Delete stored programmes for a set of channel ids.
    /// The fetch is predicate-bounded to those ids, in chunks:
    /// the old version fetched EVERY stored programme (the whole
    /// guide store, however many playlists contributed to it) and
    /// filtered in memory on the main actor, on every playlist's
    /// EPG refresh.
    @MainActor
    static func deleteProgrammes(forChannelIds ids: Set<String>, context: ModelContext) {
        for chunk in idChunks(ids) {
            guard let stored = try? context.fetch(FetchDescriptor<EpgProgramme>(
                predicate: #Predicate { chunk.contains($0.channelId) }
            )) else { continue }
            for programme in stored {
                context.delete(programme)
            }
        }
    }

    /// Drop programmes that ended more than an hour ago, so the
    /// store does not grow with every refresh.
    @MainActor
    static func pruneStaleProgrammes(context: ModelContext) {
        let cutoff = Date().addingTimeInterval(-3600)
        guard let stored = try? context.fetch(FetchDescriptor<EpgProgramme>(
            predicate: #Predicate { $0.end < cutoff }
        )) else { return }
        for programme in stored {
            context.delete(programme)
        }
        try? context.save()
    }
}

enum EpgError: LocalizedError {
    case invalidURL
    case requestFailed(underlying: Error)
    case badStatus(Int)
    case emptyGuide

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "The guide URL isn't a valid web address."
        case .requestFailed(let underlying):
            return "Couldn't download the guide: \(underlying.localizedDescription)"
        case .badStatus(let code):
            return "The guide host answered \(code)."
        case .emptyGuide:
            return "The guide host sent an empty file."
        }
    }
}
