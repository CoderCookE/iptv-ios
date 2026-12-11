// GuideLoadCenter.swift
//
// Per-source load state for the v2 Guide — Milestone 4 of
// the rebuild (docs/REBUILD.md B.7): v1's SourceLoadStatus
// (SourceLoadCenter + the snapshot state machine + the
// publish gate), ported onto PlaylistV2 facts. The design
// was cleared by the Dec 8 traces (A.5: publishing on a
// leash — at most once per 0.25s per source, change-only,
// stage changes immediate), so it carries over unchanged in
// shape; only the names (V2, so the two layers can coexist
// in one module until cutover) and the facts source (the
// PlaylistV2 row instead of UserPlaylist) differ.
//
// The ownership rule is v1's, kept: the LOADERS are the
// only writers (the Guide's load runner reports channel
// loads; the EPG ingest reports guide loads when it lands
// in M8). Views read snapshots — a pure derivation from the
// playlist row's resting facts plus any in-flight progress
// — and reading never starts, restarts, or clears a load.
//
// The centre is an instance, not a singleton: the host
// (the Guide's entry point, M5) owns one and hands it to
// the Guide and to the loaders, so there is exactly one
// centre per app and no hidden global.

import Combine
import Foundation
import SwiftData

/// Where one source stands in its load.
enum SourceLoadStageV2: Equatable, Sendable {
    /// Channels never loaded (the playlist row's
    /// lastFetchedAt is still nil).
    case notLoaded
    /// A playlist refresh is in flight (download / parse /
    /// store — the loader's phases all read as this one
    /// stage).
    case loadingChannels
    /// A guide (EPG) refresh is in flight.
    case loadingGuide
    /// Channels are in; the source has a guide URL but no
    /// guide load has ever completed.
    case guidePending
    /// Channels in, and the guide too (or the source has no
    /// guide). A failed LATER refresh does not demote a
    /// source out of this stage — the snapshot carries the
    /// reason in `failureReason` with `failedStage` set, so
    /// the state can say "loaded, last refresh failed"
    /// without lying either way.
    case upToDate
    /// The load this source still needs last failed:
    /// `failedStage` says which stage, `failureReason`
    /// why, in plain language.
    case failed
    /// A load was running when the app went away
    /// (IngestCheckpointV2's marker is still on disk).
    /// Beats every resting stage: an interrupted first
    /// load is not "not loaded" and an interrupted
    /// refresh is emphatically not "up to date" under
    /// its old stamp — the two lies Eric's Dec 10
    /// question found.
    case interrupted
}

/// The resting facts about one source, read off its
/// playlist row. Plain values: building them is property
/// reads only.
struct SourceLoadFactsV2: Equatable, Sendable {
    var hasGuide: Bool
    var channelsLoaded: Bool
    var guideLoaded: Bool
    /// The playlist row's stored channel-load error, if any.
    var channelError: String?
    /// The playlist row's stored guide-load error, if any.
    var guideError: String?

    init(hasGuide: Bool, channelsLoaded: Bool, guideLoaded: Bool,
         channelError: String? = nil, guideError: String? = nil) {
        self.hasGuide = hasGuide
        self.channelsLoaded = channelsLoaded
        self.guideLoaded = guideLoaded
        self.channelError = channelError
        self.guideError = guideError
    }

    init(_ playlist: PlaylistV2) {
        self.init(
            hasGuide: !playlist.epgURL.isEmpty,
            channelsLoaded: playlist.lastFetchedAt != nil,
            guideLoaded: playlist.epgLastFetchedAt != nil,
            channelError: playlist.lastFetchError,
            guideError: playlist.epgLastFetchError)
    }
}

/// Which part of a channel load is running (M11d).
/// The stage machine always had the counts to show;
/// nothing fed them, so a 103,000-entry Xtream load
/// read "Loading channels…" from the first second to
/// the last (Eric, Dec 10 2026). The phases are the
/// loader's real boundaries: the download (one buffered
/// fetch — no honest count exists yet), checking the
/// stored rows the diff compares against, reading the
/// playlist in 5,000-entry chunks (counts exact: the
/// entries the chunker has consumed, of the entries
/// the file holds), and the finishing pass that deletes
/// what the playlist no longer carries.
enum SourceLoadPhaseV2: Equatable, Sendable {
    case downloading
    case preparing
    /// The stars found in the payload's bytes and
    /// committed before the first general chunk
    /// (FavoritesFirstV2). Only a source with favourites
    /// ever shows it.
    case favoritesFirst
    case reading
    case finishing
}

/// In-flight progress for one source, reported by the
/// loaders while a load runs. Only the loading stages
/// appear here; the resting stages are derived from the
/// facts.
struct SourceLoadProgressV2: Equatable, Sendable {
    var stage: SourceLoadStageV2
    /// The channel load's phase, when the loader knows
    /// it (nil for guide loads and older callers).
    var phase: SourceLoadPhaseV2? = nil
    /// Entries stored so far in the channels stage.
    var channelsStored: Int = 0
    /// Entries in the chunk being read right now, not yet
    /// committed (IngestProgressV2.entriesInFlight).
    var entriesInFlight: Int = 0
    /// Entries the playlist holds in total, once counted
    /// (0 while unknown — downloading / counting).
    var channelsTotal: Int = 0
    /// Channels the guide's index pass marked as covered.
    var guideCovered: Int = 0
    /// Programmes stored so far in the guide stage.
    var programmesStored: Int = 0
    /// Parse heartbeat (EpgIngestProgress): elements
    /// checked, programmes kept, commit tier.
    var guideElementsSeen: Int = 0
    var guideProgrammesKept: Int = 0
    var guideTier: Int = 0
    /// What this source already held when the load began
    /// (M11d, Eric: "I'm not sure the state we were in
    /// since we've done a bunch of builds"). nil until
    /// the stored check has counted; a kind the playlist
    /// does not carry stays nil. The load handles every
    /// state the same way — first load, refresh, a
    /// partial ingest from a killed build, rows present
    /// but never stamped — because it diffs against
    /// stored keys, never against the stamp; these say
    /// which state it was, so a screenshot answers itself.
    var storedChannelsAtStart: Int? = nil
    var storedFilmsAtStart: Int? = nil
    /// How this load relates to an interrupted one, when
    /// it does: "Resumed at 640,000 of 1,215,512 — no
    /// re-download", or why a fresh download was the
    /// honest move. A restart is never silent.
    var resumeText: String? = nil
    /// Favourite channels the favourites-first pass
    /// committed, once it has (0 before, and for a source
    /// with no stars).
    var favoritesStored: Int = 0
    /// Smoothed measured rate and time left, stamped by
    /// the center from real reports (LoadRateTrackerV2).
    /// Nil until enough real work has been seen; the
    /// guide stage has a rate but no ETA, because its
    /// total is genuinely unknown.
    var ratePerSecond: Double? = nil
    var etaSeconds: Double? = nil
}

/// The one snapshot a view reads for a source: stage, the
/// live counts for that stage, and failure detail when
/// there is any.
struct SourceLoadSnapshotV2: Equatable, Sendable {
    var stage: SourceLoadStageV2 = .notLoaded
    var phase: SourceLoadPhaseV2? = nil
    var hasGuide: Bool = false
    var channelsStored: Int = 0
    var entriesInFlight: Int = 0
    var channelsTotal: Int = 0
    var guideCovered: Int = 0
    var programmesStored: Int = 0
    var guideElementsSeen: Int = 0
    var guideProgrammesKept: Int = 0
    var guideTier: Int = 0
    var storedChannelsAtStart: Int? = nil
    var storedFilmsAtStart: Int? = nil
    var failureReason: String? = nil
    var failedStage: SourceLoadStageV2? = nil
    var resumeText: String? = nil
    /// The interruption sentence (stage .interrupted),
    /// counts and all, from the checkpoint marker.
    var interruptedText: String? = nil
    /// Favourite channels already in, from the
    /// favourites-first pass (see the progress value).
    var favoritesStored: Int = 0
    var ratePerSecond: Double? = nil
    var etaSeconds: Double? = nil

    var isLoading: Bool {
        stage == .loadingChannels || stage == .loadingGuide
    }
    /// This source still needs a load the missing-load flow
    /// performs (channels never loaded, or guide never
    /// loaded).
    var needsLoad: Bool {
        stage == .notLoaded || stage == .guidePending || stage == .failed
            || stage == .interrupted
    }
}

/// The state machine: facts + optional in-flight progress
/// → snapshot. Pure — no store, no side effects — so the
/// tests pin every transition directly. (v1's
/// SourceLoadState, clause for clause.)
enum SourceLoadStateV2 {
    static func snapshot(facts: SourceLoadFactsV2,
                         progress: SourceLoadProgressV2?,
                         interrupted: IngestCheckpointV2? = nil) -> SourceLoadSnapshotV2 {
        if let progress {
            return SourceLoadSnapshotV2(
                stage: progress.stage,
                phase: progress.phase,
                hasGuide: facts.hasGuide,
                channelsStored: progress.channelsStored,
                entriesInFlight: progress.entriesInFlight,
                channelsTotal: progress.channelsTotal,
                guideCovered: progress.guideCovered,
                programmesStored: progress.programmesStored,
                guideElementsSeen: progress.guideElementsSeen,
                guideProgrammesKept: progress.guideProgrammesKept,
                guideTier: progress.guideTier,
                storedChannelsAtStart: progress.storedChannelsAtStart,
                storedFilmsAtStart: progress.storedFilmsAtStart,
                resumeText: progress.resumeText,
                favoritesStored: progress.favoritesStored,
                ratePerSecond: progress.ratePerSecond,
                etaSeconds: progress.etaSeconds)
        }
        if let interrupted {
            return SourceLoadSnapshotV2(
                stage: .interrupted,
                hasGuide: facts.hasGuide,
                channelsStored: interrupted.entriesDone,
                channelsTotal: interrupted.entriesTotal,
                interruptedText: interrupted.interruptedText)
        }
        var snap = SourceLoadSnapshotV2(hasGuide: facts.hasGuide)
        guard facts.channelsLoaded else {
            if let error = facts.channelError {
                snap.stage = .failed
                snap.failureReason = error
                snap.failedStage = .loadingChannels
            } else {
                snap.stage = .notLoaded
            }
            return snap
        }
        if facts.hasGuide && !facts.guideLoaded {
            if let error = facts.guideError {
                snap.stage = .failed
                snap.failureReason = error
                snap.failedStage = .loadingGuide
            } else {
                snap.stage = .guidePending
            }
            return snap
        }
        snap.stage = .upToDate
        // Loaded, but the latest refresh of one stage
        // failed: carry it, don't demote. The guide error
        // wins — it's the later stage.
        if let error = facts.guideError {
            snap.failureReason = error
            snap.failedStage = .loadingGuide
        } else if let error = facts.channelError {
            snap.failureReason = error
            snap.failedStage = .loadingChannels
        }
        return snap
    }
}

/// The publish throttle for progress reports: at most one
/// publish per `minInterval` per source, only when the
/// value actually changed, and stage changes always
/// publish at once (they're rare and they're what the
/// user is looking at). Pure value type with the clock
/// injected, so the tests drive it with simulated fast
/// counters. (v1's LoadProgressPublishGate, verbatim.)
struct LoadProgressPublishGateV2: Equatable {
    static let minInterval: TimeInterval = 0.25

    private(set) var lastPublished: SourceLoadProgressV2? = nil
    private(set) var lastPublishAt: Date? = nil
    private(set) var pending: SourceLoadProgressV2? = nil

    /// Offer a new value. Returns the value to publish NOW,
    /// or nil (the value is stashed as pending, or dropped
    /// as a duplicate of what's already published).
    mutating func offer(_ value: SourceLoadProgressV2, now: Date) -> SourceLoadProgressV2? {
        // Progress never goes backward within a load
        // (Dec 10, 2026 — Eric's banner flashing between
        // counts). Reports hop to the main actor as
        // unstructured tasks, so a straggler can arrive
        // after a newer count; a reading report behind
        // the published (or pending) count is stale by
        // construction and is dropped, never shown. A
        // genuinely new load starts from finish()'s reset,
        // so this can never freeze a fresh attempt.
        if value.phase == .reading {
            let floor = max(
                lastPublished?.phase == .reading
                    ? lastPublished?.channelsStored ?? 0 : 0,
                pending?.phase == .reading
                    ? pending?.channelsStored ?? 0 : 0)
            if value.channelsStored < floor { return nil }
        }
        if value == lastPublished {
            pending = nil
            return nil
        }
        let stageChanged = lastPublished?.stage != value.stage
            || lastPublished?.phase != value.phase
        let due = lastPublishAt.map {
            now.timeIntervalSince($0) >= Self.minInterval
        } ?? true
        if stageChanged || due {
            lastPublished = value
            lastPublishAt = now
            pending = nil
            return value
        }
        pending = value
        return nil
    }

    /// Release the pending value once the interval has
    /// passed.
    mutating func flush(now: Date) -> SourceLoadProgressV2? {
        guard let pending else { return nil }
        let due = lastPublishAt.map {
            now.timeIntervalSince($0) >= Self.minInterval
        } ?? true
        guard due else { return nil }
        lastPublished = pending
        lastPublishAt = now
        self.pending = nil
        return pending
    }

    mutating func reset() {
        lastPublished = nil
        lastPublishAt = nil
        pending = nil
    }
}

/// When a running load's committed chunks become
/// VISIBLE — the cadence at which a surface is told to
/// rebuild, per source. Pure, clock injected, so the
/// tests drive it with simulated loads.
///
/// Eric, Dec 10, 2026, on a resumed Riverman load: "on
/// resume, the categories on the side of the guide don't
/// update". The exact reason: the old boundary was a
/// bare mark starting at zero — tick every 100,000
/// entries past it. A resume's FIRST progress report
/// already carries the interrupted load's count, so it
/// consumed the boundary before one new chunk landed,
/// set the mark there, and the next tick owed another
/// 100,000 NEW entries: twenty chunks of a 1.2-million
/// panel, minutes of Debug ingest, and nothing at all
/// when less than that remained. The categories, their
/// counts and the grid are one stage-1 scan, so all of
/// them sat frozen while the bar's counts moved. A fresh
/// load had the same cadence and merely looked less
/// broken, because its first boundary was still ahead.
///
/// The rules now, and the baseline is the fix: the first
/// count a load reports is where it STARTED, never work
/// it did; the first commit past the baseline ticks at
/// once; after that, a tick per `entriesPerTick` new
/// entries or `secondsPerTick` with new commits waiting,
/// whichever comes first, never closer than
/// `minSeconds` (the Guide debounces a rebuild two
/// seconds while a load runs — ticks closer than that
/// would cancel each other's rebuild and show nothing,
/// the same bug wearing a faster costume). Two gates
/// ride one load: the Guide's, tight, because its scan
/// is the channel table's light rows (tens of thousands,
/// never the film catalog) and its sidebar is what the
/// user is looking at; and the catalog's, the old
/// 100,000, because On Demand's rebuild pages films and
/// must not be restarted every few seconds by a sidebar
/// it does not have.
struct LoadVisibilityGateV2: Equatable, Sendable {
    var entriesPerTick: Int
    var secondsPerTick: TimeInterval
    var minSeconds: TimeInterval = 3
    private(set) var baseline: Int? = nil
    private(set) var lastTickEntries: Int = 0
    private(set) var lastTickAt: Date? = nil

    /// The Guide's cadence: a sidebar that moves while
    /// the user watches it, at a scan cost the channel
    /// table can afford.
    static let guide = LoadVisibilityGateV2(
        entriesPerTick: 20_000, secondsPerTick: 10)
    /// On Demand's: the M11d boundary, baseline-fixed.
    static let catalog = LoadVisibilityGateV2(
        entriesPerTick: 100_000, secondsPerTick: .infinity)

    /// One progress report's committed count. True when
    /// the surface should rebuild now.
    mutating func observe(entriesDone: Int, now: Date) -> Bool {
        guard baseline != nil else {
            baseline = entriesDone
            lastTickEntries = entriesDone
            return false
        }
        guard entriesDone > lastTickEntries else { return false }
        guard let last = lastTickAt else {
            // The first commit past the baseline — on a
            // resume, the first chunk the interrupted load
            // never reached.
            noteTick(entriesDone: entriesDone, now: now)
            return true
        }
        let elapsed = now.timeIntervalSince(last)
        guard elapsed >= minSeconds,
              entriesDone - lastTickEntries >= entriesPerTick
                || elapsed >= secondsPerTick
        else { return false }
        noteTick(entriesDone: entriesDone, now: now)
        return true
    }

    /// A tick raised for another reason (the
    /// favourites-first commit): the surface just rebuilt,
    /// so the cadence counts from here — and a load whose
    /// favourites landed before its first reading report
    /// takes that count as its baseline, not as work.
    mutating func noteTick(entriesDone: Int, now: Date) {
        if baseline == nil { baseline = entriesDone }
        lastTickEntries = max(lastTickEntries, entriesDone)
        lastTickAt = now
    }
}

/// Measured load rate, smoothed, with an honest ETA
/// (Dec 10, 2026, late). Pure value type, clock injected.
/// Rules: nothing is shown until at least three seconds
/// of real, advancing work; the rate is an exponential
/// blend of interval rates so one slow chunk does not
/// swing it; a phase change or a count going backward
/// starts over; an ETA exists only when a real total
/// does. Presentation rounds to a range, never a fake
/// exact minute.
struct LoadRateTrackerV2: Equatable, Sendable {
    private(set) var key: String?
    private(set) var startCount = 0
    private(set) var startAt: Date?
    private(set) var lastCount = 0
    private(set) var lastAt: Date?
    private(set) var rate: Double?

    mutating func observe(
        key: String, count: Int, total: Int, now: Date
    ) -> (rate: Double?, eta: Double?) {
        if key != self.key || count < lastCount {
            self = LoadRateTrackerV2()
            self.key = key
            startCount = count; startAt = now
            lastCount = count; lastAt = now
            return (nil, nil)
        }
        if let lastAt, count > lastCount {
            let dt = now.timeIntervalSince(lastAt)
            if dt >= 0.5 {
                let instant = Double(count - lastCount) / dt
                rate = rate.map { $0 * 0.7 + instant * 0.3 } ?? instant
                self.lastCount = count; self.lastAt = now
            }
        }
        guard let rate, rate > 0, let startAt,
              now.timeIntervalSince(startAt) >= 3,
              count > startCount else { return (nil, nil) }
        let eta = total > count ? Double(total - count) / rate : nil
        return (rate, eta)
    }

    /// "about 4-7 min left" / "under a minute left" /
    /// "about 1-2 hours left": a range around the
    /// estimate, wider the longer it is.
    static func etaText(seconds: Double) -> String {
        if seconds < 45 { return "under a minute left" }
        if seconds < 3600 {
            let lo = max(1, Int((seconds * 0.75 / 60).rounded()))
            let hi = max(lo + 1, Int((seconds * 1.4 / 60).rounded()))
            return "about \(lo)-\(hi) min left"
        }
        let lo = max(1, Int((seconds * 0.75 / 3600).rounded()))
        let hi = max(lo + 1, Int((seconds * 1.4 / 3600).rounded()))
        return "about \(lo)-\(hi) hours left"
    }

    static func rateText(perSecond: Double, noun: String) -> String {
        let rounded = perSecond >= 100
            ? (perSecond / 10).rounded() * 10 : perSecond.rounded()
        return "~\(Int(rounded).formatted()) \(noun)/sec"
    }
}

/// The app-level owner of in-flight load progress, keyed
/// by playlist slug. The loaders report; views read. The
/// throttle gate sits in front of every publish, so a fast
/// counter underneath can't invalidate views at counter
/// rate (A.5).
@MainActor
final class GuideLoadCenter: ObservableObject {
    /// Latest PUBLISHED progress per slug. Empty for a
    /// source with no load in flight — its snapshot then
    /// derives from the playlist row's facts alone.
    @Published private(set) var progressBySlug: [String: SourceLoadProgressV2] = [:]
    /// Interrupted loads by slug, from the checkpoint
    /// markers on disk. The runner (the loaders' owner)
    /// refreshes this at launch and at every load
    /// boundary; views only read it.
    @Published private(set) var interruptedBySlug: [String: IngestCheckpointV2] = [:]

    func setInterrupted(_ markers: [IngestCheckpointV2]) {
        let next = Dictionary(
            markers.map { ($0.slug, $0) }, uniquingKeysWith: { first, _ in first })
        if next != interruptedBySlug { interruptedBySlug = next }
    }

    func interrupted(for slug: String) -> IngestCheckpointV2? {
        interruptedBySlug[slug]
    }

    private var gates: [String: LoadProgressPublishGateV2] = [:]
    private var rateTrackers: [String: LoadRateTrackerV2] = [:]
    private var flushTask: Task<Void, Never>?

    /// Report in-flight progress for one source. Called by
    /// the loaders only; throttled + change-only before
    /// anything is published.
    func report(slug: String, progress: SourceLoadProgressV2) {
        var progress = progress
        // Rate from the real counts this stage reports:
        // entries read of a known total, or programs
        // stored with no total (rate only, never an
        // invented ETA). Stamped here so the loading
        // window, banners and Settings all say the same.
        var tracker = rateTrackers[slug] ?? LoadRateTrackerV2()
        let measured: (rate: Double?, eta: Double?)
        if progress.stage == .loadingChannels, progress.phase == .reading {
            measured = tracker.observe(
                key: "reading", count: progress.channelsStored,
                total: progress.channelsTotal, now: Date())
        } else if progress.stage == .loadingGuide, progress.programmesStored > 0 {
            measured = tracker.observe(
                key: "guide", count: progress.programmesStored,
                total: 0, now: Date())
        } else {
            measured = (nil, nil)
        }
        rateTrackers[slug] = tracker
        progress.ratePerSecond = measured.rate
        progress.etaSeconds = measured.eta
        var gate = gates[slug] ?? LoadProgressPublishGateV2()
        let publish = gate.offer(progress, now: Date())
        gates[slug] = gate
        if let publish {
            progressBySlug[slug] = publish
        } else if gate.pending != nil {
            scheduleFlush()
        }
    }

    /// A source's load ended — finished, failed, or
    /// cancelled. Its progress clears; the snapshot now
    /// derives from the playlist row (stamps + stored
    /// errors), which is also how a failure survives: the
    /// row carries it, not this center.
    func finish(slug: String) {
        gates[slug]?.reset()
        gates[slug] = nil
        rateTrackers[slug] = nil
        if progressBySlug[slug] != nil {
            progressBySlug[slug] = nil
        }
    }

    /// The published progress for one source, if a load is
    /// in flight. A read: never starts or changes anything.
    func progress(for slug: String) -> SourceLoadProgressV2? {
        progressBySlug[slug]
    }

    private func scheduleFlush() {
        guard flushTask == nil else { return }
        flushTask = Task { [weak self] in
            while true {
                try? await Task.sleep(for: .milliseconds(260))
                guard let self else { return }
                var anyPending = false
                let now = Date()
                for slug in Array(gates.keys) {
                    guard var gate = gates[slug] else { continue }
                    if let publish = gate.flush(now: now) {
                        progressBySlug[slug] = publish
                    }
                    gates[slug] = gate
                    if gate.pending != nil { anyPending = true }
                }
                if !anyPending {
                    flushTask = nil
                    return
                }
            }
        }
    }
}

/// The Guide bar's aggregate over every enabled source:
/// is anything loading (and what), how many sources still
/// need a load, how many failed, and whether everything is
/// up to date (the bar then shows nothing at all).
struct SourceLoadAggregateV2: Equatable {
    var loadingText: String? = nil
    /// The loading source by name, and its snapshot —
    /// the full-screen loading state draws the real
    /// fraction from these, not from parsing the text.
    var loadingName: String? = nil
    var loadingSnapshot: SourceLoadSnapshotV2? = nil
    var needsLoadCount: Int = 0
    var failedCount: Int = 0
    var interruptedCount: Int = 0
    var allUpToDate: Bool = true

    var anyLoading: Bool { loadingText != nil }
    /// The offer line for the not-loading case.
    var offerText: String {
        if interruptedCount > 0 {
            return interruptedCount == 1
                ? "A load was interrupted — it can pick up where it left off."
                : "\(interruptedCount) loads were interrupted — they can pick up where they left off."
        }
        if failedCount > 0 {
            return failedCount == 1
                ? "A source failed to load."
                : "\(failedCount) sources failed to load."
        }
        return "Some sources haven't finished loading yet."
    }
}

enum SourceLoadAggregateBuilderV2 {
    static func build(
        _ items: [(name: String, snapshot: SourceLoadSnapshotV2)]
    ) -> SourceLoadAggregateV2 {
        var aggregate = SourceLoadAggregateV2()
        for item in items {
            let snap = item.snapshot
            if snap.stage != .upToDate { aggregate.allUpToDate = false }
            if snap.needsLoad { aggregate.needsLoadCount += 1 }
            if snap.stage == .failed { aggregate.failedCount += 1 }
            if snap.stage == .interrupted { aggregate.interruptedCount += 1 }
            if aggregate.loadingText == nil, snap.isLoading {
                aggregate.loadingText =
                    "\(item.name) — \(SourceLoadPresentationV2.label(for: snap, isVod: false))"
                aggregate.loadingName = item.name
                aggregate.loadingSnapshot = snap
            }
        }
        return aggregate
    }
}

/// Plain-language labels for a snapshot — the one wording
/// the Guide's per-source list and Settings' source rows
/// share. (v1's SourceLoadPresentation, verbatim.)
enum SourceLoadPresentationV2 {
    static func label(for snap: SourceLoadSnapshotV2, isVod: Bool) -> String {
        let base = baseLabel(for: snap, isVod: isVod)
        // A resumed (or honestly restarted) load says so
        // beside its counts, for the whole load.
        if snap.isLoading, let note = snap.resumeText {
            return base + " · " + note
        }
        return base
    }

    private static func baseLabel(for snap: SourceLoadSnapshotV2, isVod: Bool) -> String {
        switch snap.stage {
        case .interrupted:
            return snap.interruptedText ?? "Load was interrupted."
        case .notLoaded:
            return "Not loaded"
        case .loadingChannels:
            let noun = isVod ? "films" : "channels"
            switch snap.phase {
            case .downloading:
                return "Downloading the playlist…"
            case .preparing:
                return snap.channelsTotal > 0
                    ? "Checking what's already stored… \(snap.channelsTotal.formatted()) entries to read"
                    : "Checking what's already stored…"
            case .favoritesFirst:
                return snap.favoritesStored > 0
                    ? "Your \(snap.favoritesStored.formatted()) favorite\(snap.favoritesStored == 1 ? "" : "s") \(snap.favoritesStored == 1 ? "is" : "are") in — loading the rest…"
                    : "Loading your favorites first…"
            case .reading:
                // Entries, not channels: a both-kind
                // Xtream file is channels and films in
                // one list, and the count is the file's
                // entries consumed — exact either way.
                var base = "Loading \(noun)… \(snap.channelsStored.formatted()) of \(snap.channelsTotal.formatted()) entries"
                if snap.entriesInFlight > 0 {
                    base += " · reading the next \(snap.entriesInFlight.formatted())"
                }
                if let rate = snap.ratePerSecond {
                    base += " · " + LoadRateTrackerV2.rateText(perSecond: rate, noun: "entries")
                    if let eta = snap.etaSeconds {
                        base += " · " + LoadRateTrackerV2.etaText(seconds: eta)
                    }
                }
                return base
            case .finishing:
                return "Finishing up…"
            case nil:
                break
            }
            if snap.channelsTotal > 0 {
                return "Loading \(noun)… \(snap.channelsStored.formatted()) of \(snap.channelsTotal.formatted())"
            }
            return "Loading \(noun)…"
        case .loadingGuide:
            if snap.programmesStored > 0 {
                var base = "Loading guide… \(snap.programmesStored.formatted()) programs stored"
                if snap.guideTier > 0 {
                    base += " · priority \(snap.guideTier) of 4"
                }
                if snap.favoritesStored > 0 { base += " · favorites in" }
                if let rate = snap.ratePerSecond {
                    base += " · " + LoadRateTrackerV2.rateText(perSecond: rate, noun: "programs")
                }
                return base
            }
            if snap.guideElementsSeen > 0 {
                // The stage that used to be silence (Dec
                // 11, 2026): a moving count, so slow and
                // stuck never look the same again.
                return "Loading guide… reading programs: \(snap.guideElementsSeen.formatted()) checked, \(snap.guideProgrammesKept.formatted()) for your \(snap.guideCovered.formatted()) covered channels"
            }
            if snap.guideCovered > 0 {
                return "Loading guide… \(snap.guideCovered.formatted()) channels covered, reading programs"
            }
            return "Loading guide…"
        case .guidePending:
            return "Channels loaded · guide not loaded"
        case .upToDate:
            let base = snap.hasGuide ? "Guide loaded" : "Loaded"
            return snap.failureReason != nil ? "\(base) · last load failed" : base
        case .failed:
            let reason = snap.failureReason ?? "unknown error"
            return snap.failedStage == .loadingGuide
                ? "Guide load failed — \(reason)"
                : "Load failed — \(reason)"
        }
    }
}

extension SourceLoadPresentationV2 {
    /// The real fraction, when one exists: the reading
    /// phase's entries consumed of entries held. Nil
    /// everywhere else — a download with no declared
    /// count and a guide load whose total is unknown
    /// get a moving indicator, never a fake percentage.
    static func fraction(for snap: SourceLoadSnapshotV2) -> Double? {
        guard snap.stage == .loadingChannels,
              snap.phase == .reading || snap.phase == .finishing,
              snap.channelsTotal > 0
        else { return nil }
        return min(1, max(0, Double(snap.channelsStored)
            / Double(snap.channelsTotal)))
    }
}

extension SourceLoadPresentationV2 {
    /// What the source held when this load began, in
    /// words — nil until counted. Zero says first load;
    /// a partial count says an earlier build got part
    /// way; either way the load resumes by diffing keys.
    static func storedText(for snap: SourceLoadSnapshotV2) -> String? {
        var parts: [String] = []
        if let n = snap.storedChannelsAtStart {
            parts.append("\(n.formatted()) channel\(n == 1 ? "" : "s")")
        }
        if let n = snap.storedFilmsAtStart {
            parts.append("\(n.formatted()) film\(n == 1 ? "" : "s")")
        }
        guard !parts.isEmpty else { return nil }
        let total = (snap.storedChannelsAtStart ?? 0) + (snap.storedFilmsAtStart ?? 0)
        return total == 0
            ? "First load — nothing stored for this source yet."
            : "Already stored when this load began: " + parts.joined(separator: ", ") + "."
    }
}
