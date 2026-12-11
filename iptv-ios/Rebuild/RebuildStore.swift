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
enum RebuildSchema {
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
