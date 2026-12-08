// SourceLoadStatus.swift
//
// Per-source load state for the whole app: where every playlist
// stands in its load — channels, then guide — as plain-value
// snapshots any view can read WITHOUT triggering work.
//
// Why this exists: load progress used to live in the views that
// started the loads (the Guide's offer bar + a spinner), so it
// reset or vanished on tab switches and sheet dismissals, and
// neither the Guide nor Settings could say per source what stage
// a load was in, how far it had got, or which stage failed. The
// state now lives here, owned by the load coordination layer:
//
//   - The LOADERS are the only writers. PlaylistLoader's
//     (already throttled) progress reports and EpgLoader's batch
//     points publish into SourceLoadCenter; the playlist rows
//     themselves carry the resting facts (lastFetchedAt,
//     epgLastFetchedAt, and the stored per-stage errors).
//   - The SNAPSHOT for a source is a pure derivation
//     (SourceLoadState.snapshot) from those facts plus any
//     in-flight progress. Views — the Guide's load bar, the
//     Settings source rows — read snapshots; reading never
//     starts, restarts, or clears anything.
//   - Publishing is throttled and change-only (see
//     LoadProgressPublishGate): progress reporting can never
//     become its own invalidation source.
//
// One honest addition to the textbook chain
// (notLoaded → loadingChannels → loadingGuide → upToDate /
// failed): channels and guide load in SEPARATE passes in this
// app, and a source can rest between them — channels in, guide
// never attempted. That rest state is `guidePending`, distinct
// from `notLoaded` (nothing in) and from `upToDate`.

import Combine
import Foundation
import SwiftData

/// Where one source stands in its load.
enum SourceLoadStage: Equatable, Sendable {
    /// Channels never loaded (the playlist row's lastFetchedAt
    /// is still nil).
    case notLoaded
    /// A playlist refresh is in flight (download / parse /
    /// store — the loader's phases all read as this one stage).
    case loadingChannels
    /// A guide (EPG) refresh is in flight.
    case loadingGuide
    /// Channels are in; the source has a guide URL but no guide
    /// load has ever completed.
    case guidePending
    /// Channels in, and the guide too (or the source has no
    /// guide). A failed LATER refresh does not demote a source
    /// out of this stage — the snapshot carries the reason in
    /// `failureReason` with `failedStage` set, so the state can
    /// say "loaded, last refresh failed" without lying either
    /// way.
    case upToDate
    /// The load this source still needs last failed:
    /// `failedStage` says which stage, `failureReason` why, in
    /// plain language.
    case failed
}

/// The resting facts about one source, read off its playlist
/// row. Plain values: building them is property reads only.
struct SourceLoadFacts: Equatable, Sendable {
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

    init(_ playlist: UserPlaylist) {
        self.init(
            hasGuide: !playlist.epgURL.isEmpty,
            channelsLoaded: playlist.lastFetchedAt != nil,
            guideLoaded: playlist.epgLastFetchedAt != nil,
            channelError: playlist.lastFetchError,
            guideError: playlist.epgLastFetchError)
    }
}

/// In-flight progress for one source, reported by the loaders
/// while a load runs. Only the loading stages appear here; the
/// resting stages are derived from the facts.
struct SourceLoadProgress: Equatable, Sendable {
    var stage: SourceLoadStage
    /// Entries stored so far in the channels stage.
    var channelsStored: Int = 0
    /// Entries the playlist holds in total, once counted
    /// (0 while unknown — downloading / counting).
    var channelsTotal: Int = 0
    /// Channels the guide's index pass marked as covered.
    var guideCovered: Int = 0
    /// Programmes stored so far in the guide stage.
    var programmesStored: Int = 0
}

/// The one snapshot a view reads for a source: stage, the live
/// counts for that stage, and failure detail when there is any.
struct SourceLoadSnapshot: Equatable, Sendable {
    var stage: SourceLoadStage = .notLoaded
    var hasGuide: Bool = false
    var channelsStored: Int = 0
    var channelsTotal: Int = 0
    var guideCovered: Int = 0
    var programmesStored: Int = 0
    var failureReason: String? = nil
    var failedStage: SourceLoadStage? = nil

    var isLoading: Bool {
        stage == .loadingChannels || stage == .loadingGuide
    }
    /// This source still needs a load the missing-load flow
    /// performs (channels never loaded, or guide never loaded).
    var needsLoad: Bool {
        stage == .notLoaded || stage == .guidePending || stage == .failed
    }
}

/// The state machine: facts + optional in-flight progress →
/// snapshot. Pure — no store, no side effects — so the tests
/// pin every transition directly.
enum SourceLoadState {
    static func snapshot(facts: SourceLoadFacts,
                         progress: SourceLoadProgress?) -> SourceLoadSnapshot {
        if let progress {
            return SourceLoadSnapshot(
                stage: progress.stage,
                hasGuide: facts.hasGuide,
                channelsStored: progress.channelsStored,
                channelsTotal: progress.channelsTotal,
                guideCovered: progress.guideCovered,
                programmesStored: progress.programmesStored)
        }
        var snap = SourceLoadSnapshot(hasGuide: facts.hasGuide)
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
        // Loaded, but the latest refresh of one stage failed:
        // carry it, don't demote. The guide error wins — it's
        // the later stage.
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
/// publish per `minInterval` per source, only when the value
/// actually changed, and stage changes always publish at once
/// (they're rare and they're what the user is looking at).
/// Pure value type with the clock injected, so the tests drive
/// it with simulated fast counters.
struct LoadProgressPublishGate: Equatable {
    static let minInterval: TimeInterval = 0.25

    private(set) var lastPublished: SourceLoadProgress? = nil
    private(set) var lastPublishAt: Date? = nil
    private(set) var pending: SourceLoadProgress? = nil

    /// Offer a new value. Returns the value to publish NOW, or
    /// nil (the value is stashed as pending, or dropped as a
    /// duplicate of what's already published).
    mutating func offer(_ value: SourceLoadProgress, now: Date) -> SourceLoadProgress? {
        if value == lastPublished {
            pending = nil
            return nil
        }
        let stageChanged = lastPublished?.stage != value.stage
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

    /// Release the pending value once the interval has passed.
    mutating func flush(now: Date) -> SourceLoadProgress? {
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

/// The app-level owner of in-flight load progress, keyed by
/// playlist slug. The loaders report; views read. Follows the
/// PlaylistRefreshStatus pattern (a shared ObservableObject),
/// with the throttle gate in front of every publish so a fast
/// counter underneath can't invalidate views at counter rate.
@MainActor
final class SourceLoadCenter: ObservableObject {
    static let shared = SourceLoadCenter()

    /// Latest PUBLISHED progress per slug. Empty for a source
    /// with no load in flight — its snapshot then derives from
    /// the playlist row's facts alone.
    @Published private(set) var progressBySlug: [String: SourceLoadProgress] = [:]

    private var gates: [String: LoadProgressPublishGate] = [:]
    private var flushTask: Task<Void, Never>?

    /// Report in-flight progress for one source. Called by the
    /// loaders only; throttled + change-only before anything is
    /// published.
    func report(slug: String, progress: SourceLoadProgress) {
        var gate = gates[slug] ?? LoadProgressPublishGate()
        let publish = gate.offer(progress, now: Date())
        gates[slug] = gate
        if let publish {
            progressBySlug[slug] = publish
        } else if gate.pending != nil {
            scheduleFlush()
        }
    }

    /// A source's load ended — finished, failed, or cancelled.
    /// Its progress clears; the snapshot now derives from the
    /// playlist row (stamps + stored errors), which is also how
    /// a failure survives: the row carries it, not this center.
    func finish(slug: String) {
        gates[slug]?.reset()
        gates[slug] = nil
        if progressBySlug[slug] != nil {
            progressBySlug[slug] = nil
        }
    }

    /// The published progress for one source, if a load is in
    /// flight. A read: never starts or changes anything.
    func progress(for slug: String) -> SourceLoadProgress? {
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

/// The Guide bar's aggregate over every enabled source: is
/// anything loading (and what), how many sources still need a
/// load, how many failed, and whether everything is up to
/// date (the bar then shows nothing at all).
struct SourceLoadAggregate: Equatable {
    var loadingText: String? = nil
    var needsLoadCount: Int = 0
    var failedCount: Int = 0
    var allUpToDate: Bool = true

    var anyLoading: Bool { loadingText != nil }
    /// The offer line for the not-loading case.
    var offerText: String {
        if failedCount > 0 {
            return failedCount == 1
                ? "A source failed to load."
                : "\(failedCount) sources failed to load."
        }
        return "Some sources haven't finished loading yet."
    }
}

enum SourceLoadAggregateBuilder {
    static func build(
        _ items: [(name: String, snapshot: SourceLoadSnapshot)]
    ) -> SourceLoadAggregate {
        var aggregate = SourceLoadAggregate()
        for item in items {
            let snap = item.snapshot
            if snap.stage != .upToDate { aggregate.allUpToDate = false }
            if snap.needsLoad { aggregate.needsLoadCount += 1 }
            if snap.stage == .failed { aggregate.failedCount += 1 }
            if aggregate.loadingText == nil, snap.isLoading {
                aggregate.loadingText =
                    "\(item.name) — \(SourceLoadPresentation.label(for: snap, isVod: false))"
            }
        }
        return aggregate
    }
}

/// Plain-language labels for a snapshot — the one wording the
/// Guide's per-source list and Settings' source rows share.
enum SourceLoadPresentation {
    static func label(for snap: SourceLoadSnapshot, isVod: Bool) -> String {
        switch snap.stage {
        case .notLoaded:
            return "Not loaded"
        case .loadingChannels:
            let noun = isVod ? "films" : "channels"
            if snap.channelsTotal > 0 {
                return "Loading \(noun)… \(snap.channelsStored.formatted()) of \(snap.channelsTotal.formatted())"
            }
            return "Loading \(noun)…"
        case .loadingGuide:
            if snap.programmesStored > 0 {
                return "Loading guide… \(snap.programmesStored.formatted()) programmes"
            }
            if snap.guideCovered > 0 {
                return "Loading guide… \(snap.guideCovered.formatted()) channels covered"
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
