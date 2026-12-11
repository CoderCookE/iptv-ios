// RebuildStore.swift
//
// The v2 store foundation — Milestone 1 of the rebuild
// (docs/REBUILD.md B.2 / B.3): the v2 container factory,
// the executor-probe scaffolding every catalog service
// will use, and RebuildStore, the minimal catalog actor
// that proves the pattern the whole layer is built on:
//
//   - an actor, owning a ModelContext created from the
//     container INSIDE the actor (project law B.3.1 / B.3.3:
//     a context is not a thread — the actor's executor is
//     what keeps the work off the main thread, and the
//     probe is what proves it);
//   - plain value results cross the boundary, never
//     @Model objects (B.0.2);
//   - every result carries ranOnMainThread, recorded by an
//     ExecutorProbe inside the work, and the tests assert
//     it from a @MainActor caller (B.3.2 — the assertion
//     that would have caught the Dec 8 executor trap,
//     A.2, where a merely `nonisolated` scan inherited the
//     main actor's executor under this project's default
//     MainActor isolation).
//
// The v2 store is a SEPARATE store from v1's (B.6): its
// own configuration name, "iptv-v2". The rebuild replaces
// the store; it never migrates v1's in place.

import Darwin
import Foundation
import SwiftData

/// Records the executor a piece of work ran on, for the
/// tests. Mirrors v1's ExecutionProbe (GuideCatalog.swift)
/// under a new name — both compile in this module until
/// cutover. A service without a probe is unfinished
/// (B.3.2).
/// `nonisolated` (M11e): under the targets' default
/// MainActor isolation an unannotated probe's record()
/// would itself be main-actor work — the instrument
/// must be able to record the thread it is called on,
/// never travel to one.
nonisolated final class ExecutorProbe: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var lastRunOnMainThread: Bool?
    func record() {
        let value = Thread.isMainThread
        lock.lock()
        lastRunOnMainThread = value
        lock.unlock()
    }
}

/// The v2 schema and its container factory. The model list
/// is the B.1 entity set, in one place, so the app entry
/// (when the new layer gets one, M10) and the tests build
/// the identical container.
/// nonisolated (Dec 10, 2026 launch blocker): the
/// container opens in a detached task so a migration
/// can never block the first frame again, and under
/// the targets' default MainActor isolation an
/// unannotated factory would drag that work straight
/// back onto the main actor. ModelContainer is
/// Sendable; contexts are still made by their users.
nonisolated enum RebuildSchema {
    static let modelTypes: [any PersistentModel.Type] = [
        PlaylistV2.self,
        OnDemandSourceV2.self,
        ChannelV2.self,
        ChannelOriginV2.self,
        FilmV2.self,
        ShowV2.self,
        FilmSourceV2.self,
        ProgrammeV2.self,
        TmdbCacheEntryV2.self,
        WatchProviderPrefV2.self,
        FavoriteV2.self,
        RecentlyWatchedV2.self,
        ResumePositionV2.self,
        ViewingProfileV2.self,
        ImportedVideoV2.self,
    ]

    /// The v2 container. On disk it is its own store
    /// (configuration name "iptv-v2"), never v1's file;
    /// in-memory for tests and previews.
    static func makeContainer(inMemory: Bool = false) throws -> ModelContainer {
        let schema = Schema(modelTypes)
        let configuration = inMemory
            ? ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
            : ModelConfiguration("iptv-v2", schema: schema)
        return try ModelContainer(for: schema, configurations: [configuration])
    }

    /// Where the on-disk store lives, without opening
    /// it - the recovery screen's move-aside needs the
    /// path precisely when opening has failed. Building
    /// a configuration touches no file.
    static var storeURL: URL {
        ModelConfiguration("iptv-v2", schema: Schema(modelTypes)).url
    }
}

/// Row counts across the v2 catalog, as plain values —
/// the M1 demonstration that a catalog service returns
/// values, and the seed of the counts-as-byproducts rule
/// (B.2): numbers about the catalog come from the store
/// layer, never from a view-side pass.
struct RebuildCounts: Equatable, Sendable {
    var playlists = 0
    var channels = 0
    var channelOrigins = 0
    var films = 0
    var filmSources = 0
    var programmes = 0
    var favorites = 0
    var resumePositions = 0
    /// Whether the pass that produced these values ran on
    /// the main thread. It must not; the tests pin this
    /// from a @MainActor caller.
    var ranOnMainThread = false
}

/// The minimal catalog actor: owns the container, creates
/// its context inside the actor, returns values. Every
/// M2+ service (ingest, catalog, dedupe, EPG, enrichment)
/// follows this shape, plus its own probe test (B.3's
/// inventory).
actor RebuildStore {
    private let container: ModelContainer
    let probe = ExecutorProbe()

    init(container: ModelContainer) {
        self.container = container
    }

    /// Counts every v2 table with fetchCount — no row is
    /// materialised to be counted.
    func counts() -> RebuildCounts {
        probe.record()
        let context = ModelContext(container)
        func count<T: PersistentModel>(_ type: T.Type) -> Int {
            (try? context.fetchCount(FetchDescriptor<T>())) ?? 0
        }
        return RebuildCounts(
            playlists: count(PlaylistV2.self),
            channels: count(ChannelV2.self),
            channelOrigins: count(ChannelOriginV2.self),
            films: count(FilmV2.self),
            filmSources: count(FilmSourceV2.self),
            programmes: count(ProgrammeV2.self),
            favorites: count(FavoriteV2.self),
            resumePositions: count(ResumePositionV2.self),
            ranOnMainThread: probe.lastRunOnMainThread ?? true)
    }
}

/// One background bulk job on the store at a time
/// (Dec 10, 2026 performance audit, Eric's Apple TV
/// log: AppleTV5,3 - A8, 2 CPUs, 1.97 GB - at 67% CPU
/// for 135 seconds and 1,193 -> 1,379 MB footprint,
/// two concurrency threads deep in SwiftData at User
/// Initiated QoS). The catalog passes were independent
/// stampedes: series grouping, dedupe (single-flight
/// per INSTANCE, and there are several instances) and
/// enrichment could all walk 1.17M rows at once, each
/// holding its own whole-catalog arrays, on a box with
/// two cores. This gate is the minimum honest scheduler:
/// dedupe and enrichment hold it for their pass, series
/// grouping takes it one page at a time so a forty-
/// minute backfill never starves a post-load dedupe,
/// and whoever waits sleeps - no store, no CPU. Playlist
/// and guide loads deliberately do not take it yet:
/// they are what Eric is waiting on, and making a load
/// queue behind a backfill page inverts the priority;
/// the backfill's rests are their protection until the
/// scheduler slice in docs/REBUILD.md.
nonisolated final class BulkWorkGateV2: @unchecked Sendable {
    static let shared = BulkWorkGateV2()
    private let lock = NSLock()
    private var holder: String?
    /// Playlist/guide load flows in flight. Loads never
    /// wait for the gate - Eric is waiting on them - but
    /// series grouping's next page does: a load landing
    /// is exactly when the store is busiest and the
    /// screen is about to rebuild.
    private var loadFlows = 0

    func loadFlowStarted() {
        lock.lock(); loadFlows += 1; lock.unlock()
    }

    func loadFlowEnded() {
        lock.lock(); loadFlows = max(0, loadFlows - 1); lock.unlock()
    }

    func loadsInFlight() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return loadFlows > 0
    }

    func tryAcquire(_ name: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard holder == nil else { return false }
        holder = name
        return true
    }

    func release(_ name: String) {
        lock.lock()
        if holder == name { holder = nil }
        lock.unlock()
    }

    func currentHolder() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return holder
    }

    /// Wait, sleeping, until the gate is ours or the
    /// task is cancelled. False = cancelled, do no work.
    func acquire(_ name: String, yieldToLoads: Bool = false) async -> Bool {
        while !Task.isCancelled {
            if !(yieldToLoads && loadsInFlight()), tryAcquire(name) {
                return true
            }
            try? await Task.sleep(for: .seconds(2))
        }
        return false
    }
}

/// The app's resident memory, for the diagnostics lines
/// Eric can read on the couch instead of us arguing
/// from first principles. mach_task_basic_info's
/// resident size - close kin to the footprint the
/// system logs quote, and cheap enough to read when a
/// settings screen appears.
nonisolated enum AppMemoryV2 {
    static func residentBytes() -> Int64? {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(
            MemoryLayout<mach_task_basic_info>.size
                / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(
                to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_,
                          task_flavor_t(MACH_TASK_BASIC_INFO),
                          $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return Int64(info.resident_size)
    }

    static func line() -> String? {
        guard let bytes = residentBytes() else { return nil }
        let megabytes = bytes / (1024 * 1024)
        #if DEBUG
        let configuration = "Debug build, so timings run several times slower than Release"
        #else
        let configuration = "Release build"
        #endif
        var text = "App memory right now: \(megabytes.formatted()) MB (\(configuration))."
        if let holder = BulkWorkGateV2.shared.currentHolder() {
            text += " Background work running: \(holder)."
        }
        return text
    }
}
