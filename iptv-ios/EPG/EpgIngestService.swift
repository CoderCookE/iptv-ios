// EpgIngestService.swift
//
// The write side of v2 EPG — Milestone 8 of the rebuild
// (docs/REBUILD.md B.7): one playlist's XMLTV guide,
// fetched, coverage-marked and stored as ProgrammeV2
// records, following the project law (B.3): an actor with
// its own contexts, value results with an executor probe,
// single-flight per slug (B.3.4 — the B.3 inventory's
// EpgIngestService.ingest row, probe suite EpgProbeTests).
//
// The semantics are v1's EpgLoader, carried over (Part
// A.6, verbatim):
//   - the guide URL is the playlist's own declared
//     epgURL; a playlist with none has no guide data, and
//     a channel with no tvg-id can never get any;
//   - BOTH parse passes run over the same downloaded
//     bytes: the channel index first (coverage), then the
//     programmes in the useful window;
//   - coverage is marked FIRST, from the guide's own
//     <channel> list, scoped to this playlist's channels:
//     hasGuideData means "the playlist's guide lists this
//     channel's id". The marks stand even if the programme
//     ingest below then fails — they describe coverage,
//     not stored programmes;
//   - programmes are stored ONLY for this playlist's
//     stored channel ids: a provider guide lists
//     programmes for channels the playlist may not even
//     carry, and unknown ids are skipped at ingest, never
//     stored. Only this playlist's channel ids lose their
//     old programmes (another playlist's guide may list
//     the same id — the delete is scoped to the id set,
//     exactly as v1 scoped it);
//   - ingest is all-or-nothing per playlist (minus
//     unknown ids): the delete happens only after a
//     successful fetch + parse, so a failed fetch never
//     wipes stored programmes — the old rows stay and the
//     error is recorded on the playlist row;
//   - automatic refreshes are throttled to once per 30
//     minutes per playlist; `force` ignores the throttle
//     (pull-to-refresh);
//   - stale programmes (ended over an hour ago) are
//     pruned on refresh — pruneStaleProgrammes, which the
//     load flow calls once per guide phase, as v1's
//     refreshAll did.
//
// What is different from v1 is the shape, per Part B:
// v1's loader was a @MainActor entry point over
// @concurrent helpers with the stamps written on the
// caller's context; here the whole ingest is one actor
// job on contexts the actor creates, and the service
// stamps the playlist row's guide facts itself
// (epgLastFetchedAt / epgLastFetchError) — the loaders
// are the only writers of load state (GuideLoadCenter's
// ownership rule), and the guide stage's facts are this
// loader's. The Authorization header is resolved at
// fetch time from the playlist's auth kind + username
// and the Keychain secret (B.8.2) — it exists only in
// the request, never on a stored row.
//
// Fetching is a seam (the EpgDataFetcher closure), so the
// tests drive the whole ingest with a stub — no network
// in the test target (the GuideLoadRunner's fetchText
// precedent). The production fetcher is EpgGuideFetch
// below: v1's fetchData rules, unchanged.

import Foundation
import SwiftData

/// EPG ingest constants. `nonisolated static let`:
/// immutable constants read from the service's background
/// executor (the project's companion-trap rule, A.2).
enum EpgIngestConstants {
    /// Automatic refreshes skip a playlist fetched this
    /// recently (v1: EpgLoader.autoRefreshInterval).
    nonisolated static let autoRefreshInterval: TimeInterval = 30 * 60
    /// Rows per save while deleting / inserting
    /// programmes (v1: ingestBatchSize).
    nonisolated static let batchSize = 5_000
    /// Channel ids per IN-predicate chunk — one IN list
    /// for a very large playlist can exceed SQLite's
    /// variable limit and fail the fetch (v1: idChunks).
    nonisolated static let idChunkSize = 5_000
}

/// What one guide ingest needs, as plain values — the
/// playlist's declared guide URL and its sign-in shape.
/// The secret is NOT part of the input: it is resolved
/// from the Keychain at fetch time (B.8.2).
struct EpgIngestInput: Sendable {
    var slug: String
    var epgURL: String
    var authKind: PlaylistAuthKind
    var authUsername: String
    /// The playlist's manual Referer / User-Agent
    /// overrides: the guide host gets them too, for the
    /// same reason the playlist and stream hosts do.
    var headerOverrides: PlaylistHeaderOverrides

    init(slug: String, epgURL: String,
         authKind: PlaylistAuthKind = .none, authUsername: String = "",
         headerOverrides: PlaylistHeaderOverrides = .none) {
        self.slug = slug
        self.epgURL = epgURL
        self.authKind = authKind
        self.authUsername = authUsername
        self.headerOverrides = headerOverrides
    }

    init(playlist: PlaylistV2) {
        self.init(
            slug: playlist.slug,
            epgURL: playlist.epgURL,
            authKind: playlist.authKind,
            authUsername: playlist.authUsername,
            headerOverrides: playlist.headerOverrides)
    }
}

/// In-flight counts from one ingest, reported as they
/// land: coverage first (channels the guide covers),
/// then the running stored-programme count per batch.
/// The load flow turns these into the load centre's
/// guide-stage progress (see GuideLoadRunner).
struct EpgIngestProgress: Equatable, Sendable {
    var coveredChannels: Int = 0
    var programmesStored: Int = 0
    /// Favourite channels whose programmes have landed
    /// (FavoritesFirstV2) — carried on every report after
    /// the favourites commit, so the label never un-says it.
    var favoritesStored: Int = 0
    /// Cues for the runner to rebuild the Guide NOW:
    /// coverage marks just changed what Guide Only and
    /// the counts say (once), and a priority tier's
    /// programmes just committed (once per non-empty
    /// tier, Dec 10, 2026 tiered commits — this cue was
    /// called favoritesJustStored from the two-phase
    /// favourites/rest shape it replaced, which is how a
    /// test came to expect it exactly once), so those
    /// rows leave "Loading…" while the rest of the guide
    /// is still inserting.
    var coverageJustMarked: Bool = false
    var tierJustStored: Bool = false
    /// The parse heartbeat (Dec 11, 2026): programme
    /// elements checked and programmes kept for stored
    /// channels, before anything commits. Without these
    /// the longest stage of a panel guide reported the
    /// coverage count and then silence - Eric's TV at
    /// "6,773 channels covered, doesn't make any
    /// progress" was this stage, unreported.
    var elementsSeen: Int = 0
    var programmesKept: Int = 0
    /// Commit tier in flight (0 before commit).
    var tier: Int = 0
}

/// One guide attempt's stage-by-stage record (Dec 11,
/// 2026): eligible or refused and why, download bytes
/// and seconds, channels listed and covered, parse
/// counts, each tier committed, done or the error
/// verbatim (redacted). Persisted per source, capped,
/// shown in the TV source detail - so "the guide isn't
/// loading" is answered by the screen, with timestamps,
/// instead of another round of guessing which door.
/// Heartbeats go to the live progress label, not here;
/// this is milestones, written from the ingest actor.
nonisolated enum EpgAttemptLogV2 {
    private nonisolated static let lock = NSLock()

    nonisolated static func note(slug: String, _ line: String) {
        lock.lock()
        defer { lock.unlock() }
        let key = "epg.attemptLog.v1.\(slug)"
        var lines = UserDefaults.standard.stringArray(forKey: key) ?? []
        let at = Date().formatted(date: .omitted, time: .standard)
        lines.append("\(at)  \(DiagnosticsRedaction.redact(line))")
        UserDefaults.standard.set(Array(lines.suffix(24)), forKey: key)
    }

    nonisolated static func lines(slug: String) -> [String] {
        UserDefaults.standard.stringArray(
            forKey: "epg.attemptLog.v1.\(slug)") ?? []
    }

    /// Whether a heartbeat record has gone quiet long
    /// enough to call it stalled rather than slow - the
    /// pure rule the tests pin. Two minutes: a 25,000-
    /// element heartbeat on the A8 is seconds of work
    /// even at panel scale, and a commit batch save is
    /// less, so silence past this is a stall, not pace.
    nonisolated static func isStalled(
        lastProgressAt: Date, now: Date, finished: Bool
    ) -> Bool {
        !finished && now.timeIntervalSince(lastProgressAt) > 120
    }
}

/// The outcome of one ingest, as plain values.
struct EpgIngestReport: Equatable, Sendable {
    /// False when the ingest did not run: the playlist
    /// declares no guide URL, or the 30-minute throttle
    /// skipped it (and the call did not force).
    var didRun = false
    /// Programmes stored by this ingest.
    var programmesStored = 0
    /// This playlist's channels the guide covers (their
    /// hasGuideData mark is true after the pass).
    var channelsCovered = 0
    /// Executor probe: recorded inside the ingest's own
    /// passes; the service is a background actor, so a
    /// correct run always reports false — asserted by
    /// EpgProbeTests (B.3.2).
    var ranOnMainThread = false
}

/// Guide-load failures, in plain language (v1's EpgError,
/// verbatim — the text is what lands on the playlist row
/// and in the load centre's failure label).
enum EpgErrorV2: LocalizedError {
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

/// Downloads one URL's bytes for the ingest. The
/// production implementation is EpgGuideFetch.fetchData;
/// the tests substitute a stub.
typealias EpgDataFetcher = @Sendable (
    _ urlString: String, _ authorization: String?,
    _ overrides: PlaylistHeaderOverrides
) async throws -> Data

/// The production guide fetcher: v1's fetchData rules —
/// the URL must be a valid http(s) address, the request
/// carries the app's user agent and the playlist's
/// Authorization header when it has one, the download
/// goes through AuthenticatedFetch (its delegate re-adds
/// Authorization on a same-host redirect, which
/// URLSession.shared strips), and the answer must be
/// HTTP 200 with a non-empty body. Network only — no
/// store — and @concurrent so its synchronous segments
/// run on the global executor whoever calls it (v1's
/// EpgLoader background-pass pattern).
enum EpgGuideFetch {

    @concurrent
    nonisolated static func fetchData(
        urlString: String, authorization: String? = nil,
        overrides: PlaylistHeaderOverrides = .none
    ) async throws -> Data {
        guard let url = URL(string: urlString.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https"
        else {
            throw EpgErrorV2.invalidURL
        }
        var request = URLRequest(
            url: XtreamURL.completingQueryCredentials(url, authorization: authorization),
            timeoutInterval: 60)
        request.setValue("IPTV-iOS/1.0", forHTTPHeaderField: "User-Agent")
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        // Manual overrides over the default User-Agent,
        // empty fields untouched (PlaylistHeaderOverrides).
        overrides.apply(to: &request)
        if let authorization, !authorization.isEmpty {
            request.setValue(authorization, forHTTPHeaderField: "Authorization")
        }
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await AuthenticatedFetch.data(for: request)
        } catch {
            throw EpgErrorV2.requestFailed(underlying: error)
        }
        guard let http = response as? HTTPURLResponse else {
            throw EpgErrorV2.requestFailed(underlying: URLError(.badServerResponse))
        }
        guard http.statusCode == 200 else {
            throw EpgErrorV2.badStatus(http.statusCode)
        }
        guard !data.isEmpty else {
            throw EpgErrorV2.emptyGuide
        }
        return data
    }

    /// The guide as a file, never memory (Dec 10, 2026
    /// EPG streaming): the same request, session, headers
    /// and errors as fetchData, through a download task.
    /// Returns a temp file the caller owns and deletes.
    @concurrent
    nonisolated static func downloadFile(
        urlString: String, authorization: String? = nil,
        overrides: PlaylistHeaderOverrides = .none
    ) async throws -> URL {
        guard let url = URL(string: urlString.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https"
        else { throw EpgErrorV2.invalidURL }
        var request = URLRequest(
            url: XtreamURL.completingQueryCredentials(url, authorization: authorization),
            timeoutInterval: 120)
        request.setValue("IPTV-iOS/1.0", forHTTPHeaderField: "User-Agent")
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        overrides.apply(to: &request)
        if let authorization, !authorization.isEmpty {
            request.setValue(authorization, forHTTPHeaderField: "Authorization")
        }
        let (tempURL, response): (URL, URLResponse)
        do {
            (tempURL, response) = try await AuthenticatedFetch.download(for: request)
        } catch {
            throw EpgErrorV2.requestFailed(underlying: error)
        }
        guard let http = response as? HTTPURLResponse else {
            try? FileManager.default.removeItem(at: tempURL)
            throw EpgErrorV2.requestFailed(underlying: URLError(.badServerResponse))
        }
        guard http.statusCode == 200 else {
            try? FileManager.default.removeItem(at: tempURL)
            throw EpgErrorV2.badStatus(http.statusCode)
        }
        let size = (try? FileManager.default.attributesOfItem(
            atPath: tempURL.path)[.size] as? NSNumber)?.intValue ?? 0
        guard size > 0 else {
            try? FileManager.default.removeItem(at: tempURL)
            throw EpgErrorV2.emptyGuide
        }
        // URLSession's temp file is ours only until we
        // return; move it somewhere with our name on it.
        let owned = FileManager.default.temporaryDirectory
            .appendingPathComponent("epg-\(UUID().uuidString).download")
        try FileManager.default.moveItem(at: tempURL, to: owned)
        return owned
    }
}

/// Which channels' EPG is worth syncing (Eric, Dec 10,
/// 2026: "we also don't need to Sync EPG data for
/// Categories that are disabled"). Hidden categories are
/// per profile and the programme store is shared, so the
/// rule shipped is ANY-profile, exactly:
///
///   A channel is wanted when it is a favourite, OR a
///   kids profile has it approved, OR at least one
///   standard profile has the playlist switched on,
///   hides none of its categories, and - for an adult
///   category - has adult visible.
///
/// Favourites and approvals are unconditional on purpose:
/// a star is a more specific instruction than a hidden
/// category (the scan's own rule), and a parent approving
/// a channel must not find it guideless because another
/// profile hid its category. Kids profiles contribute
/// only their approvals (approved-only means the rest of
/// the catalog is not theirs to want). Narrowing filters
/// - country, Only guide data, favourites-only,
/// hide-unplayable - do not unwant a channel: they are
/// view choices that change by the minute, and a guide
/// fetched against them would owe a refetch per toggle.
/// No profiles at all wants everything (the Default is
/// ensured at launch; this is the defensive floor).
///
/// The filter runs on CHANNELS, pre-match: unwanted
/// channels are not match candidates, so the conservative
/// stages (exact, unambiguous id variants, unambiguous
/// display names) judge ambiguity over the wanted set
/// alone - a wanted channel is never denied a name match
/// because a hidden twin exists. The XMLTV download is
/// still one file per playlist; the saving is match,
/// store and prune work and the store's size.
nonisolated struct EpgProfileWantV2: Equatable, Sendable {
    var isKids: Bool
    var playlistEnabled: Bool
    var adultVisible: Bool
    var hiddenLiveCategories: Set<String>
    var approvedChannelKeys: Set<String>
    var isCurrent: Bool = false
    /// This profile's own stars on the playlist (Dec 11,
    /// 2026). Defaulted, so a want built without them
    /// tiers exactly as the shared table did.
    var favoriteChannelKeys: Set<String> = []
}

nonisolated enum EpgWantedLogicV2 {
    nonisolated static func isWanted(
        channelKey: String, categories: [String],
        profiles: [EpgProfileWantV2], favoriteKeys: Set<String>
    ) -> Bool {
        if profiles.isEmpty { return true }
        if favoriteKeys.contains(channelKey) { return true }
        let isAdult = categories.contains(where: AdultCategoryV2.isAdult)
        return profiles.contains { profile in
            if profile.isKids {
                return profile.approvedChannelKeys.contains(channelKey)
            }
            return profile.playlistEnabled
                && profile.hiddenLiveCategories.isDisjoint(with: categories)
                && (!isAdult || profile.adultVisible)
        }
    }

    /// Whether any profile wants this playlist at all -
    /// a source switched off everywhere (and holding no
    /// kids approval) gets no guide fetch, not a fetch
    /// whose every channel is then skipped.
    nonisolated static func playlistWanted(
        profiles: [EpgProfileWantV2], hasFavorites: Bool
    ) -> Bool {
        if profiles.isEmpty || hasFavorites { return true }
        return profiles.contains {
            $0.isKids ? !$0.approvedChannelKeys.isEmpty : $0.playlistEnabled
        }
    }

    /// Priority tier, 1 first (Eric, Dec 10, 2026:
    /// "prioritize guides in the current profile"; stars
    /// per profile Dec 11, 2026):
    /// 1 the current profile's own favorites it can see,
    /// 2 the current profile's other visible channels,
    /// 3 everyone else's favorites and kids-approved
    ///   channels (a kid, or the other adult, switching
    ///   in finds a guide),
    /// 4 other profiles' visible. Nil is unwanted.
    /// Current first, never current only: `favoriteKeys`
    /// is every profile's stars, and a star exempts its
    /// channel from ITS OWN profile's hidden categories,
    /// not from the adult rule or a switched-off source.
    /// A kids current profile sees only its approvals, so
    /// a kid's star can only ever lead approved channels.
    nonisolated static func tier(
        channelKey: String, categories: [String],
        profiles: [EpgProfileWantV2], favoriteKeys: Set<String>
    ) -> Int? {
        guard isWanted(channelKey: channelKey, categories: categories,
                       profiles: profiles, favoriteKeys: favoriteKeys)
        else { return nil }
        let isAdult = categories.contains(where: AdultCategoryV2.isAdult)
        func visible(_ profile: EpgProfileWantV2) -> Bool {
            if profile.isKids {
                return profile.approvedChannelKeys.contains(channelKey)
            }
            return profile.playlistEnabled
                && (profile.favoriteChannelKeys.contains(channelKey)
                    || profile.hiddenLiveCategories.isDisjoint(with: categories))
                && (!isAdult || profile.adultVisible)
        }
        if let current = profiles.first(where: \.isCurrent) {
            if current.favoriteChannelKeys.contains(channelKey),
               visible(current) { return 1 }
            if visible(current) { return 2 }
        }
        if favoriteKeys.contains(channelKey) || profiles.contains(where: {
            $0.isKids && $0.approvedChannelKeys.contains(channelKey)
        }) { return 3 }
        return 4
    }
}

// MARK: - The service

actor EpgIngestService {
    private let container: ModelContainer
    let probe = ExecutorProbe()
    /// Tests substitute small fixtures as Data; production
    /// is nil and downloads to a file (EpgStreamingV2).
    private let fetchData: EpgDataFetcher?
    private var inFlight: [String: (task: Task<EpgIngestReport, Error>, token: UUID)] = [:]

    init(container: ModelContainer,
         fetchData: EpgDataFetcher? = nil) {
        self.container = container
        self.fetchData = fetchData
    }

    // MARK: Ingest (single-flight per slug)

    /// Ingest one playlist's guide. A second caller for a
    /// slug already in flight joins the running ingest and
    /// awaits its report (B.3.4) — guides are megabytes,
    /// and two parses of the same one help no one. Only
    /// the job itself clears its registry entry
    /// (token-checked, in its own defer). A caller that
    /// stops waiting only abandons the wait; the ingest
    /// keeps going, as the channel ingest's does.
    ///
    /// Throws on a fetch failure (the error is also
    /// stamped on the playlist row); a throttled or
    /// guide-less playlist returns a report with
    /// didRun == false instead of throwing.
    func ingest(
        input: EpgIngestInput,
        force: Bool = false,
        progress: (@Sendable (EpgIngestProgress) -> Void)? = nil
    ) async throws -> EpgIngestReport {
        if let running = inFlight[input.slug], !running.task.isCancelled {
            return try await running.task.value
        }
        let token = UUID()
        let job = Task<EpgIngestReport, Error> { [weak self] in
            defer {
                Task { [weak self] in
                    await self?.clearInFlight(slug: input.slug, token: token)
                }
            }
            guard let self else { throw CancellationError() }
            return try await self.runIngest(input: input, force: force, progress: progress)
        }
        inFlight[input.slug] = (task: job, token: token)
        return try await job.value
    }

    private func clearInFlight(slug: String, token: UUID) {
        if inFlight[slug]?.token == token {
            inFlight[slug] = nil
        }
    }

    /// One guide address to a plain-XML temp file:
    /// download to disk (or the tests' fixture), gunzip
    /// window by window when the magic bytes say so. A
    /// corrupt gzip throws emptyGuide - yesterday's
    /// programmes stay.
    private func guideFile(
        _ urlString: String, _ authorization: String?,
        _ overrides: PlaylistHeaderOverrides
    ) async throws -> URL {
        let downloaded: URL
        if let fetchData {
            let data = try await fetchData(urlString, authorization, overrides)
            downloaded = FileManager.default.temporaryDirectory
                .appendingPathComponent("epg-\(UUID().uuidString).download")
            try data.write(to: downloaded)
        } else {
            downloaded = try await EpgGuideFetch.downloadFile(
                urlString: urlString, authorization: authorization,
                overrides: overrides)
        }
        guard EpgFileV2.isGzip(fileURL: downloaded) else { return downloaded }
        let plain = downloaded.appendingPathExtension("xml")
        guard EpgFileV2.gunzip(from: downloaded, to: plain) else {
            try? FileManager.default.removeItem(at: downloaded)
            try? FileManager.default.removeItem(at: plain)
            throw EpgErrorV2.emptyGuide
        }
        try? FileManager.default.removeItem(at: downloaded)
        return plain
    }

    private func runIngest(
        input: EpgIngestInput,
        force: Bool,
        progress: (@Sendable (EpgIngestProgress) -> Void)?
    ) async throws -> EpgIngestReport {
        probe.record()
        var report = EpgIngestReport(
            ranOnMainThread: probe.lastRunOnMainThread ?? true)
        guard !input.epgURL.isEmpty else { return report }

        let slug = input.slug
        let context = ModelContext(container)
        let row = playlistRow(slug: slug, in: context)

        // The 30-minute throttle, read off the row itself
        // (the freshest stamp, not the caller's snapshot).
        // A source no profile wants gets no fetch at all
        // (EpgWantedLogicV2) - verified here, in the one
        // ingest, rather than assumed of every caller:
        // the launch refresh read only the row's own
        // isEnabled, which per-profile switches can all
        // override. A manual Refresh guide on such a
        // source is likewise a no-op until a profile
        // switches it on.
        let wants = profileWants(slug: slug, row: row, in: context)
        let favoriteKeys = favoriteChannelKeys(slug: slug, in: context)
        EpgAttemptLogV2.note(slug: slug,
            "Guide attempt started\(force ? " (forced)" : "").")
        guard EpgWantedLogicV2.playlistWanted(
            profiles: wants, hasFavorites: !favoriteKeys.isEmpty)
        else {
            EpgAttemptLogV2.note(slug: slug,
                "Refused: no profile has this source switched on and it has no favorites.")
            return report
        }
        if !force, row?.epgRefetchOwed != true,
           // A guide fetched against a partial catalog is
           // not throttled once the channels finish
           // (Dec 11, 2026): the stamp comparison is the
           // debt, and 30 minutes of missing programmes
           // for channels now stored helps nobody.
           !EpgFetchEligibilityV2.guidePredatesChannels(
            guideLoadedAt: row?.epgLastFetchedAt,
            channelsLoadedAt: row?.lastFetchedAt),
           let last = row?.epgLastFetchedAt,
           Date().timeIntervalSince(last) < EpgIngestConstants.autoRefreshInterval {
            EpgAttemptLogV2.note(slug: slug,
                "Skipped: fetched \(Int(Date().timeIntervalSince(last) / 60)) minutes ago (30-minute automatic throttle; Refresh guide forces it).")
            return report
        }

        do {
            // The guide URL belongs to this playlist, so
            // it gets the playlist's sign-in too — resolved
            // here, at fetch time (B.8.2).
            let authorization = KeychainHelper.authorizationHeader(
                kind: input.authKind,
                username: input.authUsername,
                secret: KeychainHelper.playlistSecret(forSlug: slug))

            // The guide is a file (Dec 10, 2026 EPG
            // streaming, EpgStreamingV2): download to disk,
            // gunzip in windows, channel index off the head.
            // Programmes stream later, once matching knows
            // which channels are wanted and which tier each
            // commits in. The ".gz"-stripped retry now keys
            // on the channel index alone (a guide with
            // programmes but no channels is not XMLTV; the
            // old both-empty rule needed the whole parse in
            // memory to ask).
            let now = Date()
            var guideURL = try await guideFile(
                input.epgURL, authorization, input.headerOverrides)
            var guideChannels = EpgParserV2.parseChannelIndex(fileURL: guideURL)
            if guideChannels.isEmpty && input.epgURL.hasSuffix(".gz") {
                let retryURL = try await guideFile(
                    String(input.epgURL.dropLast(".gz".count)), authorization,
                    input.headerOverrides)
                let retryChannels = EpgParserV2.parseChannelIndex(fileURL: retryURL)
                if retryChannels.isEmpty {
                    try? FileManager.default.removeItem(at: retryURL)
                } else {
                    try? FileManager.default.removeItem(at: guideURL)
                    guideURL = retryURL
                    guideChannels = retryChannels
                }
            }
            defer { try? FileManager.default.removeItem(at: guideURL) }
            let guideBytes = (try? FileManager.default.attributesOfItem(
                atPath: guideURL.path)[.size] as? NSNumber)?.intValue ?? 0
            EpgAttemptLogV2.note(slug: slug,
                "Downloaded \((guideBytes / 1_048_576).formatted()) MB in \(Int(Date().timeIntervalSince(now))) s; guide lists \(guideChannels.count.formatted()) channels.")
            // Match the guide to this playlist's channels in
            // one pure pass (EpgMatchLogicV2: exact, then
            // unambiguous id variants, then unambiguous
            // display names). Candidates are this playlist's
            // light channel values, paged off the store on
            // this actor - ingest work, never a view path.
            let allCandidates = channelCandidates(slug: slug, in: context)
            // Wanted channels only, pre-match (see
            // EpgWantedLogicV2). Unwanted channels lose
            // their coverage mark below and their stored
            // programmes in the delete - the cleanup is the
            // ordinary per-load delete, bounded in id
            // chunks on this actor, no separate sweep.
            let candidates = allCandidates.filter {
                EpgWantedLogicV2.isWanted(
                    channelKey: $0.key,
                    categories: $0.categoryKeys.split(separator: ";")
                        .map { String($0) },
                    profiles: wants, favoriteKeys: favoriteKeys)
            }
            let skippedChannels = allCandidates.count - candidates.count
            let match = EpgMatchLogicV2.match(
                channels: candidates, guide: guideChannels)
            let storedKeys = EpgMatchLogicV2.storedKeysByGuideId(
                channels: candidates, result: match)

            // INDEX PASS FIRST: mark coverage on this
            // playlist's channels now — the Guide's
            // guide-data filter and badges are correct from
            // the start of the load, and the marks stand
            // even if the programme ingest below fails.
            let covered = markCoverage(match: match, slug: slug, in: context)
            report.channelsCovered = covered
            progress?(EpgIngestProgress(
                coveredChannels: covered, programmesStored: 0,
                coverageJustMarked: true))
            EpgAttemptLogV2.note(slug: slug,
                "\(covered.formatted()) channels covered; reading programs now.")

            // Only this playlist's channels lose their old
            // programmes, and only programmes for those
            // channels are stored (unknown ids skipped).
            //
            // FAVOURITES FIRST (FavoritesFirstV2, Eric Dec
            // 10), and the honest shape of it here: the
            // guide is one file and both parse passes above
            // already ran over the whole of it, so what can
            // be ordered is the COMMIT — which is not
            // nothing, because the old order deleted every
            // stored programme first and then inserted in
            // file order, leaving the channels the user
            // watches blank for however long a panel-sized
            // guide took to insert. Now the stars' old
            // programmes go and their new ones land first,
            // the Guide rebuilds on that commit, and only
            // then does the rest lose its old rows — so a
            // cancel or a kill mid-guide also leaves the
            // not-yet-reached channels showing yesterday's
            // programmes instead of nothing. The partition
            // is one pass over entries already in memory;
            // no second parse, no new copy of the file.
            // Old programmes go for every stored key this
            // playlist owns (its tvgKeys plus any guide id a
            // name match just stamped); new ones land under
            // the matched stored key, so a variant or name
            // match shows in the grid exactly like an exact
            // one. Unmatched guide ids are still never stored.
            let knownIds = Set(allCandidates.map(\.tvgKey).filter { !$0.isEmpty })
                .union(storedKeys.values.flatMap { $0 })
            // Tiered commits (Dec 10, 2026): the file was
            // already downloaded and parsed whole by the
            // existing two passes - that memory shape is
            // unchanged, no sort copy added - so priority
            // orders the WRITES: each tier's old programmes
            // go, its new ones land, the Guide rebuilds,
            // then the next tier. A cancel or kill leaves
            // unreached tiers showing yesterday's
            // programmes, and rows owed in a later tier keep
            // saying Loading... because the load centre
            // still reports the guide stage. Unwanted and
            // unmatched ids are deleted last, with tier 4's
            // leftovers, so cleanup never blanks a row the
            // current profile is watching.
            var tierByStoredKey: [String: Int] = [:]
            // The stars' stored keys, whatever tier each
            // lands in: a star is only tier 1 when it is the
            // CURRENT profile's and visible to it — another
            // profile's star, an adult star with adult
            // hidden, or any star when no profile is current
            // commits in tier 3, and the load centre's
            // "favorites in" count must still say it landed.
            var favoriteStoredKeys: Set<String> = []
            for candidate in candidates {
                guard let tier = EpgWantedLogicV2.tier(
                    channelKey: candidate.key,
                    categories: candidate.categoryKeys
                        .split(separator: ";").map { String($0) },
                    profiles: wants, favoriteKeys: favoriteKeys)
                else { continue }
                let storedKey = candidate.tvgKey.isEmpty
                    ? match.guideIdByChannelKey[candidate.key] ?? ""
                    : candidate.tvgKey
                guard !storedKey.isEmpty else { continue }
                tierByStoredKey[storedKey] = min(
                    tierByStoredKey[storedKey] ?? tier, tier)
                if favoriteKeys.contains(candidate.key) {
                    favoriteStoredKeys.insert(storedKey)
                }
            }
            // Stream the programmes into per-tier spill
            // files (EpgStreamingV2). Nothing is deleted
            // until the parse has succeeded whole: a
            // corrupt or truncated guide throws here and
            // yesterday's programmes stay, where the old
            // shape parsed to an empty array and then
            // deleted every tier anyway.
            let spill = EpgTierSpillV2()
            defer { spill.discard() }
            let parseStarted = Date()
            let parsed = EpgParserV2.parse(
                fileURL: guideURL, now: now,
                acceptedChannelIds: Set(storedKeys.keys),
                onHeartbeat: { seen, kept in
                    progress?(EpgIngestProgress(
                        coveredChannels: covered, programmesStored: 0,
                        elementsSeen: seen, programmesKept: kept))
                }) { batch in
                for entry in batch {
                    for storedKey in storedKeys[entry.channelId] ?? [] {
                        var placed = entry
                        placed.channelId = storedKey
                        spill.add(placed, tier: tierByStoredKey[storedKey] ?? 4)
                    }
                }
            }
            spill.finishWriting()
            EpgAttemptLogV2.note(slug: slug,
                "Read \(parsed.count.formatted()) programs for your channels in \(Int(Date().timeIntervalSince(parseStarted))) s\(parsed.ok ? "" : " - the file did not parse whole, keeping the old guide"); storing by priority.")
            guard parsed.ok else { throw EpgErrorV2.emptyGuide }
            var stored = 0
            var favoritesStored = 0
            var reachedIds: Set<String> = []
            for tier in 1...4 {
                if Task.isCancelled { break }
                let ids = Set(tierByStoredKey.filter { $0.value == tier }.keys)
                if ids.isEmpty, !FileManager.default.fileExists(
                    atPath: spill.fileURL(tier: tier).path) { continue }
                deleteProgrammes(forChannelIds: ids, in: context)
                reachedIds.formUnion(ids)
                try spill.readBatches(tier: tier) { batch in
                    stored = try insertProgrammes(
                        batch, fetchedAt: now, in: context,
                        startingAt: stored) { total in
                        progress?(EpgIngestProgress(
                            coveredChannels: covered, programmesStored: total,
                            favoritesStored: favoritesStored,
                            programmesKept: parsed.count, tier: tier))
                    }
                }
                // Stars reached so far, in whichever tier
                // they committed — not tier 1's headcount
                // (see favoriteStoredKeys above; the old
                // `tier == 1` rule reported zero favourites
                // in whenever no star was the current
                // profile's visible one).
                favoritesStored =
                    reachedIds.intersection(favoriteStoredKeys).count
                // Rebuild cue per tier: current-profile rows
                // fill first, visibly, not at the end.
                progress?(EpgIngestProgress(
                    coveredChannels: covered, programmesStored: stored,
                    favoritesStored: favoritesStored,
                    tierJustStored: true,
                    programmesKept: parsed.count, tier: tier))
                EpgAttemptLogV2.note(slug: slug,
                    "Priority \(tier) of 4 stored: \(stored.formatted()) programs in so far.")
            }
            if !Task.isCancelled {
                deleteProgrammes(
                    forChannelIds: knownIds.subtracting(reachedIds),
                    in: context)
            }

            try Task.checkCancellation()

            // Success stamps: the guide stage's facts, on
            // the row this service fetched at the start.
            if let row {
                row.epgLastFetchedAt = now
                row.epgLastFetchError = nil
                row.epgGuideChannelCount = match.guideChannelCount
                row.epgMatchedByVariantCount = match.idVariantCount
                row.epgMatchedByNameCount = match.byNameCount
                row.epgSkippedChannelCount = skippedChannels
                row.epgRefetchOwed = false
                try? context.save()
            }
            EpgAttemptLogV2.note(slug: slug,
                "Done: \(stored.formatted()) programs stored for \(covered.formatted()) channels, \(Int(Date().timeIntervalSince(now))) s in all.")
            report.didRun = true
            report.programmesStored = stored
            report.ranOnMainThread = probe.lastRunOnMainThread ?? true
            return report
        } catch {
            // A stopped load is not a failed one: no error
            // is recorded (the stored programmes and the
            // coverage marks stay as they are).
            if error is CancellationError {
                EpgAttemptLogV2.note(slug: slug, "Cancelled before it finished.")
                throw error
            }
            EpgAttemptLogV2.note(slug: slug,
                "Failed: \(error.localizedDescription)")
            stampGuideError(slug: slug, message: error.localizedDescription)
            throw error
        }
    }

    // MARK: Prune

    /// Drop programmes that ended more than an hour ago,
    /// so the store does not grow with every refresh —
    /// bounded batches (fetch-limit, delete, save, repeat),
    /// never one whole-stale-set fetch. Returns how many
    /// were pruned. Called once per guide phase by the
    /// load flow, as v1's refreshAll pruned before its
    /// per-playlist refreshes.
    @discardableResult
    func pruneStaleProgrammes() async -> Int {
        probe.record()
        let context = ModelContext(container)
        let cutoff = Date().addingTimeInterval(-3600)
        var pruned = 0
        while true {
            var descriptor = FetchDescriptor<ProgrammeV2>(
                predicate: #Predicate { $0.end < cutoff })
            descriptor.fetchLimit = EpgIngestConstants.batchSize
            let stored = (try? context.fetch(descriptor)) ?? []
            if stored.isEmpty { break }
            for programme in stored {
                context.delete(programme)
            }
            try? context.save()
            pruned += stored.count
            if stored.count < EpgIngestConstants.batchSize { break }
        }
        return pruned
    }

    // MARK: Passes (the actor's own context)

    private func playlistRow(slug: String, in context: ModelContext) -> PlaylistV2? {
        (try? context.fetch(FetchDescriptor<PlaylistV2>(
            predicate: #Predicate { $0.slug == slug })))?.first
    }

    /// Coverage marking, scoped to the playlist's own
    /// channels, from the match pass's verdict (exact, id
    /// variant or name - EpgMatchLogicV2): a channel the
    /// guide no longer matches loses a stale mark, and
    /// another playlist's channels are never touched. Only
    /// rows whose value changes are written; saved per
    /// chunk so the marks are visible before the programme
    /// ingest that follows. Returns the covered count.
    private func markCoverage(
        match: EpgMatchResultV2, slug: String, in context: ModelContext
    ) -> Int {
        probe.record()
        var descriptor = FetchDescriptor<ChannelV2>(
            predicate: #Predicate { $0.playlistSlug == slug },
            sortBy: [SortDescriptor(\.key)])
        descriptor.propertiesToFetch = [\.key, \.tvgKey, \.hasGuideData]
        var covered = 0
        var offset = 0
        while true {
            descriptor.fetchOffset = offset
            descriptor.fetchLimit = EpgIngestConstants.batchSize
            let rows = (try? context.fetch(descriptor)) ?? []
            if rows.isEmpty { break }
            var dirty = false
            for channel in rows {
                let guideId = match.guideIdByChannelKey[channel.key]
                if guideId != nil { covered += 1 }
                if channel.hasGuideData != (guideId != nil) {
                    channel.hasGuideData = guideId != nil
                    dirty = true
                }
                // A name-matched channel the playlist gave no
                // id takes the guide's, or its programmes have
                // no key to land under. Only ever fills an
                // empty key; a playlist-given id is never
                // overwritten here.
                if channel.tvgKey.isEmpty, let guideId {
                    channel.tvgKey = guideId
                    dirty = true
                }
            }
            if dirty { try? context.save() }
            offset += rows.count
            if rows.count < EpgIngestConstants.batchSize { break }
        }
        return covered
    }

    /// This playlist's channels as match candidates: light
    /// values, paged, on this actor. Tens of thousands of
    /// small values at panel scale - the same order as the
    /// id set this replaced, plus names.
    private func channelCandidates(
        slug: String, in context: ModelContext
    ) -> [EpgChannelCandidateV2] {
        probe.record()
        var descriptor = FetchDescriptor<ChannelV2>(
            predicate: #Predicate { $0.playlistSlug == slug },
            sortBy: [SortDescriptor(\.key)])
        descriptor.propertiesToFetch = [\.key, \.name, \.tvgKey, \.categoryKeys]
        var candidates: [EpgChannelCandidateV2] = []
        var offset = 0
        while true {
            descriptor.fetchOffset = offset
            descriptor.fetchLimit = EpgIngestConstants.batchSize
            let rows = (try? context.fetch(descriptor)) ?? []
            if rows.isEmpty { break }
            candidates.append(contentsOf: rows.map {
                EpgChannelCandidateV2(
                    key: $0.key, name: $0.name, tvgKey: $0.tvgKey,
                    categoryKeys: $0.categoryKeys)
            })
            offset += rows.count
            if rows.count < EpgIngestConstants.batchSize { break }
        }
        return candidates
    }


    /// Every profile's want, as values (EpgWantedLogicV2):
    /// user-scale, read on this actor. The active
    /// profile's row is current because the sync push
    /// saves the screen's toggles into it on every change,
    /// and hidden categories and approvals write the row
    /// directly. Kids approvals are scoped to this
    /// playlist's keys.
    private func profileWants(
        slug: String, row: PlaylistV2?, in context: ModelContext
    ) -> [EpgProfileWantV2] {
        let profiles = (try? context.fetch(
            FetchDescriptor<ViewingProfileV2>())) ?? []
        // Every profile's stars on this playlist, one
        // user-scale read, grouped once.
        var starsByProfile: [String: Set<String>] = [:]
        for row in (try? context.fetch(FetchDescriptor<FavoriteV2>())) ?? [] {
            let channel = row.contentKey.isEmpty ? row.key : row.contentKey
            if FavoritesScopeV2.slug(ofChannelKey: channel) == slug {
                starsByProfile[row.profileId, default: []].insert(channel)
            }
        }
        return profiles.map { profile in
            let settings = profile.settings
            return EpgProfileWantV2(
                isKids: settings.kind == .kids,
                // The same rule the Guides read: a source
                // nobody switched on for this profile owes
                // it no guide data either.
                playlistEnabled: SourceEnablementV2.isEnabled(
                    explicit: settings.sourceEnabled[slug],
                    rowEnabled: row?.isEnabled ?? true,
                    addedByProfileId: row?.addedByProfileId ?? "",
                    profileId: profile.id),
                adultVisible: ProfileKindV2.effectiveAdultVisible(
                    setting: settings.adultVisible,
                    kindRaw: settings.kindRaw),
                hiddenLiveCategories: HiddenCategoriesV2.names(
                    settings.hiddenCategories, kind: .live)[slug] ?? [],
                approvedChannelKeys: Set(settings.approvedChannelKeys
                    .filter { FavoritesScopeV2.slug(ofChannelKey: $0) == slug }),
                isCurrent: profile.id == ProfileStoreV2.activeProfileId,
                favoriteChannelKeys: starsByProfile[profile.id] ?? [])
        }
    }

    /// This playlist's starred channel KEYS (the wanted
    /// rule's currency; favoriteChannelIds below is the
    /// guide-id spelling the commit order needs).
    private func favoriteChannelKeys(
        slug: String, in context: ModelContext
    ) -> Set<String> {
        let rows = (try? context.fetch(FetchDescriptor<FavoriteV2>())) ?? []
        // Channel keys, every profile's: the wanted rule
        // is any-profile, and the composite row key would
        // match no channel at all.
        return Set(rows.map { $0.contentKey.isEmpty ? $0.key : $0.contentKey }
            .filter { FavoritesScopeV2.slug(ofChannelKey: $0) == slug })
    }

    /// Insert programme entries in bounded batches, a save
    /// per batch, reporting the running total (this run's,
    /// favourites and rest together) as each lands.
    /// Returns the new total.
    private func insertProgrammes(
        _ entries: [EpgProgrammeEntryV2], fetchedAt: Date,
        in context: ModelContext, startingAt stored: Int,
        report: (Int) -> Void
    ) throws -> Int {
        var total = stored
        for start in stride(from: 0, to: entries.count, by: EpgIngestConstants.batchSize) {
            try Task.checkCancellation()
            probe.record()
            let end = min(start + EpgIngestConstants.batchSize, entries.count)
            for entry in entries[start..<end] {
                context.insert(ProgrammeV2(
                    channelId: entry.channelId,
                    title: entry.title,
                    desc: entry.desc,
                    start: entry.start,
                    end: entry.end,
                    fetchedAt: fetchedAt))
            }
            try context.save()
            total = stored + end
            report(total)
        }
        return total
    }

    /// Delete stored programmes for a set of channel ids,
    /// in id chunks (see idChunkSize) with a save per
    /// chunk — the fetch is predicate-bounded to those
    /// ids, never a whole-guide-store scan.
    private func deleteProgrammes(forChannelIds ids: Set<String>, in context: ModelContext) {
        for chunk in Self.idChunks(ids) {
            guard let stored = try? context.fetch(FetchDescriptor<ProgrammeV2>(
                predicate: #Predicate { chunk.contains($0.channelId) }
            )) else { continue }
            if stored.isEmpty { continue }
            for programme in stored {
                context.delete(programme)
            }
            try? context.save()
        }
    }

    /// Record a guide failure on the playlist row — on a
    /// fresh context, so the stamp lands even when the
    /// ingest's own context is the thing that failed.
    private func stampGuideError(slug: String, message: String) {
        let context = ModelContext(container)
        guard let row = playlistRow(slug: slug, in: context) else { return }
        row.epgLastFetchError = message
        try? context.save()
    }

    /// A channel-id set split into chunks small enough
    /// for one predicate IN list each (v1: idChunks).
    private static func idChunks(_ ids: Set<String>) -> [Set<String>] {
        guard ids.count > EpgIngestConstants.idChunkSize else {
            return ids.isEmpty ? [] : [ids]
        }
        let list = Array(ids)
        return stride(from: 0, to: list.count, by: EpgIngestConstants.idChunkSize).map {
            Set(list[$0..<min($0 + EpgIngestConstants.idChunkSize, list.count)])
        }
    }
}
