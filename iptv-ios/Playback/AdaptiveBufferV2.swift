// AdaptiveBufferV2.swift
//
// Dynamic buffering (Eric, Dec 10, 2026, 23:27 EST:
// "anyway we can have our buffering be a bit dynamic, so
// if 20 seconds isn't enough we can add a little time to
// it"; 23:29: "maybe we shoot for a smaller range like
// 20-40 seconds?"). So 20-40, never 60.
//
// Steps (25-45 since Dec 11, 2026; originally 20/26/33/40): live 25 / 31 / 38 / 45 - each about a quarter
// more than the last, enough to change whether a brief
// upstream stall reaches the screen, small enough that
// one step is not a visible jump in live delay. Films
// keep their higher start inside the same ceiling:
// 35 / 40 / 45 (a film has no live edge to fall behind,
// but a bigger buffer is still a slower start and more
// memory, so it shares the 45 cap).
//
// What counts as a stall is the playhead NOT ADVANCING
// while playback is intended, after playback has really
// started - never delegate noise. VLC reported
// "buffering" dozens of times a second on a 4K film
// that played fine (Dec 10); a policy keyed on that
// would pin every host at the ceiling in a minute.
//
// Memory is per HOST and kind, not per channel: stalls
// are a panel/edge property, channels on one panel share
// it, and per-channel data is too sparse to ever learn.
// Host only - no path, query, username or token ever
// reaches the store (Xtream URLs carry credentials in
// the path). UserDefaults bookkeeping, never catalog
// rows, never synced: the right buffer on the A8 TV is
// not the right buffer on the phone.
//
// Tradeoff, named in Settings too: a bigger buffer is a
// slower start and channel change, and live runs that
// much further behind the edge. The 40 cap IS the live
// latency guard - playback can never drift minutes
// behind live on this policy's account.
//
// Engines differ, honestly: AVPlayer's
// preferredForwardBufferDuration is raised mid-session
// the moment a step is earned. VLC's network-caching is
// a start-time option, so a step earned in VLC applies
// from the next opening, and the diagnostic says so.
// Proxy prefetch depth follows the target within a byte
// budget (seconds of 4K on a 2 GB Apple TV is a memory
// claim, not a setting).

import Foundation
import SwiftUI

/// The pure policy: ladders, when a stall earns a step,
/// when a clean session gives one back.
nonisolated enum AdaptiveBufferPolicyV2 {
    // 25-45 (Eric, Dec 11, 2026 01:10 EST: "update the
    // default buffer to 25 -> 45"; was 20-40). Same step
    // COUNT, deliberately: learning is stored as a step
    // index per host, so migration is the ladder itself --
    // a host at the old 20 start is at 25, a host that
    // earned the old 40 ceiling is at 45 (never lowered),
    // nothing reset, no stored value rewritten.
    nonisolated static let liveSteps: [Double] = [25, 31, 38, 45]
    nonisolated static let vodSteps: [Double] = [35, 40, 45]
    /// A playhead frozen this long, playback intended,
    /// is one real stall.
    nonisolated static let stallSeconds: Double = 2.5
    /// Steps are at least this far apart, so one bad
    /// minute cannot climb the whole ladder.
    /// 30, not 90 (Eric, Dec 10, 2026 23:59 EST, ABC
    /// freezing periodically): 90 seconds between raises
    /// meant four and a half minutes of freezing to reach
    /// the ceiling he needed in the first minute. Decay
    /// stays slow; learning up should not be.
    nonisolated static let stepCooldownSeconds: Double = 30
    /// A freeze this long is a minor stall; three inside
    /// two minutes are a stall for learning. The 2.5s
    /// threshold alone never trips on the 1-2s periodic
    /// freezes Eric actually saw.
    nonisolated static let minorStallSeconds: Double = 1.0
    nonisolated static let minorStallsPerStall = 3
    nonisolated static let minorStallWindowSeconds: Double = 120
    /// A clean session at least this long gives one step
    /// back. Slow on purpose: re-earning a step costs a
    /// stall Eric sees; holding one costs a few seconds
    /// of delay he mostly does not.
    nonisolated static let cleanSessionSeconds: Double = 900

    static func steps(live: Bool) -> [Double] { live ? liveSteps : vodSteps }

    static func seconds(step: Int, live: Bool) -> Double {
        let ladder = steps(live: live)
        return ladder[min(max(0, step), ladder.count - 1)]
    }

    /// One stall earns a step (Eric asked for "a little
    /// time" when 20 is not enough, and a real 2.5 s
    /// freeze is that evidence), subject to the cooldown
    /// and the ceiling.
    static func escalatedStep(
        current: Int, live: Bool,
        secondsSinceLastStep: Double?
    ) -> Int? {
        guard current < steps(live: live).count - 1 else { return nil }
        if let secondsSinceLastStep,
           secondsSinceLastStep < stepCooldownSeconds { return nil }
        return current + 1
    }

    static func decayedStep(
        current: Int, sessionSeconds: Double, stalls: Int
    ) -> Int {
        guard current > 0, stalls == 0,
              sessionSeconds >= cleanSessionSeconds else { return current }
        return current - 1
    }

    /// VLC network-caching for a step. Deliberately NOT
    /// the AVPlayer seconds: libvlc fills this cache
    /// before it starts, so 45 s here would be a 45 s
    /// channel change. The ladder still moves the right
    /// way, from tonight's proven bases.
    static func vlcMilliseconds(step: Int, live: Bool) -> Int {
        // Raised with the 25-45 range but capped well
        // under it (15s live, 16s film): network-caching
        // is memory libvlc holds and time it spends
        // filling, and 45s of a high-bitrate stream on a
        // 2 GB A8 is a memory claim and a slow channel
        // change. Diagnostics show target and cache both.
        let ladder = live ? [6_000, 9_000, 12_000, 15_000]
                          : [10_000, 13_000, 16_000]
        return ladder[min(max(0, step), ladder.count - 1)]
    }

    /// Proxy prefetch for a target: segments kept follow
    /// the seconds, total bytes never cross the platform
    /// budget (the TV floor is 2 GB total).
    static func prefetchSegments(targetSeconds: Double) -> Int {
        min(12, max(4, Int(targetSeconds / 5)))
    }
    nonisolated static var prefetchByteBudget: Int {
        #if os(tvOS)
        return 48 * 1024 * 1024
        #else
        return 96 * 1024 * 1024
        #endif
    }

    /// The store key: host and kind only. An unparseable
    /// address learns nothing rather than storing the
    /// address itself.
    static func key(urlString: String, live: Bool) -> String? {
        guard let host = URL(string: urlString)?.host, !host.isEmpty
        else { return nil }
        return (live ? "live|" : "vod|") + host.lowercased()
    }
}

/// Playhead stall detection, pure and clock-injected.
/// Feed it samples; it answers true exactly once per
/// frozen episode, and only after the playhead has
/// really advanced at least once (startup buffering is
/// the bounded-start watchdog's job, not a stall).
nonisolated struct StallDetectorV2: Equatable, Sendable {
    private(set) var hasAdvanced = false
    private(set) var stalls = 0
    private var lastTime: Double?
    private var frozenSince: Date?
    private var reportedThisEpisode = false
    private var minorStalls: [Date] = []
    private(set) var minorStallCount = 0

    /// How long the playhead has been frozen, nil when
    /// it is moving (recovery's truth -- delegate state
    /// says "playing" over frozen pictures).
    func frozenDuration(now: Date) -> Double? {
        guard hasAdvanced, let frozenSince else { return nil }
        return now.timeIntervalSince(frozenSince)
    }

    mutating func sample(
        playhead: Double, intendedPlaying: Bool, now: Date
    ) -> Bool {
        guard intendedPlaying, playhead.isFinite else {
            frozenSince = nil
            reportedThisEpisode = false
            lastTime = playhead.isFinite ? playhead : lastTime
            return false
        }
        defer { lastTime = playhead }
        guard let last = lastTime else { return false }
        // A jump either way (a seek, a resume, a live
        // window slide) is movement, not a stall.
        if abs(playhead - last) > 0.25 {
            if playhead > last { hasAdvanced = true }
            // A short freeze that just ended counts too.
            var learned = false
            if let frozenSince, !reportedThisEpisode,
               now.timeIntervalSince(frozenSince)
                   >= AdaptiveBufferPolicyV2.minorStallSeconds {
                minorStallCount += 1
                minorStalls = minorStalls.filter {
                    now.timeIntervalSince($0)
                        < AdaptiveBufferPolicyV2.minorStallWindowSeconds
                } + [now]
                if minorStalls.count
                    >= AdaptiveBufferPolicyV2.minorStallsPerStall {
                    minorStalls = []
                    stalls += 1
                    learned = true
                }
            }
            frozenSince = nil
            reportedThisEpisode = false
            return learned
        }
        guard hasAdvanced else { return false }
        if frozenSince == nil { frozenSince = now }
        guard let frozenSince,
              now.timeIntervalSince(frozenSince)
                >= AdaptiveBufferPolicyV2.stallSeconds,
              !reportedThisEpisode else { return false }
        reportedThisEpisode = true
        stalls += 1
        return true
    }
}

/// The remembered steps, plus the Settings choice.
/// "auto" is the policy; a fixed number pins every host
/// to that many seconds and learns nothing.
@MainActor
final class AdaptiveBufferCenterV2 {
    static let shared = AdaptiveBufferCenterV2()
    private let defaults: UserDefaults
    private static let stepsKey = "adaptiveBufferStepsV2"
    private static let notesKey = "adaptiveBufferNotesV2"

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    var fixedSeconds: Double? {
        let raw = defaults.string(forKey: AppSettingsKey.bufferMode) ?? "auto"
        guard let value = Double(raw) else { return nil }
        // A fixed choice from the 20-40 era maps to the
        // same ladder step in 25-45; anything else clamps
        // into the range. Read defensively, never reset.
        let migrated: [Double: Double] = [20: 25, 26: 31, 33: 38, 40: 45]
        return migrated[value] ?? min(45, max(25, value))
    }

    private var stepsByKey: [String: Int] {
        get { defaults.dictionary(forKey: Self.stepsKey) as? [String: Int] ?? [:] }
        set { defaults.set(newValue, forKey: Self.stepsKey) }
    }
    private var notesByKey: [String: String] {
        get { defaults.dictionary(forKey: Self.notesKey) as? [String: String] ?? [:] }
        set { defaults.set(newValue, forKey: Self.notesKey) }
    }

    func step(forKey key: String?) -> Int {
        key.flatMap { stepsByKey[$0] } ?? 0
    }

    /// The target to start with, and why, for diagnostics.
    func target(key: String?, live: Bool) -> (seconds: Double, note: String) {
        if let fixedSeconds {
            return (fixedSeconds, "fixed at \(Int(fixedSeconds))s in Settings")
        }
        let step = step(forKey: key)
        let seconds = AdaptiveBufferPolicyV2.seconds(step: step, live: live)
        if step == 0 { return (seconds, "auto, the starting buffer") }
        let why = key.flatMap { notesByKey[$0] } ?? "this host stalled before"
        return (seconds, "auto, raised for this host: \(why)")
    }

    func vlcMilliseconds(key: String?, live: Bool) -> Int {
        if let fixedSeconds {
            // The fixed seconds mapped onto the VLC ladder
            // by nearest step, for the start-delay reason
            // in the policy.
            let ladder = AdaptiveBufferPolicyV2.steps(live: live)
            let step = ladder.indices.min {
                abs(ladder[$0] - fixedSeconds) < abs(ladder[$1] - fixedSeconds)
            } ?? 0
            return AdaptiveBufferPolicyV2.vlcMilliseconds(step: step, live: live)
        }
        return AdaptiveBufferPolicyV2.vlcMilliseconds(
            step: step(forKey: key), live: live)
    }

    /// A real stall. Returns the new target when a step
    /// was earned, nil when the cooldown, the ceiling or
    /// a fixed setting says no.
    func noteStall(
        key: String?, live: Bool, secondsSinceLastStep: Double?
    ) -> Double? {
        guard fixedSeconds == nil, let key else { return nil }
        let current = step(forKey: key)
        guard let next = AdaptiveBufferPolicyV2.escalatedStep(
            current: current, live: live,
            secondsSinceLastStep: secondsSinceLastStep) else { return nil }
        var steps = stepsByKey; steps[key] = next; stepsByKey = steps
        var notes = notesByKey
        notes[key] = "the picture froze mid-stream, so the buffer grew"
        notesByKey = notes
        return AdaptiveBufferPolicyV2.seconds(step: next, live: live)
    }

    /// A session ended: a long clean one gives a step back.
    func noteSessionEnd(key: String?, sessionSeconds: Double, stalls: Int) {
        guard fixedSeconds == nil, let key else { return }
        let current = step(forKey: key)
        let next = AdaptiveBufferPolicyV2.decayedStep(
            current: current, sessionSeconds: sessionSeconds, stalls: stalls)
        guard next != current else { return }
        var steps = stepsByKey
        if next == 0 { steps[key] = nil } else { steps[key] = next }
        stepsByKey = steps
    }

    /// Settings' honest summary: what auto has learned.
    var learnedSummary: String {
        let raised = stepsByKey.values.filter { $0 > 0 }.count
        if raised == 0 {
            return "Auto has not needed to raise any host yet."
        }
        return "Auto has raised the buffer for \(raised) host\(raised == 1 ? "" : "s") that stalled. A long clean session lowers it again."
    }

    func forgetLearned() {
        stepsByKey = [:]
        notesByKey = [:]
    }
}

/// One session's stall watch: polls the playhead once a
/// second (cheap, and the only witness that cannot be
/// fooled by delegate noise), escalates through the
/// center, and reports the session's cleanliness at the
/// end. The model owns it and stops it with playback.
@MainActor
final class AdaptiveBufferMonitorV2 {
    let key: String?
    let live: Bool
    private var detector = StallDetectorV2()
    private var task: Task<Void, Never>?
    private let startedAt = Date()
    private var lastStepAt: Date?
    private var hardStallReported = false

    init(urlString: String, live: Bool) {
        self.key = AdaptiveBufferPolicyV2.key(urlString: urlString, live: live)
        self.live = live
    }

    func start(
        playhead: @escaping @MainActor () -> Double?,
        intendedPlaying: @escaping @MainActor () -> Bool,
        onStep: @escaping @MainActor (Double) -> Void,
        onStall: @escaping @MainActor (Int, Int) -> Void = { _, _ in },
        onHardStall: @escaping @MainActor (Double) -> Void = { _ in }
    ) {
        task?.cancel()
        task = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard let self, !Task.isCancelled else { return }
                guard let head = playhead() else { continue }
                let now = Date()
                // Hard stall: frozen past the recovery
                // threshold, once per frozen episode.
                if let frozen = self.detector.frozenDuration(now: now) {
                    if frozen >= RecoveryPolicyV2.hardStallSeconds(live: self.live),
                       !self.hardStallReported {
                        self.hardStallReported = true
                        onHardStall(frozen)
                    }
                } else {
                    self.hardStallReported = false
                }
                guard self.detector.sample(
                    playhead: head,
                    intendedPlaying: intendedPlaying(), now: now)
                else { continue }
                onStall(self.detector.stalls, self.detector.minorStallCount)
                if let seconds = AdaptiveBufferCenterV2.shared.noteStall(
                    key: self.key, live: self.live,
                    secondsSinceLastStep: self.lastStepAt.map {
                        now.timeIntervalSince($0)
                    }) {
                    self.lastStepAt = now
                    onStep(seconds)
                }
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        AdaptiveBufferCenterV2.shared.noteSessionEnd(
            key: key,
            sessionSeconds: Date().timeIntervalSince(startedAt),
            stalls: detector.stalls)
    }
}

/// Settings -> Playback, both platforms: Auto by
/// default, fixed choices inside the same 25-45 range,
/// the tradeoff in plain words, and what auto has
/// learned. Every row is a picker or a button, so the
/// TV screen keeps a focus stop in every state.
struct BufferSettingsSectionV2: View {
    @AppStorage(AppSettingsKey.bufferMode) private var bufferMode: String = "auto"
    @State private var learned = AdaptiveBufferCenterV2.shared.learnedSummary

    var body: some View {
        Section("Buffering") {
            Picker("Buffer ahead", selection: $bufferMode) {
                Text("Auto (25-45 seconds)").tag("auto")
                Text("25 seconds").tag("25")
                Text("31 seconds").tag("31")
                Text("38 seconds").tag("38")
                Text("45 seconds").tag("45")
            }
            Text("Auto starts live at 25 seconds and films at 35. If the picture really freezes mid-stream, that host's buffer grows a step at a time, up to 45 seconds, and a long clean session lowers it again. A channel that only publishes a short live window gets what the window can hold, and the playback record says so. A bigger buffer means a slower start and channel change, and live runs that much further behind - 45 is the cap, so it never drifts minutes behind. The native player takes a bigger buffer mid-stream; VLC caches less on purpose (up to 15 seconds live, so channel changes stay quick) and takes a new size from the next opening.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Text(learned)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Button("Forget what auto learned") {
                AdaptiveBufferCenterV2.shared.forgetLearned()
                learned = AdaptiveBufferCenterV2.shared.learnedSummary
            }
        }
        .onAppear {
            // A fixed tag from the 20-40 era has no picker
            // row anymore; show its migrated step.
            let migrated = ["20": "25", "26": "31", "33": "38", "40": "45"]
            if let new = migrated[bufferMode] { bufferMode = new }
        }
    }
}

/// The live playlist window, and the buffer it can honestly
/// hold (Eric, Dec 10, 2026 23:48 EST, US ABC New York on
/// the Apple TV: 6 segments, same sequence re-served).
/// Six 6-second segments is a 36-second window, so a 45s
/// adaptive target asks AVPlayer for more future than the
/// panel publishes - it can never be satisfied, and the
/// player sits permanently short of its own goal. The
/// target clamps to the window minus one segment (the
/// segment being written at the edge is not buffer), never
/// below one segment. Pure, from the EXTINF lines.
nonisolated enum LiveWindowV2 {
    static func durations(playlist: String) -> [Double] {
        playlist.components(separatedBy: .newlines).compactMap { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("#EXTINF:") else { return nil }
            let rest = trimmed.dropFirst("#EXTINF:".count)
            return Double(rest.split(separator: ",").first ?? "")
        }
    }
    static func clamped(target: Double, durations: [Double]) -> Double {
        guard durations.count > 1 else { return target }
        let window = durations.reduce(0, +)
        let segment = window / Double(durations.count)
        return min(target, max(segment, window - segment))
    }
    static func note(durations: [Double]) -> String {
        guard !durations.isEmpty else { return "window unknown" }
        let window = durations.reduce(0, +)
        let segment = window / Double(durations.count)
        return String(format: "window %.0fs, segments about %.1fs", window, segment)
    }
    /// The segment the player needs next: the one after the
    /// last it asked for, in the playlist as last served.
    /// Nil when it has asked for nothing yet (guessing the
    /// start point is how prefetch used to grab the newest
    /// segment while the player needed one three back), or
    /// when the next one is not published yet.
    static func nextNeeded(after last: String?, in segments: [String]) -> String? {
        guard let last, let index = segments.firstIndex(of: last),
              index + 1 < segments.count else { return nil }
        return segments[index + 1]
    }
}

/// Mid-stream recovery (Eric, Dec 11, 2026 01:28 EST:
/// "get the stream to play more reliably"). Before this,
/// a stream that WAS playing and froze -- panel dropped
/// the connection, edge token expired, VLC saying
/// "playing" over a still picture -- stayed frozen: the
/// stall detector only taught the buffer, and only a
/// hard player ERROR cycled origins. Now the playhead is
/// the truth: frozen 12s live / 15s film while intended
/// to play (long enough that a slow A8 in Debug, or a
/// stream about to heal itself, is not false-triggered;
/// the 25-45s buffer is already exhausted by then)
/// starts one bounded incident:
///
///   rung 1  fresh proxy session, same origin -- old
///           session ended first (1-2 connection panels),
///           1s settle, original URL re-resolved so a
///           dead pinned edge or expired token is left
///           behind; films carry the playhead minus 3s
///   rung 2  the existing failure path: next origin
///           (never back to the one that just died), then
///           the bounded fresh-retry / other-engine
///           fallback, then the honest error
///
/// An incident resets after 3 minutes without a hard
/// stall, so a stream that healed earns a fresh ladder
/// later instead of being one strike from error forever.
/// Start-up watchdogs stay separate and earlier: they
/// own "never started", this owns "was playing, died"
/// (the detector requires real advancement first).
nonisolated enum RecoveryPolicyV2 {
    static func hardStallSeconds(live: Bool) -> Double { live ? 12 : 15 }
    static let settleSeconds: Double = 1
    static let incidentResetSeconds: Double = 180
    static let filmRewindSeconds: Double = 3
    enum Step: Equatable { case freshSessionSameOrigin, failOrigin }
    /// One deferral when the pipe is demonstrably still
    /// delivering (Dec 11, 2026 01:46 EST, Release on the
    /// A8 - the 12s threshold was never a Debug allowance,
    /// and re-examined for Release it stays: it is longer
    /// than any segment and shorter than a viewer's
    /// patience. What was wrong is what it ignored). A
    /// frozen playhead with bytes arriving seconds ago is a
    /// slow segment, not a dead session, and reconnecting
    /// throws that segment away and downloads it again -
    /// recovery causing the freeze it treats. So: bytes
    /// inside 3s earns exactly one 10s wait, then the
    /// playhead decides again. A silent pipe reconnects at
    /// once, as before.
    static let deliveringWithinSeconds: Double = 3
    static let deferSeconds: Double = 10
    static func shouldDefer(secondsSinceUpstreamByte: Double?,
                            alreadyDeferred: Bool) -> Bool {
        guard !alreadyDeferred, let secondsSinceUpstreamByte else { return false }
        return secondsSinceUpstreamByte < deliveringWithinSeconds
    }
}

nonisolated struct RecoveryIncidentV2: Equatable, Sendable {
    private(set) var hardStalls = 0
    private var lastHardStallAt: Date?

    mutating func next(now: Date) -> RecoveryPolicyV2.Step {
        if let last = lastHardStallAt,
           now.timeIntervalSince(last) >= RecoveryPolicyV2.incidentResetSeconds {
            hardStalls = 0
        }
        lastHardStallAt = now
        hardStalls += 1
        return hardStalls == 1 ? .freshSessionSameOrigin : .failOrigin
    }

    static func filmResumePosition(playhead: Double) -> Double {
        max(0, playhead - RecoveryPolicyV2.filmRewindSeconds)
    }
}

/// Settings -> Playback quality (Dec 11, 2026). Device-
/// local; Auto caps weak hardware at 1080p H.264-first.
struct QualitySettingsSectionV2: View {
    @AppStorage(AppSettingsKey.qualityMode) private var qualityMode: String = "auto"
    var body: some View {
        Section {
            Picker("Stream quality", selection: $qualityMode) {
                Text("Auto").tag("auto")
                Text("Best").tag("best")
                Text("Balanced (up to 1080p)").tag("balanced")
                Text("Data saver (up to 720p)").tag("saver")
            }
            Text("When a channel offers several qualities, Auto gives this device what it can actually decode: on an older Apple TV that means up to 1080p and H.264 first, never 4K HEVC it has no hardware for. Best always takes the biggest stream offered. This device only - it never syncs to your other one. A channel with one quality is unchanged.")
                .font(.subheadline).foregroundStyle(.secondary)
        } header: { Text("Quality") }
    }
}
