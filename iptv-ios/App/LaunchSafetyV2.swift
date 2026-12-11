// LaunchSafetyV2.swift
//
// Opens first, fast second, features third (Dec 10,
// 2026, Eric: "the iOS version won't even open anymore"
// and then "its just a bouncing icon that doesn't do
// anything").
//
// What blocked the first frame, by audit of both entry
// points: iptv_iosApp and TVApp created the SwiftData
// container in a stored-property initializer - on the
// main thread, inside App init, before SwiftUI could
// present anything - and fatalError'd if it threw.
// That one call is also the migration: the series
// schema (21:13 EST that night: eleven defaulted
// columns on FilmV2, a showKey index, a kind +
// isCatalogCard + title + key index, ShowV2) and the
// per-profile history columns (21:23) are inferred
// lightweight migration, paid whole, synchronously,
// on the first launch that meets them - over a
// 1.17M-row film table, in a Debug build. A device
// that had not launched since those commits sat in
// App init building indexes until the launch watchdog
// killed it, and the next launch owed the same
// migration again: a bouncing icon, forever, with no
// frame ever presented and nothing on screen to say
// why. The TV had already paid it earlier in the
// evening (its log shows grouping running), which is
// why the TV was merely slow and the iPhone was dead.
//
// Everything else at entry was already behind first
// paint and is not the bouncing icon: setup copy,
// Default profile, history migration, seed, grouping
// start (deferred 20s/25s, UserDefaults status only)
// and the preload all run in the gate's .task after a
// spinner is up; sync starts in ContentView; dedupe,
// enrichment, interrupted loads and stale guides run
// post-entry. They still matter for the crash AFTER
// the frame - dedupe and enrichment each registered
// the whole catalog in one never-reset ModelContext,
// every launch, unconditionally - so this file also
// carries the marker and safe mode that keep a bad
// launch from looping, and those passes are deferred
// and context-bounded where they live.
//
// The contract here:
//   - The marker is written in App init, before any
//     store exists, and flushed. A launch that dies
//     before its first frame is therefore visible to
//     the next one.
//   - The first frame needs no store: a plain loading
//     surface, up in well under a second.
//   - The container opens in a detached task, off the
//     main actor. ModelContainer is Sendable and
//     SwiftData has no main-actor requirement for
//     creation; contexts are still created by whoever
//     uses them, inside their own actor, exactly as
//     before. A long open says so, with elapsed time,
//     instead of impersonating a hang.
//   - An open that throws shows a recovery screen,
//     never a crash. There is ONE store ("iptv-v2"):
//     profiles, sources, favorites, history and the
//     downloaded catalog live in the same file, so
//     there is no honest "clear the catalog, keep the
//     rest" button to offer when the file will not
//     open. The safe real option is moving the file
//     aside whole - nothing deleted, the backup stays
//     on the device - and starting fresh, said plainly.
//   - A launch that died early, or died with bulk work
//     in flight, makes the next launch safe mode:
//     background passes paused, a plain banner with
//     Resume, Settings and the grouping switch
//     reachable. Never a silent loop.
//
// Not compiled here (no Xcode); inspection only.

import Combine
import Foundation
import SwiftData
import SwiftUI
#if os(iOS)
import UIKit
#endif

// MARK: - The marker (pure decisions, tested)

/// What the previous launch left behind.
nonisolated struct LaunchAssessmentV2: Equatable, Sendable {
    /// The last launch wrote its marker and never
    /// cleared it: it died before the library had been
    /// open and on screen for a sane stretch - the
    /// bouncing icon, a watchdog kill, a crash in the
    /// first seconds.
    var diedEarly = false
    /// The last launch died (or was force-quit) with a
    /// whole-catalog pass in flight. A clean background
    /// clears this, so the system reaping a backgrounded
    /// app never counts.
    var bulkUnclean = false
    /// The build stamp the dead launch was running, when
    /// it left one - diagnostics, so "which build
    /// crashed" stops being a guess.
    var previousStamp: String?
    /// Which bulk job was in flight when the last launch
    /// ended (Dec 10, 2026, Eric, a minute after Resume
    /// on the Apple TV: "welp we crashed again" - and the
    /// marker could only say SOME bulk work was running,
    /// which is not a diagnosis). The marker names the
    /// job now: dedupe, enrichment or loads. Series
    /// grouping keeps its own unclean-stop marker and its
    /// own twice-stopped pause, and its pages are small
    /// and checkpointed, so it is not in this marker.
    var interruptedJob: String?

    var safeMode: Bool { diedEarly || bulkUnclean }

    var bannerText: String {
        if diedEarly {
            return "Last launch didn't finish opening, so background work is paused. The app itself is fully usable."
        }
        if let interruptedJob {
            return "Last launch stopped during \(BulkJobV2.displayName(interruptedJob)), so background work is paused. The app itself is fully usable."
        }
        return "Last launch didn't finish its background work, so that work is paused. The app itself is fully usable."
    }
}

/// The bulk jobs the launch marker can name, and what
/// Eric is told they are called. One list, so the
/// banner, Settings and the hold logic cannot drift.
nonisolated enum BulkJobV2 {
    static let dedupe = "dedupe"
    static let enrichment = "enrichment"
    static let loads = "loads"
    static let known = [dedupe, enrichment, loads]

    static func displayName(_ job: String) -> String {
        switch job {
        case dedupe: return "duplicate cleanup"
        case enrichment: return "TMDB enrichment"
        case loads: return "playlist and guide loads"
        default: return job
        }
    }
}

/// How many times a job has been left mid-flight by a
/// launch that ended - a crash, jetsam, or a force-quit,
/// and the wording never accuses, because the marker
/// cannot tell those apart. Two stops on the SAME build
/// holds the job by default (Dec 10, 2026: Resume walked
/// Eric straight back into the wall safe mode had just
/// saved him from; a Resume button that loops is not a
/// safety feature). The build stamp is part of the rule:
/// a death on an older build does not count against a
/// newer one, because the newer build may BE the fix -
/// tonight it is - and a job held forever by a bug that
/// no longer exists helps nobody. Safe mode still shows
/// once after any unclean end, naming the job; only the
/// automatic hold needs two stops on this build.
/// Completing the job clears its count.
nonisolated enum BulkJobDeathsV2 {
    static let holdThreshold = 2

    private static func countKey(_ job: String) -> String {
        "bulkJob.v1.\(job).stops"
    }
    private static func stampKey(_ job: String) -> String {
        "bulkJob.v1.\(job).stopsStamp"
    }

    /// Record that `job` was in flight when a launch on
    /// `diedStamp` ended. Returns the count that applies
    /// to the current build: zero when the death was on
    /// another build (and any older count is cleared).
    @discardableResult
    static func recordStop(
        job: String, diedStamp: String?, currentStamp: String,
        defaults: UserDefaults = .standard
    ) -> Int {
        guard diedStamp == currentStamp else {
            clear(job: job, defaults: defaults)
            return 0
        }
        let count = defaults.string(forKey: stampKey(job)) == currentStamp
            ? defaults.integer(forKey: countKey(job)) + 1 : 1
        defaults.set(count, forKey: countKey(job))
        defaults.set(currentStamp, forKey: stampKey(job))
        return count
    }

    static func count(
        job: String, currentStamp: String = RebuildInfo.buildStamp,
        defaults: UserDefaults = .standard
    ) -> Int {
        defaults.string(forKey: stampKey(job)) == currentStamp
            ? defaults.integer(forKey: countKey(job)) : 0
    }

    static func clear(job: String, defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: countKey(job))
        defaults.removeObject(forKey: stampKey(job))
    }
}

/// A job held by the twice-stopped rule, readable from
/// the service actors. Resume does NOT lift a hold - it
/// resumes the other work - and retrying the suspect is
/// its own explicit action in Settings -> Data, which
/// overrides the hold for this session only: if the job
/// finishes, its count clears; if the app stops during
/// it again on this build, it is held again next launch.
/// That also covers Eric force-quitting twice during a
/// drill: one deliberate Retry, not a permanent ban.
nonisolated enum BulkJobHoldV2 {
    private static let lock = NSLock()
    private static var overridden: Set<String> = []

    static func isHeld(
        _ job: String, defaults: UserDefaults = .standard
    ) -> Bool {
        lock.lock()
        let isOverridden = overridden.contains(job)
        lock.unlock()
        return !isOverridden
            && BulkJobDeathsV2.count(job: job, defaults: defaults)
                >= BulkJobDeathsV2.holdThreshold
    }

    static var heldJobs: [String] {
        BulkJobV2.known.filter { isHeld($0) }
    }

    static func retryThisSession(_ job: String) {
        lock.lock()
        overridden.insert(job)
        lock.unlock()
    }
}

/// Keep the TV alive tonight (Dec 10, 2026, 22:28 EST,
/// Eric's AppleTV5,3 - A8, 1.97 GB - crashed about a
/// minute after Resume). Dedupe held an identity per
/// film plus a group key per film plus group
/// dictionaries; enrichment held the catalog twice plus
/// lifetime claim sets. On 1.17M rows either pass is
/// hundreds of megabytes before the screen, the store
/// caches and Debug overhead - the TV log that evening
/// was already 1.38 GB of 2 GB. Until a pass runs in
/// bounded memory, a device with under 3 GB of physical
/// memory does not run it at all: no completion stamp
/// for work that did not run, and Settings -> Data says
/// so plainly. Physical memory, not platform, so a 4 GB
/// Apple TV 4K is not punished for the A8's limits and a
/// small iPhone gets the same protection. Each pass
/// drops this guard in the commit that bounds it; the
/// page-size scaling stays.
nonisolated enum BulkMemoryGuardV2 {
    static let lowMemoryBytes: UInt64 = 3_000_000_000

    static func isLowMemory(
        physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory
    ) -> Bool {
        physicalMemory < lowMemoryBytes
    }

    /// Jobs still holding whole-catalog arrays. A pass
    /// leaves this list in the commit that bounds it.
    static let deferredJobs: [String] = []

    static func defers(_ job: String) -> Bool {
        isLowMemory() && deferredJobs.contains(job)
    }

    /// Light rows per scan page, by memory rather than
    /// platform alone.
    static func scanPageSize(
        physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory
    ) -> Int {
        isLowMemory(physicalMemory: physicalMemory) ? 10_000 : 50_000
    }
}

/// The marker itself: UserDefaults, because it must be
/// writable before any store exists and readable when
/// the store will not open at all.
nonisolated enum LaunchMarkerV2 {
    static let markerKey = "launchSafety.v1.marker"
    static let bulkKey = "launchSafety.v1.bulkInFlight"
    static let bulkJobKey = "launchSafety.v1.bulkJob"
    static let bulkStampKey = "launchSafety.v1.bulkStamp"

    /// Read what the last launch left, then write this
    /// launch's marker and flush it - the very first
    /// thing App init does, before a store, a view or a
    /// proxy exists. The bulk flag is consumed here:
    /// it describes the last launch, and this launch
    /// sets it again only by starting bulk work.
    static func beginLaunch(
        defaults: UserDefaults = .standard,
        stamp: String = RebuildInfo.buildStamp
    ) -> LaunchAssessmentV2 {
        let previous = defaults.string(forKey: markerKey)
        let interruptedJob = defaults.bool(forKey: bulkKey)
            ? defaults.string(forKey: bulkJobKey) : nil
        if let interruptedJob {
            BulkJobDeathsV2.recordStop(
                job: interruptedJob,
                diedStamp: defaults.string(forKey: bulkStampKey),
                currentStamp: stamp, defaults: defaults)
        }
        let assessment = LaunchAssessmentV2(
            diedEarly: previous != nil,
            bulkUnclean: defaults.bool(forKey: bulkKey),
            previousStamp: previous,
            interruptedJob: interruptedJob)
        defaults.set(stamp, forKey: markerKey)
        defaults.removeObject(forKey: bulkKey)
        defaults.removeObject(forKey: bulkJobKey)
        defaults.removeObject(forKey: bulkStampKey)
        defaults.synchronize()
        return assessment
    }

    /// The library opened and the app has been on screen
    /// a sane stretch (or backgrounded cleanly): this
    /// launch is not a dead one, whatever happens later.
    static func noteSurvived(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: markerKey)
        defaults.synchronize()
    }

    /// A bulk job starts: the marker names it and the
    /// build it is running on, so a death is attributed,
    /// not guessed at. The most recent starter wins the
    /// marker - dedupe and enrichment hold the bulk gate,
    /// and loads are the one flow that can overlap them,
    /// so the newest suspect is the honest single name.
    static func noteBulkStarted(
        job: String, defaults: UserDefaults = .standard,
        stamp: String = RebuildInfo.buildStamp
    ) {
        defaults.set(true, forKey: bulkKey)
        defaults.set(job, forKey: bulkJobKey)
        defaults.set(stamp, forKey: bulkStampKey)
        defaults.synchronize()
    }

    /// Only the job that owns the marker clears it: a
    /// load finishing beside a dedupe pass must not erase
    /// the evidence of what is still running.
    static func noteBulkFinished(
        job: String, defaults: UserDefaults = .standard
    ) {
        guard defaults.string(forKey: bulkJobKey) == job else { return }
        defaults.removeObject(forKey: bulkKey)
        defaults.removeObject(forKey: bulkJobKey)
        defaults.removeObject(forKey: bulkStampKey)
        defaults.synchronize()
    }

    /// A clean background clears both: the app opened,
    /// and the system killing it later is housekeeping,
    /// not a crash to punish the next launch for.
    static func noteCleanBackground(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: markerKey)
        defaults.removeObject(forKey: bulkKey)
        defaults.removeObject(forKey: bulkJobKey)
        defaults.removeObject(forKey: bulkStampKey)
        defaults.synchronize()
    }
}

/// Whether whole-catalog passes may run right now,
/// readable from the service actors without hopping to
/// the main actor. One lock, one Bool; the centre below
/// is the only writer.
nonisolated enum BulkWorkPauseV2 {
    private static let lock = NSLock()
    private static var safeModePaused = false
    private static var playbackSessions = 0

    /// Safe mode OR playback on small hardware. The
    /// playback half (Dec 11, 2026 01:46 EST, ABC freezing
    /// in Release on the A8): this pause was written only by
    /// safe mode and no background file checked playback at
    /// all, so dedupe, grouping, enrichment, guide loads
    /// and artwork could all compete with a 7 Mbps stream
    /// for two A8 cores, one SQLite file and the same VPN
    /// pipe. The witness is the local proxy's live session
    /// count - one door every live and film engine on both
    /// platforms already goes through, ended on stop and on
    /// terminal failure, so no player model can forget to
    /// say it is playing. Small memory only: a phone has
    /// cores to spare and starving its background work for
    /// every channel surf would be its own bug.
    ///
    /// The rule, whole: automatic work stands down -
    /// interrupted and stale loads and guides wait between
    /// items and resume by themselves when playback ends,
    /// grouping waits between pages holding no lock, dedupe
    /// and enrichment stop unstamped at their next page
    /// (waiting would hold their catalog arrays in a 2 GB
    /// box for a whole film; the next launch sequence owes
    /// them again), TMDB rails serve what they hold, artwork
    /// prefetch stops. A load Eric pressed himself is never
    /// refused - it runs, duty-cycled between chunks while
    /// something is playing, because he asked for it and
    /// the load bar and Cancel are his.
    static var isPaused: Bool {
        lock.lock()
        defer { lock.unlock() }
        return safeModePaused || playbackPausedLocked
    }

    static var isSafeModePaused: Bool {
        lock.lock()
        defer { lock.unlock() }
        return safeModePaused
    }

    static var isPlaybackPaused: Bool {
        lock.lock()
        defer { lock.unlock() }
        return playbackPausedLocked
    }

    private static var playbackPausedLocked: Bool {
        playbackSessions > 0 && BulkMemoryGuardV2.isLowMemory()
    }

    /// Pure, so the tests pin the rule without a device.
    static func playbackPauses(sessions: Int, lowMemory: Bool) -> Bool {
        sessions > 0 && lowMemory
    }

    static func setPaused(_ value: Bool) {
        lock.lock()
        safeModePaused = value
        lock.unlock()
    }

    /// The proxy, on every session create and end.
    static func notePlaybackSessions(_ count: Int) {
        lock.lock()
        playbackSessions = max(0, count)
        lock.unlock()
    }

    /// Automatic work waiting its turn: two-second polls,
    /// no lock or catalog held by the callers that use it,
    /// cancellation honored. Safe mode is the caller's own
    /// guard - this only ever waits out playback.
    static func waitOutPlayback() async {
        while isPlaybackPaused, !Task.isCancelled {
            try? await Task.sleep(for: .seconds(2))
        }
    }
}

/// The notice's words and visibility, pure so the tests
/// can pin them: calm, plain, and honest about where
/// held work lives after "Not now".
nonisolated enum SafeModeNoticeV2 {
    static func isVisible(isSafeMode: Bool, dismissed: Bool) -> Bool {
        isSafeMode && !dismissed
    }

    static let title = "Background work is paused"

    static func explanation(
        assessment: LaunchAssessmentV2, heldJobs: [String]
    ) -> String {
        var text = assessment.bannerText
        for job in heldJobs {
            text += " \(capitalized(BulkJobV2.displayName(job))) stopped twice on this build, so it stays on hold even if you resume the rest - you can retry it on its own in Settings, Data."
        }
        return text
    }

    static let heldLine =
        "Paused: series grouping, duplicate cleanup, TMDB enrichment, and automatic playlist and guide loads. Browsing, searching and playing are unaffected."

    static let notNowLine =
        "Not now keeps everything paused and gets out of the way. The same Resume button is in Settings, Data whenever you want it."

    private static func capitalized(_ text: String) -> String {
        text.prefix(1).uppercased() + text.dropFirst()
    }
}

// MARK: - The centre (safe mode, deferred work, Resume)

@MainActor
final class LaunchSafetyCenterV2: ObservableObject {
    static let shared = LaunchSafetyCenterV2()

    @Published private(set) var assessment = LaunchAssessmentV2()
    @Published private(set) var isSafeMode = false
    /// "Not now" was picked: the notice goes away for
    /// this launch, the work stays exactly as held, and
    /// Settings -> Data keeps the Resume button. Dismissal
    /// is presentation, never a safety decision.
    @Published private(set) var noticeDismissed = false
    /// Launch stretches waiting for Resume, so Settings
    /// can say work is held rather than merely paused.
    @Published private(set) var heldWorkCount = 0

    var showsNotice: Bool {
        SafeModeNoticeV2.isVisible(
            isSafeMode: isSafeMode, dismissed: noticeDismissed)
    }

    func dismissNoticeForNow() {
        noticeDismissed = true
    }

    /// The diagnostics both notices and Settings share:
    /// build, what stopped, what is held, memory. Reads
    /// defaults only, never the catalog.
    var diagnosticsText: String {
        var lines = [RebuildInfo.versionLabel]
        if let previous = assessment.previousStamp {
            lines.append("Previous launch died early on build \(previous)")
        }
        if let job = assessment.interruptedJob {
            lines.append("In flight when the last launch ended: \(BulkJobV2.displayName(job)) (\(job)).")
        } else if assessment.bulkUnclean {
            lines.append("A background pass was in flight when the last launch ended (older build, job not recorded).")
        }
        for job in BulkJobV2.known {
            let stops = BulkJobDeathsV2.count(job: job)
            if stops > 0 {
                lines.append("\(BulkJobV2.displayName(job)): stopped \(stops) time\(stops == 1 ? "" : "s") on this build\(BulkJobHoldV2.isHeld(job) ? " - on hold" : "").")
            }
        }
        if let memory = AppMemoryV2.line() {
            lines.append(memory)
        }
        return lines.joined(separator: "\n")
    }
    private var began = false
    private var libraryReady = false
    /// Work the launch sequences handed over instead of
    /// running, in the order they handed it. Resume
    /// runs it all, once.
    private var pendingResume: [() -> Void] = []

    /// How long the library must be open and on screen
    /// before this launch counts as survived. Long
    /// enough to cover the gate, the preload and the
    /// first tab paints; the bulk marker covers the
    /// passes that start later.
    nonisolated static let surviveSeconds: Double = 20

    /// App init, both platforms, before anything else.
    func beginIfNeeded() {
        guard !began else { return }
        began = true
        assessment = LaunchMarkerV2.beginLaunch()
        isSafeMode = assessment.safeMode
        BulkWorkPauseV2.setPaused(isSafeMode)
    }

    /// The container is open and the real UI is taking
    /// the screen. The marker clears a sane stretch
    /// later - not at first frame, or a migration that
    /// hangs for a minute and then dies would look like
    /// a clean launch.
    func noteLibraryReady() {
        guard !libraryReady else { return }
        libraryReady = true
        Task {
            try? await Task.sleep(
                for: .seconds(Self.surviveSeconds))
            LaunchMarkerV2.noteSurvived()
        }
    }

    func noteCleanBackground() {
        // Only a launch that actually opened earns the
        // clean bill; backgrounding the loading screen
        // mid-migration must not erase the evidence.
        guard libraryReady else { return }
        LaunchMarkerV2.noteCleanBackground()
    }

    /// Run launch background work now, or hold it for
    /// Resume in safe mode. The launch sequences hand
    /// their suspect stretches through here whole, so
    /// safe mode skips exactly what a normal launch
    /// runs - no second, drifting list.
    func runOrDefer(_ work: @escaping () -> Void) {
        if isSafeMode {
            pendingResume.append(work)
            heldWorkCount = pendingResume.count
        } else {
            work()
        }
    }

    /// Eric's Resume: unpause first (the passes check
    /// the pause themselves), then run everything the
    /// launch held back, in order. A twice-stopped job
    /// stays held through this - each job checks its own
    /// hold - so Resume is the other work, never a loop
    /// back into the suspect.
    func resumeBackgroundWork() {
        isSafeMode = false
        BulkWorkPauseV2.setPaused(false)
        let pending = pendingResume
        pendingResume = []
        heldWorkCount = 0
        for work in pending { work() }
    }
}

// MARK: - Opening the library (off main, recoverable)

/// One open attempt's state. Recovery is a state, not
/// an exception path: the screen below renders it.
enum LibraryOpenStateV2 {
    case opening(startedAt: Date)
    case ready(ModelContainer)
    case failed(message: String)
}

/// Moving the store aside, whole. Pure path logic so
/// the tests can pin what moves: the store file and
/// its SQLite sidecars, never anything else.
nonisolated enum StoreRecoveryV2 {
    static func sidecarURLs(for storeURL: URL) -> [URL] {
        [storeURL,
         URL(fileURLWithPath: storeURL.path + "-wal"),
         URL(fileURLWithPath: storeURL.path + "-shm")]
    }

    /// Rename the store (and sidecars) to a timestamped
    /// backup beside itself. Nothing is deleted; a
    /// missing sidecar is fine. Returns the backup's
    /// name, or throws the first real file error.
    static func moveStoreAside(
        storeURL: URL, now: Date = Date(),
        fileManager: FileManager = .default
    ) throws -> String {
        let stamp = Int(now.timeIntervalSince1970)
        let backupName = storeURL.lastPathComponent
            + ".backup-\(stamp)"
        for url in sidecarURLs(for: storeURL)
        where fileManager.fileExists(atPath: url.path) {
            let suffix = String(url.path.dropFirst(storeURL.path.count))
            let destination = storeURL.deletingLastPathComponent()
                .appendingPathComponent(backupName + suffix)
            try fileManager.moveItem(at: url, to: destination)
        }
        return backupName
    }
}

/// The first frame, and everything until the library is
/// open. Needs no store, no profile, no sync: the app
/// entry hands it a builder for the real UI and it
/// calls that only with an open container in hand.
struct LaunchLibraryGateV2<Content: View>: View {
    @ViewBuilder var content: (ModelContainer) -> Content

    @ObservedObject private var safety = LaunchSafetyCenterV2.shared
    @Environment(\.scenePhase) private var scenePhase
    @State private var state: LibraryOpenStateV2 = .opening(startedAt: Date())
    @State private var elapsedSeconds = 0
    @State private var confirmingMoveAside = false
    @State private var recoveryNote: String?

    var body: some View {
        Group {
            switch state {
            case .ready(let container):
                readyContent(container)
            case .opening:
                openingScreen
            case .failed(let message):
                recoveryScreen(message: message)
            }
        }
        .task { await openLibrary() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background {
                safety.noteCleanBackground()
            }
        }
    }

    /// The real UI, and how safe mode meets it per
    /// platform (Dec 10, 2026, 22:27 EST, Eric on the
    /// actual Apple TV: "your safe load showed up, but it
    /// was quite ugly and hard to get to the buttons").
    /// Root cause, from the code: the banner was a
    /// safeAreaInset ABOVE the tvOS TabView - outside the
    /// tab bar's focus world entirely, with no focus
    /// section, no default focus and iPhone-sized type.
    /// On tvOS the system tab bar is the top of the focus
    /// order; up from content lands on the tabs and the
    /// focus engine has no promised path past them to a
    /// sibling inset, so the buttons were visible and
    /// effectively unreachable. Fighting that with focus
    /// sections around a TabView is unprovable without a
    /// device, so TV does the thing that cannot miss: a
    /// calm full screen before the tabs exist, whose only
    /// focusable things are its three buttons, focus
    /// starting on Resume - the same shape as Who is
    /// watching, which Eric already uses. Resume there
    /// unpauses before the root mounts, so the launch
    /// sequence simply runs normally; Not now mounts the
    /// root still paused, its stretches held for the
    /// Settings -> Data Resume. iPhone keeps a card above
    /// the UI, because touch has no focus engine to lose.
    @ViewBuilder
    private func readyContent(_ container: ModelContainer) -> some View {
        #if os(tvOS)
        if safety.showsNotice {
            SafeModeTVScreenV2()
        } else {
            content(container)
        }
        #else
        content(container)
            .safeAreaInset(edge: .top, spacing: 0) {
                if safety.showsNotice {
                    SafeModeBannerV2()
                }
            }
        #endif
    }

    /// Open off the main actor. Detached, deliberately:
    /// under this project's default MainActor isolation
    /// a plain Task here would inherit the main actor
    /// and the migration would block the very screen
    /// that exists to explain it. ModelContainer is
    /// Sendable; no context is created in the detached
    /// task, so nothing thread-bound crosses back.
    private func openLibrary() async {
        if case .ready = state { return }
        state = .opening(startedAt: Date())
        elapsedSeconds = 0
        let ticker = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                elapsedSeconds += 1
            }
        }
        defer { ticker.cancel() }
        do {
            let container = try await Task.detached(priority: .userInitiated) {
                try RebuildSchema.makeContainer()
            }.value
            state = .ready(container)
            safety.noteLibraryReady()
        } catch {
            state = .failed(message: String(describing: error))
        }
    }

    private var openingScreen: some View {
        VStack(spacing: 14) {
            ProgressView()
            Text(elapsedSeconds < 3
                ? "Opening library…"
                : "Updating library…")
                .font(.headline)
            if elapsedSeconds >= 3 {
                Text("The first launch after an update can take a while with a large library. This happens once, and the app is not stuck - it has been working for \(elapsedSeconds) seconds.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            if safety.assessment.diedEarly {
                Text("The last launch didn't finish opening. Background work will stay paused this time.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            Text(RebuildInfo.versionLabel)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func recoveryScreen(message: String) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("The library couldn't be opened")
                    .font(.title2.bold())
                Text("Your data has not been changed. Trying again is safe, and is the right first step - a store another process still held, or a migration that was interrupted, often opens on the second attempt.")
                if let recoveryNote {
                    Text(recoveryNote).foregroundStyle(.secondary)
                }
                Button("Try again") {
                    Task { await openLibrary() }
                }
                .buttonStyle(.borderedProminent)
                Divider()
                Text("If it keeps failing").font(.headline)
                Text("Profiles, sources, favorites, history and the downloaded catalog all live in one library file, so there is no honest way to clear only the catalog from here. What this can do is move the whole file aside - nothing is deleted, the backup stays on this device - and start with an empty library. Sources and profiles that sync through iCloud can come back that way; the downloaded catalog would need to load again.")
                    .foregroundStyle(.secondary)
                Button("Move library aside and start fresh", role: .destructive) {
                    confirmingMoveAside = true
                }
                .buttonStyle(.bordered)
                Divider()
                Text("Diagnostics").font(.headline)
                CopyDiagnosticsButtonV2(text: diagnostics(message: message))
                Text(diagnostics(message: message))
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
            .padding(32)
            .frame(maxWidth: 720, alignment: .leading)
        }
        .confirmationDialog(
            "Move the library aside?",
            isPresented: $confirmingMoveAside,
            titleVisibility: .visible
        ) {
            Button("Move aside and start fresh", role: .destructive) {
                moveAsideAndReopen()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Nothing is deleted. The current library file is renamed as a backup on this device, and the app starts empty.")
        }
    }

    private func diagnostics(message: String) -> String {
        #if DEBUG
        let configuration = "Debug"
        #else
        let configuration = "Release"
        #endif
        var lines = [
            RebuildInfo.versionLabel,
            "Configuration: \(configuration)",
            "Store: \(RebuildSchema.storeURL.lastPathComponent)",
            "Error: \(message)",
        ]
        if let previous = safety.assessment.previousStamp {
            lines.append("Previous launch died early on build \(previous)")
        }
        if let memory = AppMemoryV2.line() {
            lines.append(memory)
        }
        return lines.joined(separator: "\n")
    }

    private func moveAsideAndReopen() {
        do {
            let backup = try StoreRecoveryV2.moveStoreAside(
                storeURL: RebuildSchema.storeURL)
            recoveryNote = "Moved the old library aside as \(backup)."
            Task { await openLibrary() }
        } catch {
            recoveryNote = "The library file couldn't be moved: \(error.localizedDescription)"
        }
    }
}

#if os(tvOS)
/// Safe mode on the TV: one calm screen, three buttons,
/// focus already on Resume (see readyContent for why a
/// banner above a TabView cannot be trusted with a
/// remote). House focus treatment, the profile gate's
/// own style: white ring, 1.08 scale, nothing subtle at
/// ten feet. Focus re-lands on a loop until the engine
/// takes it, exactly as the gate learned to do; Menu is
/// Not now, never out of the app; and whichever button
/// leaves this screen, Who is watching mounts next with
/// its own default focus, so focus is never nowhere.
struct SafeModeTVScreenV2: View {
    @ObservedObject private var safety = LaunchSafetyCenterV2.shared
    @State private var showingDiagnostics = false
    @FocusState private var focused: Action?
    @Namespace private var focusScope

    private enum Action: Hashable {
        case resume, notNow, diagnostics
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 28) {
                    HStack(spacing: 20) {
                        Image(systemName: "pause.circle")
                            .font(.system(size: 44, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Text(SafeModeNoticeV2.title)
                            .font(.system(size: 48, weight: .bold))
                            .foregroundStyle(.white)
                    }
                    Text(SafeModeNoticeV2.explanation(
                        assessment: safety.assessment,
                        heldJobs: BulkJobHoldV2.heldJobs))
                        .font(.system(size: 28))
                        .foregroundStyle(.white.opacity(0.85))
                    Text(SafeModeNoticeV2.heldLine)
                        .font(.system(size: 24))
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 18) {
                        actionButton(
                            .resume, icon: "play.fill",
                            title: "Resume background work",
                            detail: "Grouping, cleanup and automatic loads start again, at half speed.") {
                            safety.resumeBackgroundWork()
                        }
                        actionButton(
                            .notNow, icon: "tv",
                            title: "Not now - just watch",
                            detail: "Everything stays paused. Resume any time in Settings, Data.") {
                            safety.dismissNoticeForNow()
                        }
                        actionButton(
                            .diagnostics, icon: "wrench.and.screwdriver",
                            title: showingDiagnostics
                                ? "Hide diagnostics" : "Diagnostics",
                            detail: "Which job stopped, what is on hold, and memory.") {
                            showingDiagnostics.toggle()
                        }
                    }
                    .focusSection()
                    if showingDiagnostics {
                        CopyDiagnosticsButtonV2(text: safety.diagnosticsText)
                        Text(safety.diagnosticsText)
                            .font(.system(size: 22, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    Text("Menu also keeps everything paused and goes to Who is watching.")
                        .font(.system(size: 22))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: 1080, alignment: .leading)
                .padding(.horizontal, 90)
                .padding(.vertical, 70)
            }
        }
        .focusScope(focusScope)
        .task {
            // The profile gate's lesson: an assignment made
            // before the focus engine is ready is dropped
            // silently, so land it again until it sticks.
            for _ in 0..<6 {
                try? await Task.sleep(nanoseconds: 120_000_000)
                if Task.isCancelled { return }
                if focused != nil { break }
                focused = .resume
            }
        }
        .onExitCommand {
            safety.dismissNoticeForNow()
        }
    }

    private func actionButton(
        _ action: Action, icon: String, title: String,
        detail: String, run: @escaping () -> Void
    ) -> some View {
        Button(action: run) {
            HStack(spacing: 24) {
                Image(systemName: icon)
                    .font(.system(size: 32, weight: .semibold))
                    .frame(width: 48)
                VStack(alignment: .leading, spacing: 6) {
                    Text(title)
                        .font(.system(size: 31, weight: .semibold))
                        .foregroundStyle(.white)
                    Text(detail)
                        .font(.system(size: 23))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 32)
            .padding(.vertical, 22)
            .frame(width: 860, alignment: .leading)
        }
        .buttonStyle(TVProfileCardButtonStyle())
        .focused($focused, equals: action)
        .prefersDefaultFocus(action == .resume, in: focusScope)
    }
}
#else
/// Safe mode on the iPhone: a calm card above the real
/// UI, not an orange alarm slab - what stopped, what is
/// held, Resume first, Not now and Diagnostics beside
/// it, every target at least 44 points. Not now hides
/// the card for this launch only; the work stays held
/// and Settings -> Data keeps the same Resume button.
struct SafeModeBannerV2: View {
    @ObservedObject private var safety = LaunchSafetyCenterV2.shared
    @State private var showingDiagnostics = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "pause.circle")
                    .foregroundStyle(.secondary)
                Text(SafeModeNoticeV2.title)
                    .font(.headline)
            }
            Text(SafeModeNoticeV2.explanation(
                assessment: safety.assessment,
                heldJobs: BulkJobHoldV2.heldJobs))
                .font(.subheadline)
            Text(SafeModeNoticeV2.heldLine)
                .font(.caption)
                .foregroundStyle(.secondary)
            Button("Resume background work") {
                safety.resumeBackgroundWork()
            }
            .buttonStyle(.borderedProminent)
            .frame(maxWidth: .infinity, minHeight: 44)
            HStack(spacing: 12) {
                Button("Not now") {
                    safety.dismissNoticeForNow()
                }
                .buttonStyle(.bordered)
                .frame(minHeight: 44)
                Button(showingDiagnostics ? "Hide diagnostics" : "Diagnostics") {
                    showingDiagnostics.toggle()
                }
                .buttonStyle(.bordered)
                .frame(minHeight: 44)
                Spacer(minLength: 0)
            }
            if showingDiagnostics {
                CopyDiagnosticsButtonV2(text: safety.diagnosticsText)
                Text(safety.diagnosticsText)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 16)
                .fill(.regularMaterial))
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .strokeBorder(Color.primary.opacity(0.12)))
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .padding(.bottom, 4)
    }
}
#endif

// MARK: - Bulk jobs finish, and prove it

/// Completion bookkeeping for the whole-catalog passes
/// (Dec 10, 2026, Eric's Xcode screenshot: 202% CPU,
/// 1.84 GB, 47.4 MB/s disk, zero network, sustained -
/// on top of the TV's 1.38 GB of 2 GB). Audit found no
/// infinite loop in current head; what it found is
/// worse in a quieter way: dedupe and enrichment each
/// walked all 1.17M films EVERY launch and after every
/// load finish, unconditionally, holding whole-catalog
/// value arrays, beside a grouping backfill that in
/// the build Eric was likely running was still the
/// unpaced quadratic one. Finite passes, restarted
/// forever, are a hot app with no loop to point at.
///
/// So each pass now stamps what it ran against: film
/// count, every source's last load stamp, and (for
/// enrichment) the TMDB cache count - all user-scale
/// reads plus counts, no catalog walk to decide not to
/// walk the catalog. Unchanged inputs, no pass. A load
/// moves a stamp, so post-load passes still run exactly
/// when there is new work; an idle relaunch runs none.
nonisolated enum BulkJobBookkeepingV2 {
    static func fingerprint(
        container: ModelContainer, includeTmdbCache: Bool = false
    ) -> String {
        let context = ModelContext(container)
        let films = (try? context.fetchCount(
            FetchDescriptor<FilmV2>())) ?? -1
        let playlists = ((try? context.fetch(
            FetchDescriptor<PlaylistV2>())) ?? [])
            .map { "\($0.slug)@\($0.lastFetchedAt?.timeIntervalSince1970 ?? 0)" }
            .sorted().joined(separator: ",")
        let sources = ((try? context.fetch(
            FetchDescriptor<OnDemandSourceV2>())) ?? [])
            .map { "\($0.id)@\($0.lastFetchedAt?.timeIntervalSince1970 ?? 0)" }
            .sorted().joined(separator: ",")
        var value = "films=\(films)|\(playlists)|\(sources)"
        if includeTmdbCache {
            let cache = (try? context.fetchCount(
                FetchDescriptor<TmdbCacheEntryV2>())) ?? -1
            value += "|tmdb=\(cache)"
        }
        return value
    }

    static func shouldRun(
        job: String, fingerprint: String,
        defaults: UserDefaults = .standard
    ) -> Bool {
        defaults.string(forKey: "bulkJob.v1.\(job).fingerprint")
            != fingerprint
    }

    static func noteCompleted(
        job: String, fingerprint: String, now: Date = Date(),
        defaults: UserDefaults = .standard
    ) {
        defaults.set(fingerprint,
                     forKey: "bulkJob.v1.\(job).fingerprint")
        defaults.set(now.timeIntervalSince1970,
                     forKey: "bulkJob.v1.\(job).completedAt")
        // Finishing is the proof: whatever stopped this
        // job before, it runs to the end on this build.
        BulkJobDeathsV2.clear(job: job, defaults: defaults)
    }

    static func lastCompleted(
        job: String, defaults: UserDefaults = .standard
    ) -> Date? {
        let value = defaults.double(
            forKey: "bulkJob.v1.\(job).completedAt")
        return value > 0 ? Date(timeIntervalSince1970: value) : nil
    }

    /// Half speed for every whole-catalog scan, not only
    /// grouping: rest as long as the page took, floored
    /// on TV, capped so one slow page does not stall the
    /// pass for a minute.
    static func restSeconds(afterWorkSeconds work: Double) -> Double {
        #if os(tvOS)
        return min(5, max(0.5, work))
        #else
        return min(3, max(0.1, work))
        #endif
    }
}

/// What is running right now, in Settings -> Data, so
/// Eric never needs Xcode to know why the app is hot:
/// the bulk job holding the gate, when each pass last
/// finished, safe mode, and memory (the grouping
/// section above carries grouping's own progress and
/// rate). Refreshes while on screen; reads defaults
/// and the gate only, never the catalog.
struct BackgroundWorkDiagnosticsV2: View {
    /// For the Retry buttons: a held pass is re-run from
    /// here, deliberately, not by Resume.
    var container: ModelContainer? = nil
    @ObservedObject private var safety = LaunchSafetyCenterV2.shared
    @State private var tick = Date()

    var body: some View {
        let _ = tick
        return VStack(alignment: .leading, spacing: 6) {
            CopyDiagnosticsButtonV2(text: diagnosticsCopyText)
            Text(runningLine)
            if safety.isSafeMode {
                Text(SafeModeNoticeV2.explanation(
                    assessment: safety.assessment,
                    heldJobs: BulkJobHoldV2.heldJobs))
                Button("Resume background work") {
                    safety.resumeBackgroundWork()
                }
            }
            ForEach(BulkJobHoldV2.heldJobs, id: \.self) { job in
                Text("\(BulkJobV2.displayName(job)) is on hold: the app stopped during it twice on this build. Everything else runs normally. Retrying runs just this job, now, knowing it stopped before - if it finishes, the hold is gone for good.")
                Button("Retry \(BulkJobV2.displayName(job)) anyway") {
                    retry(job)
                }
            }
            if let guardLine {
                Text(guardLine)
            }
            Text(completedLine(job: "dedupe", name: "Duplicate cleanup"))
            Text(completedLine(job: "enrichment", name: "TMDB enrichment"))
            if UserDefaults.standard.object(
                forKey: "bulkJob.v1.dedupe.candidates") != nil {
                Text("Duplicate cleanup last held \(UserDefaults.standard.integer(forKey: "bulkJob.v1.dedupe.candidates").formatted()) candidate titles in memory - the duplicates and re-keys, not the whole catalog.")
            }
            Text("Unchanged library, no pass: each job remembers what it ran against and skips until a load changes it.")
            // The profile window's last run, step by step
            // (ProfilePreloadV2): whether the 10 seconds
            // were used is a reading here, not a guess.
            ForEach(ProfilePreloadLogV2.shared.lines, id: \.self) { line in
                Text(line)
            }
            // Category changes as numbers (Dec 11, 2026):
            // scan + page milliseconds and whether a pick
            // touched the catalog or only its bucket.
            ForEach(
                Array(GuideScanTimingV2.lines().enumerated()),
                id: \.offset
            ) { _, line in
                Text("Guide: \(line)")
            }
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                tick = Date()
            }
        }
    }

    /// Honest deferral, never a silent never: a pass
    /// that still holds whole-catalog arrays does not run
    /// on a small-memory device, and says why here. The
    /// list empties as each pass is bounded.
    private var guardLine: String? {
        guard BulkMemoryGuardV2.isLowMemory() else { return nil }
        let deferred = BulkMemoryGuardV2.deferredJobs
        guard !deferred.isEmpty else { return nil }
        let names = deferred.map { BulkJobV2.displayName($0) }
            .joined(separator: " and ")
        return "Deferred on this device: \(names). This device has under 3 GB of memory and that work still holds the whole catalog in memory, which is what closed the app. It is not marked done - it runs again in the build that does it in small pieces. Browsing, playing, grouping and loads are unaffected."
    }

    private func retry(_ job: String) {
        BulkJobHoldV2.retryThisSession(job)
        guard let container else { return }
        Task {
            switch job {
            case BulkJobV2.dedupe:
                _ = await DedupeService(container: container).run()
            case BulkJobV2.enrichment:
                _ = await EnrichmentService(container: container).run()
            default:
                // Loads: the hold only ever skipped the
                // automatic launch loads, so lifting it is
                // the whole retry - Refresh runs them now,
                // and the next launch loads by itself.
                break
            }
            tick = Date()
        }
    }

    /// Everything this section shows, as one paste.
    private var diagnosticsCopyText: String {
        ([RebuildInfo.versionLabel, runningLine, safety.diagnosticsText]
            + ProfilePreloadLogV2.shared.lines
            + GuideScanTimingV2.lines().map { "Guide: \($0)" })
            .joined(separator: "\n")
    }

    private var runningLine: String {
        if BulkWorkPauseV2.isSafeModePaused {
            return "Background work: paused (safe mode)."
        }
        if BulkWorkPauseV2.isPlaybackPaused {
            return "Background work: standing down while something plays (this device gives the stream its cores and pipe; automatic work resumes by itself)."
        }
        if let holder = BulkWorkGateV2.shared.currentHolder() {
            return "Background work running now: \(holder), at half speed so the screen keeps the library."
        }
        return "Background work: nothing running."
    }

    private func completedLine(job: String, name: String) -> String {
        guard let date = BulkJobBookkeepingV2.lastCompleted(job: job)
        else { return "\(name): has not finished a pass yet." }
        return "\(name): last finished \(date.formatted(date: .abbreviated, time: .shortened))."
    }
}

/// Copy diagnostics, at the TOP (Eric, Dec 10, 2026
/// 23:09 EST: "put the copy diagnostics log at the top,
/// it's too hard to scroll to the bottom sometimes").
/// Every diagnostics surface puts this before the text
/// it copies; the bottom copy stays where one existed.
/// tvOS has no pasteboard worth the name, so there it is
/// a focusable first stop that says where copying lives
/// instead of a button that pretends.
struct CopyDiagnosticsButtonV2: View {
    let text: String
    var title: String = "Copy diagnostics"
    @State private var copied = false

    var body: some View {
        #if os(iOS)
        Button {
            UIPasteboard.general.string = text
            copied = true
        } label: {
            Label(copied ? "Copied" : title, systemImage: "doc.on.doc")
        }
        .buttonStyle(.bordered)
        #else
        Button {
        } label: {
            Label("On your iPhone too: Settings, Data, From Apple TV",
                  systemImage: "doc.on.doc")
        }
        #endif
    }
}
