// GuideProgrammeWindow.swift
//
// The Guide grid's programme data, fetched ONCE per window —
// never per row.
//
// Why this file exists: ChannelProgrammeRow used to carry its
// OWN @Query (channelId == id && end > windowStart &&
// start < windowEnd, sorted by start) on the view's main
// context. EpgProgramme.channelId is not indexed (only the
// synthetic `key` is unique), so every row SwiftData
// materialised — ~20 on screen, and every recycled row as the
// user scrolled a page of ~300 channels — ran its own scan of
// the programme store on the main thread. A full page rendered
// row by row is up to 300 such scans; a long scroll re-paid it
// per row, forever. That was the last named Thread-1 suspect
// in the Guide.
//
// Now the data path matches the rest of the app's shape:
//   - GuideProgrammeWindow.fetch runs ONE ranged fetch for the
//     whole loaded channel set + the grid's 12-hour window, on
//     a background ModelContext built from the container (the
//     GuideCatalog.scan pattern), chunked the way EpgLoader
//     chunks its id IN-lists, light properties only, and hands
//     back plain values grouped by channel id.
//   - GuideProgrammeWindowStore holds the result and the
//     signature it was fetched for. The grid's .task(id:) is
//     keyed on that signature — the loaded channels' ids, the
//     window start, the hours shown, the EPG-loading slug set,
//     and the channels version — so rows joining or leaving the
//     viewport NEVER retrigger it; only a genuinely new window
//     (page appended, hour rolled over, an EPG load starting or
//     finishing, a catalog rebuild) fetches, exactly once.
//   - ChannelProgrammeRow renders from the values it is handed
//     and performs no fetch of its own.
//
// Keying: programmes are matched exactly the way the rest of
// the app already matches them — by the normalised channel id
// (EpgParser.normalizeChannelId of the channel's tvg-id).
// EpgProgramme stores no playlist slug; the slug enters the
// row's rendering only through the playlist-level isEpgLoading
// signal, as before. hasGuideData's meaning ("the playlist's
// guide covers this channel", from the EPG channel-index pass)
// is untouched — this file only changes WHERE the grid's
// programme rows come from, never what they mean.

#if os(iOS)

import Combine
import Foundation
import SwiftData

/// One programme as the grid renders it: plain values, copied
/// out of the background fetch. The two helpers mirror
/// EpgProgramme's, so the row's blocks compute identically,
/// and the id is the model's own key shape, so the row's
/// ForEach identities are the ones the @Query version had.
struct GuideProgrammeValue: Equatable, Identifiable {
    let channelId: String
    let title: String
    let start: Date
    let end: Date

    var id: String { "\(channelId)|\(Int(start.timeIntervalSince1970))" }

    /// Minutes from `now` until this programme ends, rounded up.
    func minutesLeft(from now: Date = Date()) -> Int {
        max(0, Int(ceil(end.timeIntervalSince(now) / 60)))
    }

    /// Fraction of this programme already played at `now`.
    func progress(at now: Date = Date()) -> Double {
        let total = end.timeIntervalSince(start)
        guard total > 0 else { return 0 }
        return min(1, max(0, now.timeIntervalSince(start) / total))
    }
}

/// The identity of one window fetch. The grid builds it from
/// inputs that already flow through its Equatable gate (the
/// channels version, the EPG-loading slugs, the clock-derived
/// window start), so a signature change is exactly a "the
/// window the rows should show has changed" event — and
/// scrolling, which changes none of these, can never produce
/// one.
struct GuideProgrammeWindowSignature: Equatable {
    /// Normalised channel ids of every channel currently
    /// loaded into the grid, in grid order.
    var channelIds: [String]
    var windowStart: Date
    var hoursShown: Int
    /// Playlists whose guide is still downloading. In the
    /// signature so a load finishing (the slug leaving the
    /// set) refetches once and the programmes appear — the
    /// behaviour the rows' old @Query observation provided —
    /// and a load starting does the same.
    var epgLoadingSlugs: Set<String>
    /// The catalog rebuild version. A playlist refresh
    /// replaces stored programmes without necessarily moving
    /// any other input; the rebuild that follows it bumps
    /// this, so the window refetches once and shows the new
    /// data instead of the stale copy.
    var channelsVersion: Int
}

/// What one programme row shows, decided from exactly the
/// two inputs the row has always used — whether it has
/// programmes in the window, and whether its playlist's guide
/// is still downloading. Factored out of the view so the four
/// coverage cases are pinned by tests, not by inspection:
///   - programmes in the window            → .blocks
///   - none, guide still downloading       → .loading ("Loading…")
///   - none, covered but empty in window   → .unknown ("Unknown")
///   - none, playlist has no guide at all  → .unknown ("Unknown")
/// The last two are the same display, as they have always
/// been: the row cannot (and does not) distinguish them.
enum GuideProgrammeRowDisplay: Equatable {
    case blocks
    case loading
    case unknown

    static func decide(programmesEmpty: Bool, isEpgLoading: Bool) -> GuideProgrammeRowDisplay {
        if !programmesEmpty { return .blocks }
        return isEpgLoading ? .loading : .unknown
    }

    /// The label for the empty cases (blocks render no label).
    var emptyLabel: String {
        switch self {
        case .loading: return "Loading…"
        case .unknown, .blocks: return "Unknown"
        }
    }
}

enum GuideProgrammeWindow {

    /// Channel ids per predicate IN list — the same cap
    /// EpgLoader.idChunks uses, for the same reason (SQLite's
    /// variable limit on a very large loaded set).
    /// nonisolated: an immutable constant, read by the
    /// nonisolated fetch below — under the project's default
    /// MainActor isolation the unannotated constant was
    /// MainActor-isolated and the background fetch couldn't
    /// access it (Eric's build, Dec 8).
    nonisolated static let chunkSize = 5000

    /// Executor probe for the window fetch — recorded inside
    /// every chunk's fetch, asserted off-main by
    /// GuideProgrammeWindowTests. The fetch is called from
    /// GuideProgrammeWindowStore (@MainActor), and under this
    /// project's default MainActor isolation a merely
    /// `nonisolated` async function inherits that executor —
    /// the probe + @concurrent below are what keep this
    /// fetch genuinely on the background executor (see
    /// GuideCatalog.scan's note).
    nonisolated static let windowProbe = ExecutionProbe()

    /// Fetch every programme overlapping the window for the
    /// given channels, grouped by channel id, each group
    /// sorted by start. Runs on a BACKGROUND ModelContext
    /// (@concurrent; it builds its own context from the
    /// container and touches no main-context objects), light
    /// properties only, values copied out per chunk.
    ///
    /// The predicate is the row @Query's own three clauses
    /// with the single id widened to a chunk IN test — the
    /// same shape EpgLoader.updateHasGuideData already fetches
    /// with. No other filter is applied here; which channels
    /// are in the set is the caller's (the catalog's) business.
    @concurrent
    nonisolated static func fetch(
        channelIds: [String],
        windowStart: Date,
        hoursShown: Int,
        in container: ModelContainer
    ) async -> [String: [GuideProgrammeValue]] {
        guard !channelIds.isEmpty else { return [:] }
        let context = ModelContext(container)
        let windowEnd = windowStart.addingTimeInterval(TimeInterval(hoursShown) * 3600)
        let uniqueIds = Array(Set(channelIds))
        var grouped: [String: [GuideProgrammeValue]] = [:]
        var index = 0
        while index < uniqueIds.count {
            if Task.isCancelled { break }
            let chunk = Set(uniqueIds[index..<min(index + chunkSize, uniqueIds.count)])
            var descriptor = FetchDescriptor<EpgProgramme>(
                predicate: #Predicate {
                    $0.end > windowStart && $0.start < windowEnd && chunk.contains($0.channelId)
                },
                sortBy: [SortDescriptor(\.start)])
            descriptor.propertiesToFetch = [\.channelId, \.title, \.start, \.end]
            let values: [GuideProgrammeValue] = autoreleasepool {
                windowProbe.record()
                return ((try? context.fetch(descriptor)) ?? []).map {
                    GuideProgrammeValue(
                        channelId: $0.channelId, title: $0.title,
                        start: $0.start, end: $0.end)
                }
            }
            for value in values {
                grouped[value.channelId, default: []].append(value)
            }
            index += chunk.count
            if uniqueIds.count > chunkSize { await Task.yield() }
        }
        return grouped
    }

    /// Executor probe for the search fetch below — recorded
    /// at its entry, asserted off-main by
    /// GuideProgrammeWindowTests.
    nonisolated static let searchProbe = ExecutionProbe()

    /// The Guide's programme-title search fetch: the channel
    /// ids (as stored — the caller normalises) with a
    /// programme whose title matches `query` in the window.
    /// It ran on GuideView's MAIN context once per debounced
    /// keystroke; the predicate, the window and the
    /// channelId-only property fetch are unchanged — only
    /// the executor and the context moved. Results are
    /// values, so nothing crosses back but the id set.
    @concurrent
    nonisolated static func searchMatchingChannelIds(
        query: String,
        windowStart: Date,
        windowEnd: Date,
        in container: ModelContainer
    ) async -> Set<String> {
        searchProbe.record()
        let context = ModelContext(container)
        var descriptor = FetchDescriptor<EpgProgramme>(
            predicate: #Predicate {
                $0.end > windowStart && $0.start < windowEnd
                    && $0.title.localizedStandardContains(query)
            })
        descriptor.propertiesToFetch = [\.channelId]
        let matches = (try? context.fetch(descriptor)) ?? []
        return Set(matches.map(\.channelId))
    }
}

/// The grid's held window: the fetched values plus the
/// signature they belong to. Rows read through
/// programmes(for:) — a dictionary lookup, no fetch — and the
/// grid's .task(id:) calls loadIfNeeded, which fetches only
/// when the signature actually moved.
@MainActor
final class GuideProgrammeWindowStore: ObservableObject {
    @Published private(set) var programmesByChannel: [String: [GuideProgrammeValue]] = [:]
    /// The signature the held values were fetched for.
    private(set) var loadedSignature: GuideProgrammeWindowSignature?
    /// Completed window fetches. The counting seam the tests
    /// drive: rendering any number of rows must leave this
    /// untouched, and a signature must move it by exactly one.
    private(set) var fetchCount = 0

    /// What one row renders from. A lookup, never a fetch.
    func programmes(for channelId: String) -> [GuideProgrammeValue] {
        programmesByChannel[channelId] ?? []
    }

    /// Fetch the window for `signature` unless it is the one
    /// already held. A superseded (cancelled) fetch assigns
    /// nothing and leaves the old signature in place, so the
    /// task that replaced it fetches its own window in full.
    func loadIfNeeded(
        _ signature: GuideProgrammeWindowSignature,
        in container: ModelContainer
    ) async {
        guard signature != loadedSignature else { return }
        let values = await GuideProgrammeWindow.fetch(
            channelIds: signature.channelIds,
            windowStart: signature.windowStart,
            hoursShown: signature.hoursShown,
            in: container)
        guard !Task.isCancelled else { return }
        programmesByChannel = values
        loadedSignature = signature
        fetchCount += 1
    }
}

#endif // os(iOS)
