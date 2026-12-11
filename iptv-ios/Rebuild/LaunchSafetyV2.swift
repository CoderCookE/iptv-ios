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

    var safeMode: Bool { diedEarly || bulkUnclean }

    var bannerText: String {
        diedEarly
            ? "Last launch didn't finish opening, so background work is paused. The app itself is fully usable."
            : "Last launch didn't finish its background work, so that work is paused. The app itself is fully usable."
    }
}

/// The marker itself: UserDefaults, because it must be
/// writable before any store exists and readable when
/// the store will not open at all.
nonisolated enum LaunchMarkerV2 {
    static let markerKey = "launchSafety.v1.marker"
    static let bulkKey = "launchSafety.v1.bulkInFlight"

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
        let assessment = LaunchAssessmentV2(
            diedEarly: previous != nil,
            bulkUnclean: defaults.bool(forKey: bulkKey),
            previousStamp: previous)
        defaults.set(stamp, forKey: markerKey)
        defaults.removeObject(forKey: bulkKey)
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

    static func noteBulkStarted(defaults: UserDefaults = .standard) {
        defaults.set(true, forKey: bulkKey)
        defaults.synchronize()
    }

    static func noteBulkFinished(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: bulkKey)
        defaults.synchronize()
    }

    /// A clean background clears both: the app opened,
    /// and the system killing it later is housekeeping,
    /// not a crash to punish the next launch for.
    static func noteCleanBackground(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: markerKey)
        defaults.removeObject(forKey: bulkKey)
        defaults.synchronize()
    }
}

/// Whether whole-catalog passes may run right now,
/// readable from the service actors without hopping to
/// the main actor. One lock, one Bool; the centre below
/// is the only writer.
nonisolated enum BulkWorkPauseV2 {
    private static let lock = NSLock()
    private static var paused = false

    static var isPaused: Bool {
        lock.lock()
        defer { lock.unlock() }
        return paused
    }

    static func setPaused(_ value: Bool) {
        lock.lock()
        paused = value
        lock.unlock()
    }
}

// MARK: - The centre (safe mode, deferred work, Resume)

@MainActor
final class LaunchSafetyCenterV2: ObservableObject {
    static let shared = LaunchSafetyCenterV2()

    @Published private(set) var assessment = LaunchAssessmentV2()
    @Published private(set) var isSafeMode = false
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
        } else {
            work()
        }
    }

    /// Eric's Resume: unpause first (the passes check
    /// the pause themselves), then run everything the
    /// launch held back, in order.
    func resumeBackgroundWork() {
        isSafeMode = false
        BulkWorkPauseV2.setPaused(false)
        let pending = pendingResume
        pendingResume = []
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
                content(container)
                    .safeAreaInset(edge: .top, spacing: 0) {
                        if safety.isSafeMode {
                            SafeModeBannerV2()
                        }
                    }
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

/// Safe mode, said plainly, with the way out on it.
/// Sits above the real UI on both platforms, so the
/// Guide, Settings and the series grouping switch are
/// all reachable under it.
struct SafeModeBannerV2: View {
    @ObservedObject private var safety = LaunchSafetyCenterV2.shared
    @State private var showingDiagnostics = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(safety.assessment.bannerText)
                .font(.subheadline.weight(.semibold))
            Text("Paused: series grouping, duplicate cleanup, TMDB enrichment, and automatic guide and playlist loads. Browsing, searching and playing are unaffected.")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(spacing: 12) {
                Button("Resume background work") {
                    safety.resumeBackgroundWork()
                }
                .buttonStyle(.borderedProminent)
                Button(showingDiagnostics ? "Hide diagnostics" : "Diagnostics") {
                    showingDiagnostics.toggle()
                }
                .buttonStyle(.bordered)
            }
            if showingDiagnostics {
                Text(diagnosticsText)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.16))
    }

    private var diagnosticsText: String {
        var lines = [RebuildInfo.versionLabel]
        if let previous = safety.assessment.previousStamp {
            lines.append("Previous launch died early on build \(previous)")
        }
        if safety.assessment.bulkUnclean {
            lines.append("A background pass was in flight when the last launch ended.")
        }
        if let memory = AppMemoryV2.line() {
            lines.append(memory)
        }
        return lines.joined(separator: "\n")
    }
}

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
    @State private var tick = Date()

    var body: some View {
        let _ = tick
        return VStack(alignment: .leading, spacing: 6) {
            Text(runningLine)
            Text(completedLine(job: "dedupe", name: "Duplicate cleanup"))
            Text(completedLine(job: "enrichment", name: "TMDB enrichment"))
            Text("Unchanged library, no pass: each job remembers what it ran against and skips until a load changes it.")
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

    private var runningLine: String {
        if BulkWorkPauseV2.isPaused {
            return "Background work: paused (safe mode)."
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
