// GuideLoadRunner.swift
//
// The v2 Guide's load coordination — Milestone 4 of the
// rebuild (docs/REBUILD.md B.7): v1 GuideView's
// startLoad / runLoad / refreshAll flow, lifted out of
// the view into an observable object the view (and the
// tests) drive, over the v2 plumbing:
//
//   fetch (GuidePlaylistFetch — v1's fetchText rule:
//   HTTP 200 + #EXTM3U, auth resolved at fetch time)
//     → IngestService.refresh (M2's actor: parse + diff,
//       single-flight per slug)
//     → the playlist row's stamps (lastFetchedAt /
//       lastFetchError) on a user-scale context (B.3.3)
//     → progress into the GuideLoadCenter (M4a) and a
//       finished signal the view turns into its refresh
//       epoch bump.
//
// Two v1 behaviours are deliberately NOT here yet, and
// the surfaces already account for both:
//   - The guide (EPG) phase. v1 ran EpgLoader after the
//     channel phase; v2's EPG ingest is M8. Until then a
//     source whose channels are in rests at guidePending
//     in the load centre — the state that centre was
//     designed to show — and the empty state's Load
//     action runs this same runner (channels phase).
//   - Ingest progress counts. M2's IngestService reports
//     a finished IngestReport, not a per-chunk feed, so
//     the centre hears stage-level reports (loading at
//     start, finished at end) and the bar reads "Loading
//     channels…" without a count. A progress feed, if a
//     later milestone adds one to the ingest service,
//     reports through the same centre calls.
//
// Cancellation, honestly: Cancel stops the runner's
// tracked job — the fetch and the wait end. An ingest
// job the service already started for that slug is the
// service's own task and completes in the background
// (IngestService exposes no cancel hook); its rows land,
// no stamp is written by the cancelled run, and the
// offer returns on the next rebuild — the same edge v1
// documented for its view job vs loader job split.
//
// The fetch seam: the runner takes its text fetcher as a
// closure so the tests drive the whole flow with a stub
// (no network in the test target). The production
// fetcher is GuidePlaylistFetch below.

import Combine
import Foundation
import SwiftData

/// Downloads one playlist's text for the runner.
/// (PlaylistV2 is a @Model and not Sendable; the runner
/// is @MainActor and every fetch call happens there, as
/// v1's @MainActor PlaylistLoader did.)
typealias GuideTextFetcher = @MainActor (PlaylistV2) async throws -> String

@MainActor
final class GuideLoadRunner: ObservableObject {
    /// A tracked load job is running. The Guide shows its
    /// full-screen loading state only when this is true
    /// AND nothing is stored yet (the view knows the
    /// stored count; the runner doesn't read the catalog).
    @Published private(set) var isLoading = false
    /// The missing-load flow specifically is running
    /// (its single-flight guard).
    @Published private(set) var isLoadingMissing = false
    /// The last load failure's plain-language message,
    /// for the empty state's error form. Cleared at the
    /// start of a full refresh.
    @Published private(set) var loadError: String?
    /// The result of the last full refresh, e.g.
    /// "Riverman: 12 added, 3 updated, 1 removed" —
    /// shown under the filter bar until the next refresh.
    @Published private(set) var refreshMessage: String?

    private let container: ModelContainer
    private let ingest: IngestService
    private let center: GuideLoadCenter
    private let fetchText: GuideTextFetcher

    /// Called once when a load flow finishes (success,
    /// failure, or cancellation): rows may have been
    /// updated in place without any count changing, so
    /// the view bumps its refresh epoch and rebuilds.
    /// Set by the view; observed by the tests.
    var onLoadsFinished: (() -> Void)?

    /// Called as each playlist inside a load flow lands
    /// (a successful fetch + ingest + stamp for that
    /// slug): the view bumps its load-progress tick, so
    /// the scan cache key moves and channels pop in per
    /// playlist rather than per flow. (Declared here in
    /// M5: M4's GuideServicesV2 already sets this hook,
    /// but the runner never declared it — the M4 pair
    /// could not have compiled together. The hook and
    /// its call site land with the hosting milestone
    /// that first wires the two together.)
    var onPlaylistLoaded: ((String) -> Void)?

    private var job: Task<Void, Never>?
    private var jobGeneration = 0

    init(container: ModelContainer,
         center: GuideLoadCenter,
         fetchText: @escaping GuideTextFetcher = { playlist in
             try await GuidePlaylistFetch.fetchText(for: playlist)
         }) {
        self.container = container
        self.ingest = IngestService(container: container)
        self.center = center
        self.fetchText = fetchText
    }

    // MARK: - Entry points (the Guide's buttons)

    /// THE missing-load entry point: every Load / Retry
    /// runs through here — the load bar's aggregate Load,
    /// its per-source Load / Retry (a one-source target
    /// list), and the empty state's "Load guide data".
    /// One flow, so they can never drift apart. A start
    /// while a missing load is already running is a
    /// no-op (v1's guard): a double-tap must not cancel
    /// the load it duplicates.
    func startLoad(for targets: [PlaylistV2], guideIsEmpty: Bool) {
        guard !isLoadingMissing else { return }
        startJob { await self.runLoad(for: targets, guideIsEmpty: guideIsEmpty) }
    }

    /// Pull-to-refresh / the toolbar Refresh: refresh
    /// every target, report each one's summary line, and
    /// surface any failure afterwards (in loadError, set
    /// by loadOne). Takes over from whatever job is
    /// running, as v1's refreshAll did.
    func refreshAll(targets: [PlaylistV2]) {
        startJob { await self.performRefreshAll(targets: targets) }
    }

    /// Start the tracked job, cancelling the previous
    /// one. The generation guard keeps an older job's
    /// cleanup from clearing a newer job's handle.
    private func startJob(_ work: @escaping () async -> Void) {
        job?.cancel()
        jobGeneration += 1
        let generation = jobGeneration
        job = Task {
            await work()
            if generation == self.jobGeneration { self.job = nil }
        }
    }

    /// Await the tracked job, if any. A test seam (the
    /// flows above are fire-and-forget for the view,
    /// which observes state instead).
    func waitForCurrentJob() async {
        await job?.value
    }

    /// Stop the tracked job (the load bar's Cancel). See
    /// the file header for exactly what this does and
    /// does not stop.
    func cancel() {
        job?.cancel()
    }

    // MARK: - The missing load

    /// The missing load itself, scoped to `targets`: any
    /// of them whose first channel load never finished
    /// (lastFetchedAt still nil — including one with
    /// channels already stored from an interrupted load:
    /// the refresh diffs against the stored rows, so
    /// resuming keeps them). Called only from a Load /
    /// Retry tap — never automatically at launch (a load
    /// that was interrupted must not restart itself on
    /// every open; the Guide shows what's stored and
    /// offers the load). Single-flight via isLoadingMissing:
    /// a second start while one runs is a no-op.
    private func runLoad(for targets: [PlaylistV2], guideIsEmpty: Bool) async {
        guard !isLoadingMissing else { return }
        isLoadingMissing = true
        defer {
            isLoadingMissing = false
            onLoadsFinished?()
        }
        let missing = targets.filter { $0.lastFetchedAt == nil }
        guard !missing.isEmpty else { return }
        // The full-screen loading state only when there
        // is nothing stored to show: a resumed load keeps
        // the stored channels on screen, with the load
        // bar above them, instead of blanking the Guide.
        isLoading = guideIsEmpty
        defer { isLoading = false }
        for playlist in missing {
            if Task.isCancelled { break }
            await loadOne(playlist)
        }
    }

    // MARK: - Full refresh

    private func performRefreshAll(targets: [PlaylistV2]) async {
        isLoading = true
        loadError = nil
        refreshMessage = nil
        defer {
            isLoading = false
            onLoadsFinished?()
        }
        for playlist in targets {
            if Task.isCancelled { break }
            if let report = await loadOne(playlist) {
                let line = "\(playlist.name): \(report.summary)"
                refreshMessage = refreshMessage.map { $0 + " · " + line } ?? line
            }
        }
        // A failure along the way has already set
        // loadError (in loadOne): a refresh that failed
        // for one source says so even though the others
        // refreshed fine. (v1 re-read the rows' stored
        // errors here; the runner tracks its own, because
        // the rows it was handed belong to the view's
        // context and may not have re-fetched yet.)
    }

    // MARK: - One playlist

    /// Fetch + ingest one playlist, reporting into the
    /// centre and stamping its row. Returns the ingest
    /// report on success; on failure the row carries the
    /// error (and loadError mirrors it), and on
    /// cancellation nothing is stamped and no error is
    /// recorded — the old rows stay and the offer returns.
    private func loadOne(_ playlist: PlaylistV2) async -> IngestReport? {
        let slug = playlist.slug
        center.report(
            slug: slug,
            progress: SourceLoadProgressV2(stage: .loadingChannels))
        defer { center.finish(slug: slug) }
        do {
            let text = try await fetchText(playlist)
            try Task.checkCancellation()
            let report = try await ingest.refresh(
                input: IngestPlaylistInput(playlist: playlist), text: text)
            try Task.checkCancellation()
            stamp(slug: slug, fetchedAt: Date(), error: nil)
            onPlaylistLoaded?(slug)
            return report
        } catch is CancellationError {
            return nil
        } catch {
            if Task.isCancelled { return nil }
            let message = error.localizedDescription
            stamp(slug: slug, fetchedAt: nil, error: message)
            loadError = message
            return nil
        }
    }

    /// Write one playlist row's load stamps on a fresh
    /// user-scale context (B.3.3: playlist rows are
    /// user-scale; the catalog contexts belong to the
    /// services). A nil fetchedAt leaves the previous
    /// stamp alone — a failed refresh must not make a
    /// loaded source look never-loaded.
    private func stamp(slug: String, fetchedAt: Date?, error: String?) {
        let context = ModelContext(container)
        let row = (try? context.fetch(FetchDescriptor<PlaylistV2>(
            predicate: #Predicate { $0.slug == slug })))?.first
        guard let row else { return }
        if let fetchedAt { row.lastFetchedAt = fetchedAt }
        row.lastFetchError = error
        try? context.save()
    }
}

// MARK: - Playlist fetch

/// Download one playlist's text, v1's fetchText rule
/// (PlaylistLoader): the request is built by XtreamURL
/// (an Xtream get.php URL keeps its query and gets no
/// Basic header when its credentials are already in the
/// query; a bare server address is constructed into a
/// get.php URL from the saved sign-in when it can be, and
/// refused plainly when it can't), the response must be
/// HTTP 200 and a real #EXTM3U file, and every failure is
/// a PlaylistValidationError whose text names the host
/// and the cause.
///
/// The one v2 difference is where the Authorization
/// header comes from: it is resolved HERE, at fetch time,
/// from the playlist's auth kind + username and the
/// Keychain secret (B.8.2) — the value exists only in
/// this request, never on a stored row.
enum GuidePlaylistFetch {

    static func fetchText(for playlist: PlaylistV2) async throws -> String {
        let authorization = KeychainHelper.authorizationHeader(
            kind: playlist.authKind,
            username: playlist.authUsername,
            secret: KeychainHelper.playlistSecret(forSlug: playlist.slug))
        return try await fetchText(urlString: playlist.url, authorization: authorization)
    }

    static func fetchText(urlString: String, authorization: String?) async throws -> String {
        guard let request = XtreamURL.request(urlString: urlString, authorization: authorization, timeout: 30),
              let url = request.url
        else {
            throw PlaylistValidationError.invalidURL
        }
        if XtreamURL.isPlayerAPI(url) {
            throw PlaylistValidationError.notXtreamAPI
        }
        let step = "Refreshing this playlist"
        let host = XtreamURL.hostDescription(url)
        // A bare Xtream server address with no usable
        // Basic sign-in: do not fetch the bare domain.
        if XtreamURL.isBareServer(url) {
            throw PlaylistValidationError.bareXtreamServerNeedsSignIn(host: host, step: step)
        }
        let (data, response): (Data, URLResponse)
        do {
            // AuthenticatedFetch, not URLSession.shared:
            // its delegate re-adds Authorization on a
            // same-host redirect, which URLSession.shared
            // strips. dataWithCloudflareRetry: a
            // Cloudflare block page gets one identical
            // retry.
            (data, response) = try await AuthenticatedFetch.dataWithCloudflareRetry(for: request)
        } catch {
            throw PlaylistValidationError.requestFailed(
                underlying: error, host: host, step: step,
                advice: XtreamURL.transportAdvice(for: error, url: url))
        }
        guard let http = response as? HTTPURLResponse else {
            throw PlaylistValidationError.requestFailed(
                underlying: URLError(.badServerResponse), host: host, step: step,
                advice: "The server at \(host) did not answer with a playlist.")
        }
        guard http.statusCode == 200 else {
            let redirectedTo = AuthenticatedFetch.redirectedCrossHost(request: request, response: response)
            let authSent = request.value(forHTTPHeaderField: "Authorization") != nil
            // Whether the get.php URL being refreshed was
            // built by the app from a bare server address +
            // the saved sign-in: the user never typed that
            // URL, so the 403 advice must not tell them to
            // check credentials "in the playlist URL
            // itself". A Cloudflare block page overrides
            // both — Cloudflare answered before the panel
            // saw anything.
            let constructedFromBareServer = URL(string: urlString.trimmingCharacters(in: .whitespacesAndNewlines))
                .map(XtreamURL.isBareServer) ?? false
            let advice = XtreamURL.cloudflareBlockDetail(host: host, data: data)
                ?? XtreamURL.statusDetail(code: http.statusCode, url: url, authSent: authSent, redirectedTo: redirectedTo, constructedFromBareServer: constructedFromBareServer)
            throw PlaylistValidationError.badStatus(
                code: http.statusCode, host: host, step: step,
                advice: advice)
        }
        guard let text = String(data: data, encoding: .utf8),
              text.contains("#EXTM3U")
        else {
            throw PlaylistValidationError.notAPlaylist
        }
        return text
    }
}
