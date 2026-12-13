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
// The guide (EPG) phase (M8c): after the channel phase
// of either flow, the runner runs EpgIngestService for
// the targets that still need a guide — never-loaded
// guides in the missing flow (the guidePending sources),
// every guide in a full refresh (forced) — pruning stale
// programmes once per phase and reporting the guide
// stage's progress into the same centre, so a source's
// snapshot moves guidePending → loadingGuide → upToDate
// (or failed, carried on its row). v1 ran EpgLoader the
// same way: refreshMissing after the missing load,
// refreshAll(force:) after a full refresh.
//
// One v1 behaviour is deliberately NOT here:
//   - Ingest progress counts. M2's IngestService reports
//     a finished IngestReport, not a per-chunk feed, so
//     the centre hears stage-level reports (loading at
//     start, finished at end) and the bar reads "Loading
//     channels…" without a count. A progress feed, if a
//     later milestone adds one to the ingest service,
//     reports through the same centre calls.
//
// Interrupted loads (Dec 10, 2026 — Eric quit mid-load,
// came back, and loading simply never continued): the
// exact reason was that NOTHING re-fired. Load state was
// memory only (this runner's job, the centre's progress),
// lastFetchedAt is stamped only on success, and on iPhone
// no load ever starts by itself — the preload is local
// reads, the post-entry sequence is dedupe/enrichment, and
// runLoad ran only from a tap, filtering to never-stamped
// playlists besides. So a quit first load sat partial
// behind a "Not loaded" offer nobody had pressed, and a
// quit refresh sat partial under its old stamp, reading
// "Loaded", with no offer at all. (TV auto-started the
// missing load at launch, which still excluded a stamped
// playlist and re-downloaded everything it did run.)
// Now every load checkpoints on disk (IngestCheckpointV2),
// the centre shows the interruption with its counts, and
// resumeInterruptedLoads() — iPhone post-entry, before
// dedupe; TV in the launch sequence — continues a load
// the user already asked for: from the kept payload at
// the committed chunk when there is one, by honest
// re-download when there is not. This is not "loads start
// by themselves": a never-asked-for load still waits for
// its tap. The first launch of the checkpoint build also
// examines the pre-checkpoint store once (see
// IngestService.unmarkedInterruptions), so a device
// already sitting partial heals instead of waiting for a
// future quit to be handled properly.
//
// Cancellation, honestly: Cancel stops the runner's
// tracked job, and the owner's cancellation cancels the
// ingest job with it (M11d) at its next chunk boundary.
// An explicit Cancel CLEARS the checkpoint — committed
// chunks stay in the catalog, but nothing resumes by
// itself; only a quit or a kill, which runs no code,
// leaves the marker behind.
//
// The fetch seam: the runner takes its text fetcher as a
// closure so the tests drive the whole flow with a stub
// (no network in the test target). The production
// fetcher is GuidePlaylistFetch below.

import Combine
import Foundation
import SwiftData
#if os(iOS)
import UIKit
#endif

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
    @Published private(set) var isLoadingMissing = false {
        didSet {
            // The bulk-work gate's load signal: grouping's
            // next page waits out a load flow, a load never
            // waits for anything (BulkWorkGateV2).
            if isLoadingMissing, !oldValue {
                BulkWorkGateV2.shared.loadFlowStarted()
                // Named in the launch marker too (Dec 10,
                // 2026, the crash a minute after Resume):
                // a resumed playlist or guide load holds a
                // whole file, does not take the bulk gate,
                // and was exactly as plausible a killer as
                // the catalog passes - next time the marker
                // says which it was.
                LaunchMarkerV2.noteBulkStarted(job: BulkJobV2.loads)
            } else if !isLoadingMissing, oldValue {
                BulkWorkGateV2.shared.loadFlowEnded()
                LaunchMarkerV2.noteBulkFinished(job: BulkJobV2.loads)
            }
        }
    }
    /// The last load failure's plain-language message,
    /// for the empty state's error form. Cleared at the
    /// start of a full refresh.
    @Published private(set) var loadError: String?
    /// The result of the last full refresh, e.g.
    /// "Riverman: 12 added, 3 updated, 1 removed" —
    /// shown under the filter bar until the next refresh.
    @Published private(set) var refreshMessage: String?
    /// Guides whose attempt this session ended without
    /// data and without an error stamp - cancelled, or
    /// the ingest refused a source no profile wants
    /// (Dec 11, 2026 always-Loading). Their rows stop
    /// saying Loading; a new attempt clears the slug
    /// first, so a retry loads visibly again. Session
    /// state on purpose: the next launch owes the fetch
    /// afresh.
    @Published private(set) var epgEndedWithoutDataSlugs: Set<String> = []

    private let container: ModelContainer
    private let ingest: IngestService
    private let epg: EpgIngestService
    private let center: GuideLoadCenter
    /// Test seam only since the Dec 10, 2026 jetsam:
    /// production downloads the payload to the
    /// checkpoint file and never holds it; a stub's
    /// fixture text is written to that same file, so
    /// tests drive the real file path.
    private let fetchText: GuideTextFetcher?
    /// The checkpoint directory (IngestCheckpointV2).
    /// Injectable so tests interrupt loads in a temp
    /// directory, never the app's.
    let checkpoints: IngestCheckpointStoreV2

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

    /// Mid-load visibility, per slug (M11d scale fix,
    /// cadence split Dec 10 — LoadVisibilityGateV2 has
    /// the whole story). Chunks commit as they land, but
    /// the grids only rebuilt per playlist — at 1.2
    /// million entries that is an empty On Demand for the
    /// whole load. Defined boundaries, never a scan per
    /// chunk, and a resume's starting count is a baseline,
    /// never work already ticked for.
    private var catalogGateBySlug: [String: LoadVisibilityGateV2] = [:]
    /// The Guide's own, tighter gate (see
    /// LoadVisibilityGateV2: Eric's Dec 10 "on resume, the
    /// categories on the side of the guide don't update" —
    /// the resume's starting count consumed the one
    /// 100,000-entry boundary both surfaces shared, and
    /// the sidebar froze for twenty more chunks).
    private var guideGateBySlug: [String: LoadVisibilityGateV2] = [:]
    static let visibilityBoundaryEntries = 100_000

    /// The Guide's catalog changed under it mid-load: a
    /// favourites-first commit, a guide-cadence boundary,
    /// favourite programmes landing. Separate from
    /// onPlaylistLoaded on purpose — On Demand pages the
    /// film catalog on that tick and must not restart
    /// every time the Guide's sidebar moves.
    var onGuideCatalogChanged: ((String) -> Void)?

    private var job: Task<Void, Never>?
    private var jobGeneration = 0

    init(container: ModelContainer,
         center: GuideLoadCenter,
         fetchText: GuideTextFetcher? = nil,
         epgFetchData: EpgDataFetcher? = nil,
         checkpoints: IngestCheckpointStoreV2? = nil,
         entriesPerChunk: Int = IngestConstants.entriesPerChunk) {
        self.container = container
        self.ingest = IngestService(
            container: container, entriesPerChunk: entriesPerChunk)
        // The guide ingest's fetcher is a seam for the
        // tests, like fetchText: a stub EPG fetcher drives
        // the guide phase with no network.
        if let epgFetchData {
            self.epg = EpgIngestService(
                container: container, fetchData: epgFetchData)
        } else {
            self.epg = EpgIngestService(container: container)
        }
        self.center = center
        self.fetchText = fetchText
        self.checkpoints = checkpoints ?? .default(for: container)
        // The launch detection, as far as the UI is
        // concerned: markers are small, and a source that
        // was interrupted must say so on the first frame,
        // not after the resume gets around to it.
        center.setInterrupted(self.checkpoints.allMarkers())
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
        // Cancel AND WAIT (Dec 10, 2026 — Eric's flashing
        // banner). Cancelling without waiting let a
        // takeover (Refresh over an auto-resume, say) run
        // beside the old job while it unwound: two loads
        // of one slug reporting into one centre, counts
        // jumping between them, and the old job's
        // cancellation cleanup clearing the checkpoint and
        // the progress the new job had just written.
        // Single-flight means the old job is FINISHED
        // before the new one touches anything; a cancelled
        // ingest stops at its next chunk boundary, so the
        // wait is bounded by one chunk.
        let previous = job
        previous?.cancel()
        jobGeneration += 1
        let generation = jobGeneration
        job = Task {
            await previous?.value
            if !Task.isCancelled { await work() }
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
    /// (lastFetchedAt still nil), plus any whose load was
    /// INTERRUPTED — including a stamped playlist whose
    /// refresh died mid-file, which this filter used to
    /// exclude outright (Dec 10: the offer never even
    /// appeared). The checkpoint decides how each one
    /// continues (see loadOne). Called from a Load /
    /// Resume / Retry tap; the launch auto-resume is
    /// resumeInterruptedLoads below, scoped to loads the
    /// user already asked for. Single-flight via
    /// isLoadingMissing: a second start while one runs is
    /// a no-op.
    /// A flow's targets with the favourites-bearing
    /// sources first (FavoritesFirstV2): a source holding
    /// stars should not wait behind a panel nobody starred
    /// anything on, in any flow — missing, refresh, resume
    /// or guide. Stable within each half; no stars
    /// anywhere, the order it always was. The star table
    /// is user-scale, read fresh per flow on this actor.
    /// Guide fetch order (Dec 10, 2026): the current
    /// profile's sources first - switched on for it, or
    /// holding a kids approval when a kid is current -
    /// favourites-bearing first inside each half, stable
    /// otherwise. Read fresh per flow, so a profile switch
    /// re-prioritises the NEXT flow; a load already
    /// downloading is never cancelled to re-sort. Dec 10,
    /// 2026 late: channel loads use it too (missing, full
    /// refresh, interrupted resume) - their targets are
    /// NOT always the active profile's (a refresh-all or a
    /// resume carries every source), and ordering drops
    /// nothing, so every interrupted load still resumes,
    /// the current profile's simply first. A kids profile's
    /// live sources are the ones holding an approved
    /// channel; its on-demand sources are the ones switched
    /// on for it, since approved film keys carry no slug.
    private func currentProfileFirst(_ targets: [PlaylistV2]) -> [PlaylistV2] {
        guard targets.count > 1 else { return targets }
        let context = ModelContext(container)
        let profiles = (try? context.fetch(
            FetchDescriptor<ViewingProfileV2>())) ?? []
        guard let current = ProfileStoreV2.activeProfile(profiles: profiles)
        else { return favoritesFirst(targets) }
        let settings = current.settings
        let approvedSlugs = Set(settings.approvedChannelKeys.compactMap {
            FavoritesScopeV2.slug(ofChannelKey: $0)
        })
        func mine(_ playlist: PlaylistV2) -> Bool {
            if settings.kind == .kids, playlist.kind.isLive {
                return approvedSlugs.contains(playlist.slug)
            }
            return ProfileStoreV2.isPlaylistEnabled(playlist, profile: current)
        }
        return LoadOrderingV2.ordered(
            targets, isCurrentProfiles: mine,
            favoriteSlugs: favoriteSlugs(), slug: { $0.slug },
            currentFavoriteSlugs: favoriteSlugs(profileId: current.id))
    }

    /// Slugs holding a star - one profile's, or every
    /// profile's when none is named - read fresh per flow
    /// (the star table is user-scale). Channel keys, never
    /// the composite row keys: a slug read off
    /// "fav|<profile>|<slug>|..." would be "fav".
    private func favoriteSlugs(profileId: String? = nil) -> Set<String> {
        let context = ModelContext(container)
        let rows = (try? context.fetch(FetchDescriptor<FavoriteV2>())) ?? []
        let refs = rows
            .filter { profileId == nil || $0.profileId == profileId }
            .map {
                FavoriteChannelRefV2(
                    key: $0.contentKey.isEmpty ? $0.key : $0.contentKey,
                    name: $0.name, tvgId: $0.tvgId)
            }
        return FavoritesScopeV2.slugsWithFavorites(refs)
    }

    private func favoritesFirst(_ targets: [PlaylistV2]) -> [PlaylistV2] {
        guard targets.count > 1 else { return targets }
        return FavoritesScopeV2.favoritesFirst(
            targets, favoriteSlugs: favoriteSlugs(), slug: { $0.slug })
    }

    private func runLoad(for targets: [PlaylistV2], guideIsEmpty: Bool) async {
        guard !isLoadingMissing else { return }
        isLoadingMissing = true
        defer {
            isLoadingMissing = false
            onLoadsFinished?()
        }
        let missing = currentProfileFirst(targets).filter { playlist in
            playlist.lastFetchedAt == nil
                || checkpoints.marker(slug: playlist.slug)?.work == .playlist
        }
        if !missing.isEmpty {
            // The full-screen loading state only when there
            // is nothing stored to show: a resumed load keeps
            // the stored channels on screen, with the load
            // bar above them, instead of blanking the Guide.
            isLoading = guideIsEmpty
            for playlist in missing {
                if Task.isCancelled { break }
                await loadOne(playlist)
            }
            isLoading = false
        }
        // Guide phase: the targets whose guides have
        // never loaded — including sources whose channels
        // were already in (the guidePending sources this
        // flow exists to resolve) and ones whose channels
        // landed in the phase above. A cancelled channel
        // phase does not start a guide download on top of
        // it (v1's rule).
        if !Task.isCancelled {
            await runGuidePhase(targets: targets, force: false)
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
        for playlist in currentProfileFirst(targets) {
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
        // Guide phase: a full refresh forces a fresh
        // guide download for every target that has one
        // (v1's refreshAll did the same) — unless the
        // channel phase was cancelled.
        if !Task.isCancelled {
            await runGuidePhase(targets: targets, force: true)
        }
    }

    // MARK: - One playlist

    /// Fetch (or resume) + ingest one playlist, reporting
    /// into the centre and stamping its row. Returns the
    /// ingest report on success; on failure the row carries
    /// the error (and loadError mirrors it), and on
    /// cancellation nothing is stamped, no error is
    /// recorded, and the checkpoint is cleared — Cancel is
    /// a decision, not an interruption.
    ///
    /// The checkpoint decision comes first (Dec 10): a
    /// usable kept payload resumes at its committed chunk
    /// with no network at all; a stale, missing, or
    /// unmarked one re-downloads, and the load screen says
    /// which happened for the whole load (resumeText) — a
    /// restart is never silent, and a resume never pretends
    /// the counts started at zero.
    private func loadOne(_ playlist: PlaylistV2) async -> IngestReport? {
        let slug = playlist.slug
        healSampleAdultCategory(playlist)
        let identity = IngestCheckpointStoreV2.identityHash(
            address: playlist.url, kindRaw: playlist.kindRaw,
            authUsername: playlist.authUsername)
        // A home-swipe should finish the current chunk (and
        // as much more as iOS allows), not freeze the load
        // mid-save. The checkpoint is the real protection;
        // this just makes the common case clean.
        let background = LoadBackgroundTime()
        center.report(
            slug: slug,
            progress: SourceLoadProgressV2(stage: .loadingChannels,
                                           phase: .preparing))
        defer {
            background.end()
            center.finish(slug: slug)
            center.setInterrupted(checkpoints.allMarkers())
            catalogGateBySlug[slug] = nil
            guideGateBySlug[slug] = nil
        }
        do {
            var note: String? = nil
            var payloadURL: URL? = nil
            var plan: IngestCheckpointPlanV2? = nil
            if let marker = checkpoints.marker(slug: slug) {
                if marker.work == .guide {
                    // A fresh playlist load supersedes an
                    // interrupted guide; the guide phase
                    // follows it in every flow.
                    checkpoints.clear(slug: slug)
                } else {
                    // The payload can be hundreds of
                    // megabytes: reading and validating it is
                    // never main-actor work.
                    let store = checkpoints
                    let inputs = marker.hasPayload
                        ? await Task.detached(priority: .userInitiated) {
                            store.resumeFile(for: marker)
                        }.value
                        : nil
                    switch IngestResumeDecisionV2.decide(
                        marker: marker, identityHash: identity,
                        payloadUsable: inputs != nil, now: Date()) {
                    case .resume:
                        if let inputs {
                            payloadURL = inputs.url
                            plan = IngestCheckpointPlanV2(
                                store: checkpoints, marker: marker,
                                resumed: true,
                                seenChannelKeys: inputs.channelKeys,
                                seenFilmHashes: inputs.filmHashes)
                            note = marker.entriesDone > 0
                                ? "Resumed at \(marker.entriesDone.formatted()) of \(marker.entriesTotal.formatted()) entries — no re-download"
                                : "Picked up the kept file from the start — no re-download"
                        }
                    case .restartStale:
                        note = "The interrupted load was over a day old — downloading fresh"
                        checkpoints.clear(slug: slug)
                    case .restartNoPayload:
                        note = marker.unmarked
                            ? "Picking up an interrupted load — downloading again, stored rows kept"
                            : "The interrupted file was not kept — downloading again, stored rows kept"
                        checkpoints.clear(slug: slug)
                    case .discardIdentityChanged:
                        checkpoints.clear(slug: slug)
                    case .restartUnusable:
                        // Inconsistent numbers, or this
                        // checkpoint already failed its
                        // bounded attempts (Dec 10, 2026):
                        // discarded whole and said out loud,
                        // never auto-resumed into the same
                        // wall at every launch.
                        note = "The interrupted load's checkpoint could not be trusted — discarded it and downloading fresh, stored rows kept"
                        checkpoints.clear(slug: slug)
                    }
                }
            }
            if payloadURL == nil {
                // The marker goes down BEFORE the download:
                // a quit during the fetch itself is an
                // interruption too, and must not read as
                // never-asked-for on the next launch.
                let marker = IngestCheckpointV2(
                    slug: slug, work: .playlist, phase: "downloading",
                    identityHash: identity, startedAt: Date())
                checkpoints.save(marker)
                center.report(
                    slug: slug,
                    progress: SourceLoadProgressV2(
                        stage: .loadingChannels, phase: .downloading,
                        resumeText: note))
                do {
                    let destination = checkpoints.payloadURL(slug: slug)
                    checkpoints.clearSeen(slug: slug)
                    if let fetchText {
                        // The test seam: fixture text into the
                        // same checkpoint file production
                        // downloads to.
                        let fixture = try await fetchText(playlist)
                        _ = checkpoints.writePayload(
                            slug: slug, text: fixture)
                    } else {
                        try await GuidePlaylistFetch.download(
                            for: playlist, to: destination)
                    }
                    payloadURL = destination
                } catch {
                    // A download that FAILED ended; it was not
                    // interrupted. The row's error (stamped
                    // below) is its state, and retrying a 403
                    // by itself at every launch would be a
                    // worse bug than the one being fixed.
                    if !(error is CancellationError) {
                        checkpoints.clear(slug: slug)
                    }
                    throw error
                }
                plan = IngestCheckpointPlanV2(
                    store: checkpoints, marker: marker)
            }
            try Task.checkCancellation()
            guard let payloadURL else { return nil }
            let resumeNote = note
            // The chunk counts ride the centre's publish
            // gate (at most one publish per 0.25s,
            // change-only, phase changes at once) — the
            // EPG progress idiom, hop included.
            let report = try await ingest.refresh(
                input: IngestPlaylistInput(playlist: playlist),
                fileURL: payloadURL,
                checkpoint: plan,
                progress: { [weak self, center] update in
                    Task { @MainActor in
                        center.report(
                            slug: slug,
                            progress: SourceLoadProgressV2(
                                stage: .loadingChannels,
                                phase: update.phase,
                                channelsStored: update.entriesDone,
                                entriesInFlight: update.entriesInFlight,
                                channelsTotal: update.entriesTotal,
                                storedChannelsAtStart: update.storedChannelsAtStart,
                                storedFilmsAtStart: update.storedFilmsAtStart,
                                resumeText: resumeNote,
                                favoritesStored: update.favoritesStored))
                        guard let self else { return }
                        let now = Date()
                        if update.phase == .favoritesFirst,
                           update.favoritesStored > 0 {
                            // The stars just committed
                            // (FavoritesFirstV2): rebuild the
                            // Guide NOW, categories included,
                            // not at a boundary — a favourite
                            // stored but not shown is the
                            // feature not happening. The gate
                            // counts its cadence from here.
                            var gate = self.guideGateBySlug[slug] ?? .guide
                            gate.noteTick(
                                entriesDone: update.entriesDone, now: now)
                            self.guideGateBySlug[slug] = gate
                            self.onGuideCatalogChanged?(slug)
                            return
                        }
                        guard update.phase == .reading else { return }
                        var guideGate = self.guideGateBySlug[slug] ?? .guide
                        let guideTick = guideGate.observe(
                            entriesDone: update.entriesDone, now: now)
                        self.guideGateBySlug[slug] = guideGate
                        if guideTick { self.onGuideCatalogChanged?(slug) }
                        var catalogGate = self.catalogGateBySlug[slug] ?? .catalog
                        let catalogTick = catalogGate.observe(
                            entriesDone: update.entriesDone, now: now)
                        self.catalogGateBySlug[slug] = catalogGate
                        if catalogTick { self.onPlaylistLoaded?(slug) }
                    }
                })
            try Task.checkCancellation()
            // Bookkeeping follows committed reality, not
            // the report alone (Eric, Dec 10: "Loaded, but
            // nothing shows up"): count what the store
            // actually holds for this slug — indexed
            // COUNTs, no rows fetched — and refuse the
            // success stamp when a load that parsed entries
            // left nothing behind.
            let stored = storedCounts(slug: slug)
            guard stored.channels + stored.filmSources > 0 else {
                throw IngestEmptyError(entriesTotal: report.totalParsed)
            }
            // Stamp first, then clear: a kill between the
            // two resumes a finished file, whose finish()
            // runs again harmlessly and stamps again.
            let fetchedAt = Date()
            stamp(slug: slug, fetchedAt: fetchedAt, error: nil)
            checkpoints.clear(slug: slug)
            onPlaylistLoaded?(slug)
            refreshCategoryBookkeeping(slug: slug, stamp: fetchedAt)
            return report
        } catch is CancellationError {
            checkpoints.clear(slug: slug)
            return nil
        } catch let empty as IngestEmptyError {
            // The kept payload proved useless; resuming it
            // at every launch would loop the same refusal.
            checkpoints.clear(slug: slug)
            stamp(slug: slug, fetchedAt: nil,
                  error: empty.localizedDescription)
            loadError = empty.localizedDescription
            return nil
        } catch {
            if Task.isCancelled {
                checkpoints.clear(slug: slug)
                return nil
            }
            // A store error mid-ingest keeps its checkpoint:
            // the committed chunks and the payload are still
            // true, and the next attempt picks up there
            // instead of re-reading the file to reach the
            // same wall. The error stands on the row either
            // way. But the attempt is COUNTED (Dec 10,
            // 2026): a checkpoint that fails the same way
            // at every launch is a loop wearing a resume's
            // clothes, so at the cap it is discarded and
            // the message says the next load starts fresh.
            var message = error.localizedDescription
            if var marker = checkpoints.marker(slug: slug),
               marker.work == .playlist {
                let attempts = (marker.failedAttempts ?? 0) + 1
                if attempts >= IngestCheckpointV2.failedAttemptCap {
                    checkpoints.clear(slug: slug)
                    message += " This checkpoint failed \(attempts) times, so it was discarded — the next load downloads fresh and diffs against the stored rows."
                } else {
                    marker.failedAttempts = attempts
                    checkpoints.save(marker)
                }
            }
            stamp(slug: slug, fetchedAt: nil, error: message)
            loadError = message
            return nil
        }
    }

    // MARK: - Interrupted loads (launch)

    /// Continue every load the user already asked for that
    /// the app's death cut off — the launch half of the
    /// Dec 10 fix. iPhone runs this post-entry, BEFORE
    /// dedupe (dedupe re-keys films; a checkpoint's seen
    /// keys must meet the catalog the interrupted load
    /// left, not a merged one — the same reason this is
    /// automatic rather than an offer that could sit
    /// unpressed while dedupe walks). TV runs it in its
    /// launch sequence, before the missing load. Entry is
    /// never blocked on it: a 1.2-million-entry resume
    /// cannot fit the preload cap, and the stored catalog
    /// is browsable while it runs, counts and Cancel in
    /// the load bar as usual.
    ///
    /// First launch of the checkpoint build: the store a
    /// pre-checkpoint build left partial is examined once
    /// and its interruptions are marked (unmarked), so
    /// Eric's device — quit mid-load, nothing continued —
    /// picks the load back up on this build's first launch
    /// instead of waiting for a better-handled future quit.
    func resumeInterruptedLoads() async {
        await BulkWorkPauseV2.waitOutPlayback()
        guard job == nil else { return }
        let context = ModelContext(container)
        let playlists = (try? context.fetch(FetchDescriptor<PlaylistV2>(
            sortBy: [SortDescriptor(\.createdAt)]))) ?? []
        if !checkpoints.unmarkedHealDone {
            let marked = Set(checkpoints.allMarkers().map(\.slug))
            let checks = playlists
                .filter { !marked.contains($0.slug) }
                .map {
                    UnmarkedCheckV2(
                        slug: $0.slug, isLive: $0.kind.isLive,
                        isVod: $0.kind.isVod,
                        lastFetchedAt: $0.lastFetchedAt,
                        lastFetchError: $0.lastFetchError)
                }
            for found in await ingest.unmarkedInterruptions(checks) {
                guard let playlist = playlists.first(
                    where: { $0.slug == found.slug }) else { continue }
                var marker = IngestCheckpointV2(
                    slug: found.slug, work: .playlist, phase: "reading",
                    identityHash: IngestCheckpointStoreV2.identityHash(
                        address: playlist.url, kindRaw: playlist.kindRaw,
                        authUsername: playlist.authUsername),
                    startedAt: Date())
                marker.channels.storedAtStart = found.channels
                marker.films.storedAtStart = found.filmSources
                marker.unmarked = true
                checkpoints.save(marker)
            }
            checkpoints.markUnmarkedHealDone()
        }
        var markers = checkpoints.allMarkers()
        // A marker whose playlist is gone (removed on
        // another device, store reset under it) is litter,
        // payload included.
        for marker in markers
        where !playlists.contains(where: { $0.slug == marker.slug }) {
            checkpoints.clear(slug: marker.slug)
        }
        markers = checkpoints.allMarkers()
        center.setInterrupted(markers)
        guard !markers.isEmpty, job == nil else { return }
        let bySlug = Dictionary(
            playlists.map { ($0.slug, $0) },
            uniquingKeysWith: { first, _ in first })
        let playlistTargets = markers
            .filter { $0.work == .playlist }
            .compactMap { bySlug[$0.slug] }
        let guideTargets = markers
            .filter { $0.work == .guide }
            .compactMap { bySlug[$0.slug] }
        startJob {
            await self.performResume(
                playlistTargets: playlistTargets,
                guideTargets: guideTargets)
        }
        await waitForCurrentJob()
    }

    private func performResume(
        playlistTargets: [PlaylistV2], guideTargets: [PlaylistV2]
    ) async {
        isLoadingMissing = true
        defer {
            isLoadingMissing = false
            center.setInterrupted(checkpoints.allMarkers())
            onLoadsFinished?()
        }
        for playlist in currentProfileFirst(playlistTargets) {
            // Automatic work yields between items; a load
            // already downloading finishes its item rather
            // than wasting the bytes.
            await BulkWorkPauseV2.waitOutPlayback()
            if Task.isCancelled { return }
            _ = await loadOne(playlist)
        }
        // An interrupted guide re-runs whole and forced (its
        // old stamp and the 30-minute throttle must not
        // talk the resume out of it); a resumed playlist
        // whose guide never loaded gets the ordinary
        // missing-guide phase behind it.
        for playlist in currentProfileFirst(guideTargets) {
            await BulkWorkPauseV2.waitOutPlayback()
            if Task.isCancelled { return }
            // Stored channels suffice here too (Dec 11,
            // 2026): this guard used to CLEAR an interrupted
            // guide's checkpoint when the channel stamp was
            // missing, discarding the resume outright.
            guard playlist.kind.isLive, !playlist.epgURL.isEmpty,
                  let fresh = freshGuideStamps(slug: playlist.slug),
                  EpgFetchEligibilityV2.hasChannelsToGuide(
                    channelsLoadedAt: fresh.channelsLoadedAt,
                    storedChannels: fresh.channelsLoadedAt == nil
                        ? storedCounts(slug: playlist.slug).channels : 0)
            else {
                checkpoints.clear(slug: playlist.slug)
                continue
            }
            await loadGuide(playlist, force: true)
        }
        if !Task.isCancelled, !playlistTargets.isEmpty {
            await runGuidePhase(targets: playlistTargets, force: false)
        }
    }

    // MARK: - The guide phase (M8)

    /// The guide phase of a load flow: prune stale
    /// programmes ONCE, then ingest the guide of every
    /// eligible target, in target order. Eligibility is
    /// read FRESH off the rows (the instances handed in
    /// belong to the view's context and may lag the
    /// stamps the channel phase just wrote): a live-kind
    /// target with a guide URL whose channels are loaded,
    /// and — in the missing flow — whose guide has never
    /// loaded. A full refresh passes force, which drops
    /// the never-loaded test (and the service's throttle).
    /// A target whose channels never landed is skipped in
    /// both flows: an ingest over zero channels would
    /// store nothing yet stamp the guide as loaded.
    private func runGuidePhase(targets: [PlaylistV2], force: Bool) async {
        for playlist in targets { healDerivedGuideURL(playlist) }
        let eligible = targets.filter { playlist in
            guard playlist.kind.isLive, !playlist.epgURL.isEmpty,
                  let fresh = freshGuideStamps(slug: playlist.slug),
                  // Stored channels, not only the completion
                  // stamp (Dec 11, 2026): a load cut off
                  // mid-file leaves channels and no stamp,
                  // and this guard used to bar its guide
                  // forever while the rows said Loading.
                  EpgFetchEligibilityV2.hasChannelsToGuide(
                    channelsLoadedAt: fresh.channelsLoadedAt,
                    storedChannels: fresh.channelsLoadedAt == nil
                        ? storedCounts(slug: playlist.slug).channels : 0)
            else { return false }
            return force || fresh.guideLoadedAt == nil
                || checkpoints.marker(slug: playlist.slug)?.work == .guide
                // Fetched against a partial catalog, then
                // the channels finished: owed again.
                || EpgFetchEligibilityV2.guidePredatesChannels(
                    guideLoadedAt: fresh.guideLoadedAt,
                    channelsLoadedAt: fresh.channelsLoadedAt)
        }
        guard !eligible.isEmpty else { return }
        await epg.pruneStaleProgrammes()
        for playlist in currentProfileFirst(eligible) {
            if Task.isCancelled { break }
            await loadGuide(playlist, force: force)
        }
    }

    /// Ingest one playlist's guide, reporting the guide
    /// stage into the centre: the stage change publishes
    /// at once, and the service's progress (coverage
    /// first, then the running programme count) rides the
    /// centre's publish gate. The service stamps the row
    /// itself — success and failure alike — so there is
    /// no runner stamp here: when the centre clears, the
    /// snapshot derives from the row's facts, which is
    /// how a guide failure survives (failed, failedStage
    /// .loadingGuide) without touching loadError — v1
    /// surfaced channel failures there; a guide failure
    /// lives on the source's own label and the bar's
    /// failed count.
    private func loadGuide(_ playlist: PlaylistV2, force: Bool) async {
        let slug = playlist.slug
        // A guide marker, no payload (IngestCheckpointV2):
        // EPG ingest deletes then re-inserts programmes, so
        // a kill mid-guide used to leave partial programmes
        // standing under the old stamp, "Guide loaded".
        // Now the interruption is on disk and the resume
        // re-runs the guide whole. Never over a playlist
        // checkpoint: a channel load that failed mid-file
        // keeps its resume, guide or no guide.
        let existing = checkpoints.marker(slug: slug)
        // Ours to clear when we wrote it OR when it is the
        // interrupted guide this run is resuming; a playlist
        // checkpoint is never touched here.
        let wroteMarker = existing == nil || existing?.work == .guide
        if existing == nil {
            checkpoints.save(IngestCheckpointV2(
                slug: slug, work: .guide, phase: "guide",
                identityHash: IngestCheckpointStoreV2.identityHash(
                    address: playlist.epgURL, kindRaw: "guide",
                    authUsername: playlist.authUsername),
                startedAt: Date()))
        }
        epgEndedWithoutDataSlugs.remove(slug)
        let background = LoadBackgroundTime()
        center.report(
            slug: slug,
            progress: SourceLoadProgressV2(stage: .loadingGuide))
        defer {
            background.end()
            center.finish(slug: slug)
            center.setInterrupted(checkpoints.allMarkers())
        }
        do {
            let report = try await epg.ingest(
                input: EpgIngestInput(playlist: playlist), force: force,
                progress: { [weak self, center] progress in
                    // The service calls this on its own
                    // executor; hop to the centre's actor
                    // (the player models' idiom).
                    Task { @MainActor in
                        center.report(
                            slug: slug,
                            progress: SourceLoadProgressV2(
                                stage: .loadingGuide,
                                guideCovered: progress.coveredChannels,
                                programmesStored: progress.programmesStored,
                                guideElementsSeen: progress.elementsSeen,
                                guideProgrammesKept: progress.programmesKept,
                                guideTier: progress.tier,
                                favoritesStored: progress.favoritesStored))
                        if progress.coverageJustMarked
                            || progress.tierJustStored {
                            // Coverage changed what Guide Only
                            // and the counts say, or a priority
                            // tier's programmes just landed: rebuild
                            // the Guide now, not when the whole
                            // guide finishes inserting.
                            self?.onGuideCatalogChanged?(slug)
                        }
                    }
                })
            if wroteMarker { checkpoints.clear(slug: slug) }
            if !report.didRun {
                // Refused (no profile wants it) or throttled
                // with nothing stamped: Loading ends here,
                // honestly, instead of standing forever.
                // A throttled guide has a stamp, so its
                // rows already had data to say Unknown
                // over; the ledger only silences owed rows.
                epgEndedWithoutDataSlugs.insert(slug)
            }
        } catch {
            // A cancelled attempt stamps nothing by design;
            // the ledger is what stops its rows saying
            // Loading for the rest of the session. A real
            // failure stamped the row, and failed rows
            // already say Unknown with the reason named.
            if Task.isCancelled {
                epgEndedWithoutDataSlugs.insert(slug)
            }
            // Cancellation and failure alike: the service
            // recorded what there is to record (nothing
            // for a stopped load; the error on the row
            // for a failed one), and both ENDED — the
            // marker goes with them. Only a death leaves it.
            // The centre's finish in the defer hands the
            // snapshot back to the row's facts.
            if wroteMarker { checkpoints.clear(slug: slug) }
        }
    }

    /// One target's resting facts, read fresh on a
    /// user-scale context — the guide phase's eligibility
    /// test, for the reason runGuidePhase's comment
    /// gives.
    /// One row's channel and guide stamps, fresh - the
    /// guide phase's eligibility currency (Dec 11, 2026).
    private func freshGuideStamps(
        slug: String
    ) -> (channelsLoadedAt: Date?, guideLoadedAt: Date?)? {
        let context = ModelContext(container)
        guard let row = (try? context.fetch(FetchDescriptor<PlaylistV2>(
            predicate: #Predicate { $0.slug == slug })))?.first
        else { return nil }
        return (row.lastFetchedAt, row.epgLastFetchedAt)
    }

    /// Switched on for ANY profile (Dec 11, 2026): the
    /// launch guide refresh read the row's own isEnabled
    /// while every Guide reads profile switches, so a
    /// source a synced profile switched on over an off
    /// row showed channels whose guide never fetched.
    private func anyProfileEnabled(
        _ playlist: PlaylistV2, profiles: [ViewingProfileV2]
    ) -> Bool {
        guard !profiles.isEmpty else { return playlist.isEnabled }
        return profiles.contains {
            ProfileStoreV2.isPlaylistEnabled(playlist, profile: $0)
        }
    }

    private func freshFacts(slug: String) -> SourceLoadFactsV2? {
        let context = ModelContext(container)
        let row = (try? context.fetch(FetchDescriptor<PlaylistV2>(
            predicate: #Predicate { $0.slug == slug })))?.first
        return row.map(SourceLoadFactsV2.init)
    }

    /// What the store holds for one slug right now:
    /// channels, and film source records (a film can be
    /// shared, its source record is this slug's proof).
    private func storedCounts(slug: String) -> (channels: Int, filmSources: Int) {
        let context = ModelContext(container)
        let channels = (try? context.fetchCount(FetchDescriptor<ChannelV2>(
            predicate: #Predicate { $0.playlistSlug == slug }))) ?? 0
        let films = (try? context.fetchCount(FetchDescriptor<FilmSourceV2>(
            predicate: #Predicate { $0.sourceSlug == slug }))) ?? 0
        return (channels, films)
    }

    /// Give an Xtream playlist the guide address its
    /// panel implies, when it has none (Dec 10, 2026 -
    /// see XtreamURL.derivedGuideURL for the never-fetched
    /// EPG). Only an empty guide URL heals: one Eric or a
    /// config set is never overwritten.
    private func healDerivedGuideURL(_ playlist: PlaylistV2) {
        guard playlist.epgURL.isEmpty, playlist.kind.isLive,
              let derived = XtreamURL.derivedGuideURL(
                playlistURL: playlist.url,
                authUsername: playlist.authUsername)
        else { return }
        playlist.epgURL = derived
        let context = ModelContext(container)
        let slug = playlist.slug
        if let row = (try? context.fetch(FetchDescriptor<PlaylistV2>(
            predicate: #Predicate { $0.slug == slug })))?.first,
           row.epgURL.isEmpty {
            row.epgURL = derived
            try? context.save()
        }
    }

    /// Guides on launch (Dec 10, 2026, Eric: "we also
    /// don't seem to ever go and fetch the EPG data").
    /// The audit: the guide phase ran only inside a tapped
    /// missing load or a full refresh, iOS launch resumed
    /// interruptions and nothing else, and an Xtream
    /// playlist had no guide address at all - so a stored
    /// catalog meant no EPG, ever, and rows said Unknown
    /// because Loading was keyed on a download that never
    /// started. Now: derive what is derivable, then fetch
    /// every enabled live guide that has never loaded or
    /// is over six hours old, favourites first inside the
    /// ingest as built. The service's 30-minute throttle
    /// still stands; failures stamp the row and the Guide
    /// names them. Called post-entry on iPhone and in the
    /// TV launch sequence, after interrupted loads.
    /// The kids-session guide gate (KidsLoadPriorityV2,
    /// Dec 13, 2026): when the CURRENT profile is a kid,
    /// session-started guide fetches spend only on
    /// sources holding that kid's approved channels -
    /// a parent-only source's stale guide waits for a
    /// session that can show it. Nil for a standard
    /// session, where nothing is gated. Read from the
    /// active profile's row, the same source the fence
    /// reads.
    private func kidsGuideGate(
        profiles: [ViewingProfileV2]
    ) -> (slug: String) -> Bool {
        guard let current = ProfileStoreV2.activeProfile(profiles: profiles),
              current.settings.kind == .kids
        else { return { _ in true } }
        let approved = KidsLoadPriorityV2.approvedSlugs(
            approvedChannelKeys: Set(current.settings.approvedChannelKeys))
        return { slug in
            KidsLoadPriorityV2.guideFetchAllowed(
                isKids: true, slug: slug, approvedSlugs: approved)
        }
    }

    func refreshStaleGuides(now: Date = Date()) async {
        let context = ModelContext(container)
        let playlists = (try? context.fetch(FetchDescriptor<PlaylistV2>(
            sortBy: [SortDescriptor(\.createdAt)]))) ?? []
        for playlist in playlists { healDerivedGuideURL(playlist) }
        let profiles = (try? context.fetch(
            FetchDescriptor<ViewingProfileV2>())) ?? []
        let kidsGate = kidsGuideGate(profiles: profiles)
        let stale = playlists.filter { playlist in
            playlist.kind.isLive
                && kidsGate(playlist.slug)
                && anyProfileEnabled(playlist, profiles: profiles)
                && !playlist.epgURL.isEmpty
                // Stored channels count, stamp or no stamp
                // (Dec 11, 2026 always-Loading).
                && EpgFetchEligibilityV2.hasChannelsToGuide(
                    channelsLoadedAt: playlist.lastFetchedAt,
                    storedChannels: playlist.lastFetchedAt == nil
                        ? storedCounts(slug: playlist.slug).channels : 0)
                && (playlist.epgRefetchOwed
                    || EpgFetchEligibilityV2.guidePredatesChannels(
                        guideLoadedAt: playlist.epgLastFetchedAt,
                        channelsLoadedAt: playlist.lastFetchedAt)
                    || (playlist.epgLastFetchedAt.map {
                        now.timeIntervalSince($0) > 6 * 3_600
                    } ?? true))
        }
        guard !stale.isEmpty else { return }
        // A stale-guide refresh is a whole-XMLTV load
        // that never sets isLoadingMissing; the marker
        // names it the same way.
        LaunchMarkerV2.noteBulkStarted(job: BulkJobV2.loads)
        defer { LaunchMarkerV2.noteBulkFinished(job: BulkJobV2.loads) }
        await BulkWorkPauseV2.waitOutPlayback()
        await epg.pruneStaleProgrammes()
        for playlist in currentProfileFirst(stale) {
            await BulkWorkPauseV2.waitOutPlayback()
            if Task.isCancelled { break }
            await loadGuide(playlist, force: false)
        }
        onLoadsFinished?()
    }

    /// Guides owed a refetch (a category shown again, a
    /// kids approval - epgRefetchOwed), fetched now. The
    /// Guides call this when the owed set changes, so
    /// re-showing a category in Settings and walking back
    /// to the Guide is the whole flow; launch's stale
    /// refresh carries the same flag for a change made on
    /// another device. The ingest itself refuses a source
    /// no profile wants, and clears the flag on success.
    func fetchOwedGuides() async {
        let context = ModelContext(container)
        let playlists = (try? context.fetch(FetchDescriptor<PlaylistV2>(
            sortBy: [SortDescriptor(\.createdAt)]))) ?? []
        for playlist in playlists { healDerivedGuideURL(playlist) }
        let profiles = (try? context.fetch(
            FetchDescriptor<ViewingProfileV2>())) ?? []
        let kidsGate = kidsGuideGate(profiles: profiles)
        let owed = playlists.filter { playlist in
            playlist.epgRefetchOwed && playlist.kind.isLive
                && kidsGate(playlist.slug)
                && !playlist.epgURL.isEmpty
                && EpgFetchEligibilityV2.hasChannelsToGuide(
                    channelsLoadedAt: playlist.lastFetchedAt,
                    storedChannels: playlist.lastFetchedAt == nil
                        ? storedCounts(slug: playlist.slug).channels : 0)
        }
        guard !owed.isEmpty else { return }
        await BulkWorkPauseV2.waitOutPlayback()
        await epg.pruneStaleProgrammes()
        for playlist in currentProfileFirst(owed) {
            await BulkWorkPauseV2.waitOutPlayback()
            if Task.isCancelled { break }
            await loadGuide(playlist, force: false)
        }
        onLoadsFinished?()
    }

    /// One playlist's guide, now, forced - the playlist
    /// detail's Refresh guide. Derivation first, so an
    /// Xtream row that never had an address gets one.
    func refreshGuide(_ playlist: PlaylistV2) async {
        healDerivedGuideURL(playlist)
        guard !playlist.epgURL.isEmpty else { return }
        await epg.pruneStaleProgrammes()
        await loadGuide(playlist, force: true)
        onLoadsFinished?()
    }

    /// The samples' Adult → XXX Adult heal (Dec 10,
    /// 2026), at the load that will restamp the channels
    /// anyway: the row's category, and any profile's
    /// hidden-category entry under the old name, move
    /// together so nothing orphans. Favourites are keyed
    /// by channel, not category, and need nothing. The
    /// bookkeeping recount after this load carries the
    /// new name by construction.
    private func healSampleAdultCategory(_ playlist: PlaylistV2) {
        let healed = SampleCatalogueV2.healedCategory(
            slug: playlist.slug, stored: playlist.category)
        guard healed != playlist.category else { return }
        playlist.category = healed
        let context = ModelContext(container)
        let slug = playlist.slug
        if let row = (try? context.fetch(FetchDescriptor<PlaylistV2>(
            predicate: #Predicate { $0.slug == slug })))?.first {
            row.category = healed
        }
        for profile in (try? context.fetch(
            FetchDescriptor<ViewingProfileV2>())) ?? [] {
            var settings = profile.settings
            guard var entries = settings.hiddenCategories[slug],
                  entries.contains("live|Adult") else { continue }
            entries.removeAll { $0 == "live|Adult" }
            if !entries.contains("live|\(healed)") {
                entries.append("live|\(healed)")
            }
            settings.hiddenCategories[slug] = entries.sorted()
            profile.settings = settings
        }
        try? context.save()
    }

    /// The category bookkeeping, recounted in the
    /// background after a finished load (Dec 10, 2026,
    /// Eric: "why do the categories take so long to load
    /// in the settlings?") — so Settings opens from the
    /// stored counts instead of scanning a million rows,
    /// and the scan happens once per load, beside
    /// everything else, never on a screen Eric is
    /// waiting on. See PlaylistCategoriesV2 for why this
    /// is a boundary recount and not chunk increments.
    private func refreshCategoryBookkeeping(slug: String, stamp: Date) {
        // The series reconcile rides the same boundary:
        // unstamped new rows, affected shows recounted.
        SeriesGroupingCenterV2.shared.start(container: container)
        let context = ModelContext(container)
        guard let row = (try? context.fetch(FetchDescriptor<PlaylistV2>(
            predicate: #Predicate { $0.slug == slug })))?.first
        else { return }
        let includeLive = row.kind.isLive
        let includeVod = row.kind.isVod
        let container = container
        Task {
            _ = await PlaylistCategoryServiceV2(container: container)
                .categories(
                    slug: slug, includeLive: includeLive,
                    includeVod: includeVod,
                    stamp: stamp.timeIntervalSince1970,
                    forceRecount: true)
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

// MARK: - Background time

/// iOS background time for one load: a home-swipe gets
/// the current chunk (and whatever else the system
/// allows, typically well under a minute) instead of a
/// freeze mid-save. It is NOT a background download and
/// cannot finish a 1.2-million-entry load from the
/// pocket — the checkpoint is what survives that; this
/// only makes the ordinary swipe clean. TV is mains
/// powered and foreground; no-op there.
@MainActor
final class LoadBackgroundTime {
    #if os(iOS)
    private var taskId: UIBackgroundTaskIdentifier = .invalid

    init() {
        taskId = UIApplication.shared.beginBackgroundTask(
            withName: "Playlist load"
        ) { [weak self] in
            // Expiration is delivered on the main thread.
            MainActor.assumeIsolated { self?.end() }
        }
    }

    func end() {
        guard taskId != .invalid else { return }
        UIApplication.shared.endBackgroundTask(taskId)
        taskId = .invalid
    }
    #else
    init() {}
    func end() {}
    #endif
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

    static func download(for playlist: PlaylistV2, to destination: URL) async throws {
        let authorization = KeychainHelper.authorizationHeader(
            kind: playlist.authKind,
            username: playlist.authUsername,
            secret: KeychainHelper.playlistSecret(forSlug: playlist.slug))
        try await download(
            urlString: playlist.url, authorization: authorization,
            overrides: playlist.headerOverrides, to: destination)
    }

    /// The payload as a file, never memory (Dec 10, 2026,
    /// 22:48 EST: Eric's 2 GB Apple TV jetsammed five
    /// minutes into a load whose payload existed as whole
    /// Data, a whole String and the chunker's whole Data
    /// again). Same request, same redirect session, same
    /// one Cloudflare retry, same errors with the same
    /// advice - the body lands on disk through a download
    /// task and is moved onto the checkpoint's payload
    /// path. Validation reads the head only; invalid
    /// UTF-8 in a title no longer refuses a whole playlist
    /// (chunks decode with replacement).
    static func download(
        urlString: String, authorization: String?,
        overrides: PlaylistHeaderOverrides = .none,
        to destination: URL
    ) async throws {
        guard var request = XtreamURL.request(urlString: urlString, authorization: authorization, timeout: 30),
              let url = request.url
        else {
            throw PlaylistValidationError.invalidURL
        }
        overrides.apply(to: &request)
        if XtreamURL.isPlayerAPI(url) {
            throw PlaylistValidationError.notXtreamAPI
        }
        let step = "Refreshing this playlist"
        let host = XtreamURL.hostDescription(url)
        if XtreamURL.isBareServer(url) {
            throw PlaylistValidationError.bareXtreamServerNeedsSignIn(host: host, step: step)
        }
        func attempt() async throws -> (URL, URLResponse) {
            do {
                return try await AuthenticatedFetch.download(for: request)
            } catch {
                throw PlaylistValidationError.requestFailed(
                    underlying: error, host: host, step: step,
                    advice: XtreamURL.transportAdvice(for: error, url: url))
            }
        }
        var (tempURL, response) = try await attempt()
        // One identical retry for a Cloudflare block page,
        // exactly as the buffered fetch did; the block
        // page is small and only its head is read.
        if let http = response as? HTTPURLResponse, http.statusCode == 403,
           XtreamURL.isCloudflareBlockPage(headData(of: tempURL)) {
            ProxyLog.shared.appendUpstream(
                url: url, status: 403,
                bytes: PlaylistFileV2.byteCount(of: tempURL),
                note: "Cloudflare block page (403) — retrying once")
            try? FileManager.default.removeItem(at: tempURL)
            try await Task.sleep(nanoseconds: 1_000_000_000)
            (tempURL, response) = try await attempt()
        }
        guard let http = response as? HTTPURLResponse else {
            try? FileManager.default.removeItem(at: tempURL)
            throw PlaylistValidationError.requestFailed(
                underlying: URLError(.badServerResponse), host: host, step: step,
                advice: "The server at \(host) did not answer with a playlist.")
        }
        guard http.statusCode == 200 else {
            let redirectedTo = AuthenticatedFetch.redirectedCrossHost(request: request, response: response)
            let authSent = request.value(forHTTPHeaderField: "Authorization") != nil
            let constructedFromBareServer = URL(string: urlString.trimmingCharacters(in: .whitespacesAndNewlines))
                .map(XtreamURL.isBareServer) ?? false
            let advice = XtreamURL.cloudflareBlockDetail(host: host, data: headData(of: tempURL))
                ?? XtreamURL.statusDetail(code: http.statusCode, url: url, authSent: authSent, redirectedTo: redirectedTo, constructedFromBareServer: constructedFromBareServer)
            try? FileManager.default.removeItem(at: tempURL)
            throw PlaylistValidationError.badStatus(
                code: http.statusCode, host: host, step: step,
                advice: advice)
        }
        guard PlaylistFileV2.looksLikePlaylist(tempURL) else {
            try? FileManager.default.removeItem(at: tempURL)
            throw PlaylistValidationError.notAPlaylist
        }
        try? FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: tempURL, to: destination)
    }

    /// The first 256 KB, for error diagnosis only.
    private static func headData(of url: URL) -> Data {
        guard let handle = try? FileHandle(forReadingFrom: url)
        else { return Data() }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: 256 * 1024)) ?? Data()
    }
}
