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
        // Per-source load state (see SourceLoadStatus): this
        // refresh IS the guide stage. Report its start, its
        // coverage count, and its stored-programme counts as
        // they land — the center throttles and dedupes before
        // publishing, so these reports can't invalidate views at
        // batch rate. The defer clears the in-flight progress on
        // EVERY exit (success, failure, cancellation); after
        // that, the source's snapshot derives from this row's
        // stamps and stored error, which is where a failure
        // lives on.
        let loadSlug = playlist.slug
        SourceLoadCenter.shared.report(
            slug: loadSlug, progress: SourceLoadProgress(stage: .loadingGuide))
        defer { SourceLoadCenter.shared.finish(slug: loadSlug) }
        // Download + gunzip + XML-parse off the main thread: a
        // multi-megabyte XMLTV guide parsed synchronously on the
        // main actor blocked the UI for seconds — the same freeze
        // the playlist parse had, in the step that runs right
        // after the channels finish loading. Only plain values
        // cross into the detached task — never the @Model row.
        let epgURL = playlist.epgURL
        let epgAuthorization = KeychainHelper.authorizationHeader(for: playlist)
        let fetched = try await Task.detached {
            try await fetchGuide(
                urlString: epgURL,
                // The guide URL belongs to this playlist, so it gets
                // the playlist's sign-in too — a guide behind the same
                // Basic auth used to fetch with no Authorization at
                // all and answer 403.
                authorization: epgAuthorization)
        }.value
        // INDEX PASS FIRST: the guide's <channel> list has already
        // been stream-parsed (in the detached task above), so mark
        // coverage on this playlist's channels NOW — the Guide's
        // "Only guide data" filter and badges are correct from
        // the start of the load instead of only after the last
        // programme batch lands. The marks describe COVERAGE (the
        // guide lists the channel), so they stand even if the
        // programme ingest below fails partway.
        // The storage half of the load runs on background
        // contexts (see the Background ingest section below):
        // coverage marking, the channel-id read, the old
        // programmes' delete and the programme inserts used to
        // run HERE, on the caller's main context — for a large
        // guide that materialised the playlist's whole channel
        // list on the main thread and paid an insert+save burst
        // there per programme batch, freezing the Guide the
        // user was watching load. Only the playlist row's own
        // stamps at the end still write on the caller's context
        // (one row, one save).
        let container = context.container
        let coveredCount = await backgroundMarkGuideCoverage(
            coveredChannelIds: fetched.channelIds, playlistSlug: loadSlug, in: container)
        SourceLoadCenter.shared.report(
            slug: loadSlug,
            progress: SourceLoadProgress(stage: .loadingGuide, guideCovered: coveredCount))
        // Only this playlist's channels lose their old programmes:
        // another playlist's guide may list the same channel id.
        let channelIds = await backgroundChannelIds(for: loadSlug, in: container)
        await backgroundDeleteProgrammes(forChannelIds: channelIds, in: container)
        // Skip programmes for channels this playlist doesn't
        // store: a large provider guide (a 100k-channel Xtream
        // XMLTV) lists programmes for channels whose playlist
        // may not even be enabled — storing them all wasted the
        // ingest and the store. (The old ingest stored every
        // parsed entry; only the delete was scoped.)
        let entries = programmesToStore(fetched.entries, knownChannelIds: channelIds)
        let now = Date()
        try await backgroundInsertProgrammes(entries, fetchedAt: now, in: container) { stored in
            Task { @MainActor in
                SourceLoadCenter.shared.report(
                    slug: loadSlug,
                    progress: SourceLoadProgress(
                        stage: .loadingGuide,
                        guideCovered: coveredCount,
                        programmesStored: stored))
            }
        }
        playlist.epgLastFetchedAt = now
        playlist.epgLastFetchError = nil
        try context.save()
        return entries.count
    }

    /// The ingest filter: only programmes whose (already
    /// normalised) channel id belongs to a stored channel of the
    /// playlist being refreshed are stored. Pure, so the rule is
    /// testable without a network or a store.
    static func programmesToStore(
        _ entries: [EpgProgrammeEntry], knownChannelIds: Set<String>
    ) -> [EpgProgrammeEntry] {
        entries.filter { knownChannelIds.contains($0.channelId) }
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
        await backgroundPruneStaleProgrammes(in: context.container)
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
        try await fetchGuide(urlString: urlString, authorization: authorization).entries
    }

    /// Download one guide and parse BOTH passes from the same
    /// bytes: the channel index (the <channel> ids the guide
    /// covers) and the programmes. The ".gz"-stripped retry now
    /// triggers only when NEITHER pass found anything (the old
    /// programmes-only check retried even for a usable guide
    /// whose programmes all fell outside the window).
    static func fetchGuide(
        urlString: String, authorization: String? = nil
    ) async throws -> (channelIds: Set<String>, entries: [EpgProgrammeEntry]) {
        let data = try await fetchData(urlString: urlString, authorization: authorization)
        let channelIds = EpgParser.parseChannelIds(data: data)
        let parsed = EpgParser.parse(data: data)
        if !channelIds.isEmpty || !parsed.isEmpty {
            return (channelIds, parsed)
        }
        if urlString.hasSuffix(".gz") {
            let plainURL = String(urlString.dropLast(".gz".count))
            let plainData = try await fetchData(urlString: plainURL, authorization: authorization)
            return (EpgParser.parseChannelIds(data: plainData), EpgParser.parse(data: plainData))
        }
        return (channelIds, parsed)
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

    // MARK: - Background ingest

    /// The ingest batch size — the same 5,000 the main-context
    /// ingest used, so batch counts (and the progress reports
    /// built on them) are unchanged by the move.
    nonisolated static let ingestBatchSize = 5000

    /// Executor probe for the background ingest — recorded
    /// inside every programme-insert batch, asserted off-main
    /// by EpgIngestTests. The background* functions below are
    /// called from the @MainActor refresh, and under this
    /// project's default MainActor isolation a merely
    /// `nonisolated` async function inherits the caller's
    /// executor — their @concurrent attributes are what keep
    /// the ingest's fetches and saves genuinely off the main
    /// thread (see GuideCatalog.scan's note).
    nonisolated static let ingestProbe = ExecutionProbe()

    /// One playlist's stored channel ids (normalised), read on
    /// a background context in key order, light rows only
    /// (tvgId). The main-context version of this read
    /// materialised every GuideChannel object of the playlist
    /// on the main thread just to map their ids.
    @concurrent
    nonisolated static func backgroundChannelIds(
        for slug: String, in container: ModelContainer
    ) async -> Set<String> {
        let context = ModelContext(container)
        var descriptor = FetchDescriptor<GuideChannel>(
            predicate: #Predicate { $0.playlistSlug == slug },
            sortBy: [SortDescriptor(\.key)])
        descriptor.propertiesToFetch = [\.tvgId]
        var ids = Set<String>()
        var offset = 0
        while true {
            descriptor.fetchOffset = offset
            descriptor.fetchLimit = ingestBatchSize
            let rows = (try? context.fetch(descriptor)) ?? []
            if rows.isEmpty { break }
            for row in rows { ids.insert(EpgParser.normalizeChannelId(row.tvgId)) }
            offset += rows.count
            if rows.count < ingestBatchSize { break }
        }
        return ids
    }

    /// Coverage marking on a background context — the same
    /// rules as markGuideCoverage (the @MainActor version
    /// below, kept for its callers and its tests): scoped to
    /// the playlist's own channels, only rows whose value
    /// changes are written, saved per chunk so the marks are
    /// visible before the programme ingest that follows.
    /// Returns the covered count, like the original.
    @discardableResult
    @concurrent
    nonisolated static func backgroundMarkGuideCoverage(
        coveredChannelIds: Set<String>, playlistSlug slug: String,
        in container: ModelContainer
    ) async -> Int {
        let context = ModelContext(container)
        var descriptor = FetchDescriptor<GuideChannel>(
            predicate: #Predicate { $0.playlistSlug == slug },
            sortBy: [SortDescriptor(\.key)])
        descriptor.propertiesToFetch = [\.tvgId, \.hasGuideData]
        var covered = 0
        var offset = 0
        while true {
            descriptor.fetchOffset = offset
            descriptor.fetchLimit = ingestBatchSize
            let rows = (try? context.fetch(descriptor)) ?? []
            if rows.isEmpty { break }
            var dirty = false
            for channel in rows {
                let value = coveredChannelIds.contains(
                    EpgParser.normalizeChannelId(channel.tvgId))
                if value { covered += 1 }
                if channel.hasGuideData != value {
                    channel.hasGuideData = value
                    dirty = true
                }
            }
            if dirty { try? context.save() }
            offset += rows.count
            if rows.count < ingestBatchSize { break }
        }
        return covered
    }

    /// Delete stored programmes for a set of channel ids on a
    /// background context — deleteProgrammes' chunking and
    /// predicate bounds, with a save per chunk.
    @concurrent
    nonisolated static func backgroundDeleteProgrammes(
        forChannelIds ids: Set<String>, in container: ModelContainer
    ) async {
        let context = ModelContext(container)
        for chunk in idChunks(ids) {
            guard let stored = try? context.fetch(FetchDescriptor<EpgProgramme>(
                predicate: #Predicate { chunk.contains($0.channelId) }
            )) else { continue }
            if stored.isEmpty { continue }
            for programme in stored {
                context.delete(programme)
            }
            try? context.save()
        }
    }

    /// Insert programme entries on background contexts — one
    /// fresh context per batch, so no context accumulates the
    /// whole guide — with a save per batch and a cancellation
    /// check between batches, exactly the rhythm the
    /// main-context ingest had. `onBatch` reports the running
    /// stored count after each batch's save. Returns the
    /// number stored.
    @discardableResult
    @concurrent
    nonisolated static func backgroundInsertProgrammes(
        _ entries: [EpgProgrammeEntry], fetchedAt: Date,
        in container: ModelContainer,
        onBatch: @Sendable (Int) -> Void
    ) async throws -> Int {
        var stored = 0
        for start in stride(from: 0, to: entries.count, by: ingestBatchSize) {
            try Task.checkCancellation()
            let end = min(start + ingestBatchSize, entries.count)
            ingestProbe.record()
            let context = ModelContext(container)
            for entry in entries[start..<end] {
                context.insert(EpgProgramme(
                    channelId: entry.channelId,
                    title: entry.title,
                    desc: entry.desc,
                    start: entry.start,
                    end: entry.end,
                    fetchedAt: fetchedAt
                ))
            }
            try context.save()
            stored = end
            onBatch(stored)
        }
        return stored
    }

    /// Prune programmes that ended more than an hour ago, on
    /// a background context, in bounded batches (the
    /// main-context version fetched the whole stale set at
    /// once). Same cutoff as pruneStaleProgrammes.
    @concurrent
    nonisolated static func backgroundPruneStaleProgrammes(
        in container: ModelContainer
    ) async {
        let context = ModelContext(container)
        let cutoff = Date().addingTimeInterval(-3600)
        while true {
            var descriptor = FetchDescriptor<EpgProgramme>(
                predicate: #Predicate { $0.end < cutoff })
            descriptor.fetchLimit = ingestBatchSize
            let stored = (try? context.fetch(descriptor)) ?? []
            if stored.isEmpty { break }
            for programme in stored {
                context.delete(programme)
            }
            try? context.save()
        }
    }

    // MARK: - Storage

    /// Mark each of one playlist's channels covered or not from
    /// the guide's own <channel> list (the index pass). Scoped to
    /// the playlist's own channels, exactly like
    /// updateHasGuideData: a channel the guide no longer lists
    /// loses a stale mark from a previous load, and another
    /// playlist's channels are never touched. Only rows whose
    /// value changes are written, and the marks are saved
    /// immediately — they must be visible before the programme
    /// ingest that follows, and they stand (coverage is true)
    /// even if that ingest then fails.
    ///
    /// NOTE the meaning of hasGuideData from this pass:
    /// "the playlist's guide COVERS this channel" — not "this
    /// channel has stored programmes in the window" (that was
    /// updateHasGuideData's derivation, kept below for any other
    /// caller). Readers: the Guide's Only-guide-data filter now
    /// keeps covered channels whose programmes haven't landed
    /// yet (their rows read "Loading…" while the load runs —
    /// ChannelProgrammeRow's isEpgLoading is playlist-level and
    /// stays true until refresh returns), and a covered channel
    /// with no programmes in the window reads "Unknown", which
    /// is the honest final state for it.
    /// Returns how many of the playlist's channels the guide
    /// covers (their mark is true after the pass) — the guide
    /// stage's coverage count for the load state (see
    /// SourceLoadStatus).
    @discardableResult
    @MainActor
    static func markGuideCoverage(
        coveredChannelIds: Set<String>, for playlist: UserPlaylist, context: ModelContext
    ) -> Int {
        let slug = playlist.slug
        guard let channels = try? context.fetch(FetchDescriptor<GuideChannel>(
            predicate: #Predicate { $0.playlistSlug == slug }
        )) else { return 0 }
        var covered = 0
        for channel in channels {
            let value = coveredChannelIds.contains(
                EpgParser.normalizeChannelId(channel.tvgId))
            if value { covered += 1 }
            if channel.hasGuideData != value {
                channel.hasGuideData = value
            }
        }
        try? context.save()
        return covered
    }

    /// Mark each of one playlist's channels as having guide data or
    /// not, from the programmes now stored for its channel ids.
    /// (No longer called by refresh — the index pass's coverage
    /// marking supersedes it there; kept for any other caller.)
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
