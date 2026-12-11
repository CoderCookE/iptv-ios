// GuideViewLogic.swift
//
// The v2 Guide's pure logic — Milestone 4 of the rebuild
// (docs/REBUILD.md B.7): every decision the Guide view
// makes that can be decided without SwiftUI, factored out
// of the view so the tests pin it directly (the body law,
// B.4: the view renders values; decisions like these are
// computed in one place, from values, and never inside a
// body or a getter the render path reads).
//
// Each piece is a port of a v1 original whose behaviour
// was settled — several of them by a trace or a bug round
// (A.3) — and the ports are clause for clause:
//   - AppearanceGateV2      ← AppearanceLoadGate
//   - GuideFilterSignatureV2 ← GuideFilterSignature
//   - GuideSettingsCountryV2 ← GuideSettingsCountry
//   - GuideEmptyStateV2      ← GuideEmptyState
//   - GuideProgrammeRowDisplayV2 ← GuideProgrammeRowDisplay
//   - GuideWindowStoreV2     ← GuideProgrammeWindowStore,
//     over GuideCatalogService.window instead of a static
//     fetch (the service is M3's actor; B.3's inventory is
//     unchanged — the store adds no store-touching entry
//     point of its own).
//
// The one v2 simplification: channel ids. v1 normalised
// tvg-ids at the view (EpgParser.normalizeChannelId)
// because the raw tvgId was what rows carried; v2 rows
// carry the normalised key as a stored field
// (ChannelV2.tvgKey), and ProgrammeV2.channelId is stored
// in the same normalisation (RebuildModels), so the
// window signature and the row lookups use tvgKey values
// directly — no normalisation call exists at this layer.

import Combine
import Foundation
import SwiftData

// MARK: - Appearance gating

/// "Cached state wins on tab appearance" — the decision,
/// in one tiny testable value (v1: AppearanceLoadGate).
///
/// Every tab's .task runs again on EVERY appearance — a
/// tab switch back, a sheet dismissing, the app returning
/// to the foreground. Unguarded, those tasks re-ran real
/// work each time. The rule: an appearance-triggered load
/// runs only when the data version differs from the
/// version last loaded. First ever appearance loads; a
/// data-version change reloads once; every other
/// appearance shows the cached state as-is. Explicit
/// refresh never consults the gate.
struct AppearanceGateV2 {
    /// The data version the last completed load was for.
    private(set) var loadedKey: String?

    /// True when an appearance load for `key` should run:
    /// no load has completed for this version yet.
    func shouldLoad(forKey key: String) -> Bool {
        loadedKey != key
    }

    /// Record a completed load for `key`. Call only after
    /// the load actually finished — a cancelled load must
    /// not mark, so the next appearance retries it.
    mutating func markLoaded(_ key: String) {
        loadedKey = key
    }

    /// Forget the loaded version (the next appearance
    /// loads).
    mutating func reset() {
        loadedKey = nil
    }
}

// MARK: - Filter signatures

/// The Guide's filter signatures, composed in one place
/// so the two consumers can't drift: `build` is the full
/// signature (with the search text) the derived cache keys
/// on; `gridReset` is the same signature WITHOUT the
/// search text, observed by the grid-reset onChange —
/// with the text included, every keystroke fired the
/// handler and wrote view state, which is exactly what
/// SwiftUI's "onChange(of: String) … multiple times per
/// frame" warning names (A.3). Search still rebuilds the
/// derived cache (the full signature carries it); only
/// the scroll reset no longer fires per keystroke.
enum GuideFilterSignatureV2 {

    static func build(
        country: String?, category: String?, searchText: String,
        favoritesOnly: Bool, onlyGuideData: Bool,
        adultVisible: Bool, hideUnplayable: Bool
    ) -> String {
        "\(country ?? "-")|\(category ?? "-")|\(searchText)"
            + "|\(favoritesOnly)|\(onlyGuideData)|\(adultVisible)|\(hideUnplayable)"
    }

    static func gridReset(
        country: String?, category: String?,
        favoritesOnly: Bool, onlyGuideData: Bool,
        adultVisible: Bool, hideUnplayable: Bool
    ) -> String {
        "\(country ?? "-")|\(category ?? "-")"
            + "|\(favoritesOnly)|\(onlyGuideData)|\(adultVisible)|\(hideUnplayable)"
    }
}

// MARK: - The Settings-chosen country

/// The Guide's country is the Settings-chosen default
/// (part of the profile's settings) — the Guide itself
/// has no country picker (B.4). The stored value's
/// long-standing encoding: "" means no default (all
/// countries), "xx" means channels with no country
/// stored, anything else is a country code.
enum GuideSettingsCountryV2 {
    static func filterValue(forDefaultCountry raw: String) -> String? {
        if raw.isEmpty { return nil }
        if raw == "xx" { return "" }
        return raw
    }
}

// MARK: - Empty state

/// Which form the Guide's empty state takes. The plain
/// form is text-only — it names the active filters and
/// offers no action (Eric's standing rule: no
/// reset / "Show everything" in the Guide, B.4). The load
/// form exists for ONE dead end: the Guide is empty
/// BECAUSE "Only guide data" is on and no guide has ever
/// been loaded for the enabled sources — every channel is
/// filtered out by a clause whose data simply isn't there
/// yet, and the only fix is the load itself.
enum GuideEmptyStateKindV2: Equatable {
    case plain
    case loadGuideData
}

enum GuideEmptyStateV2 {
    /// Decide the form from the scan result + filter
    /// state alone — no loads, no side effects, so both
    /// the view and the tests drive it directly. The load
    /// form requires ALL of:
    ///   - the visible set is empty;
    ///   - Only guide data is on;
    ///   - no EPG load has ever completed for the enabled
    ///     sources — once any guide load has completed, an
    ///     empty Guide is a filter result, not a missing
    ///     load, and the plain form returns;
    ///   - the guide-data clause is genuinely a cause: the
    ///     scan counted rows that pass every OTHER clause
    ///     and are excluded by it alone
    ///     (guideDataBlockedCount). If other filters would
    ///     empty the Guide anyway, loading the guide
    ///     changes nothing and the plain form is the
    ///     honest one;
    ///   - no load is already in flight (the progress
    ///     surface owns that state; a second Load button
    ///     would be a dead control).
    static func kind(matchingCount: Int,
                     onlyGuideData: Bool,
                     epgNeverLoaded: Bool,
                     guideDataBlockedCount: Int,
                     loadInFlight: Bool) -> GuideEmptyStateKindV2 {
        guard matchingCount == 0 else { return .plain }
        guard onlyGuideData, epgNeverLoaded else { return .plain }
        guard guideDataBlockedCount > 0 else { return .plain }
        guard !loadInFlight else { return .plain }
        return .loadGuideData
    }
}

/// Why Only guide data shows nothing (Dec 10). EPG
/// loading, failed, absent, never loaded and
/// loaded-but-unmatched are different sentences; "No
/// channels match" was all of them at once. Nil when
/// the guide clause is not the cause.
nonisolated enum GuideOnlyEmptyV2 {
    static func sentence(
        onlyGuideData: Bool, blockedCount: Int,
        guideDataCount: Int, total: Int,
        epgLoading: Bool, epgAbsent: Bool,
        epgNeverLoaded: Bool, epgError: String?
    ) -> String? {
        guard onlyGuideData, blockedCount > 0 else { return nil }
        if epgLoading {
            return "Guide data is still loading. Channels appear here as their guide listings arrive."
        }
        if epgAbsent {
            return "“Only guide data” is on, but no enabled playlist has a guide address, so no channel can match."
        }
        if let epgError, !epgError.isEmpty, guideDataCount == 0 {
            return "The guide load failed (\(epgError)), so “Only guide data” has nothing to show yet."
        }
        if epgNeverLoaded {
            return "“Only guide data” is on, but guide data hasn't been loaded yet — so no channel can match. \(total) channels loaded."
        }
        return "“Only guide data” is on. The loaded guides list \(guideDataCount) of \(total) channels, and none of those pass the other filters."
    }
}

// MARK: - Active-filter wording

/// Every filter currently narrowing the Guide, in plain
/// words, for the empty state — a pure function of the
/// filter values and the scan's two "does this toggle
/// actually hide anything" facts, so the wording is
/// testable without a view. The adult and
/// no-playable-source toggles are only named when they
/// actually hide loaded channels.
enum GuideActiveFilterText {

    static func countryLabel(for code: String) -> String {
        code.isEmpty ? "Unknown" : code.uppercased()
    }

    static func descriptions(
        searchText: String,
        country: String?,
        category: String?,
        favoritesOnly: Bool,
        onlyGuideData: Bool,
        adultVisible: Bool,
        hasAdultChannels: Bool,
        hideUnplayable: Bool,
        hasUnplayableChannels: Bool
    ) -> [String] {
        var parts: [String] = []
        let query = searchText.trimmingCharacters(in: .whitespaces)
        if !query.isEmpty { parts.append("search “\(query)”") }
        if let country { parts.append("country \(countryLabel(for: country))") }
        if let category { parts.append("category \(category)") }
        if favoritesOnly { parts.append("Favorites only") }
        if onlyGuideData { parts.append("Only guide data") }
        // Adult visibility is respected silently in the
        // Guide (Eric, Dec 11, 2026): the Settings toggle
        // governs, no banner narrates it here.
        _ = adultVisible; _ = hasAdultChannels
        if hideUnplayable, hasUnplayableChannels {
            parts.append("channels with no playable source hidden")
        }
        return parts
    }
}

// MARK: - Programme row display

/// What one programme row shows, decided from exactly
/// the two inputs the row has always used — whether it
/// has programmes in the window, and whether its
/// playlist's guide is still downloading (v1:
/// GuideProgrammeRowDisplay):
///   - programmes in the window            → .blocks
///   - none, guide downloading or still owed → .loading
///   - none, covered but empty in window   → .unknown
///   - none, no guide / guide failed       → .unknown
/// Dec 10, 2026 (Eric: "always show Unknown, I thought
/// we agreed Loading if the guide data just wasn't
/// available yet"): Loading was keyed only on a download
/// in flight, and for an Xtream playlist with no derived
/// guide address no download ever started. A guide that
/// is configured, never loaded and not failed is OWED -
/// its rows say Loading…, and the launch refresh makes
/// that true within seconds. Failed and guide-less stay
/// Unknown on the row and are named in the verdict line
/// above the grid, where a reason fits.
enum GuideProgrammeRowDisplayV2: Equatable {
    case blocks
    case loading
    case unknown

    static func decide(programmesEmpty: Bool, isEpgLoading: Bool) -> GuideProgrammeRowDisplayV2 {
        if !programmesEmpty { return .blocks }
        return isEpgLoading ? .loading : .unknown
    }

    /// The label for the empty cases (blocks render no
    /// label).
    var emptyLabel: String {
        switch self {
        case .loading: return "Loading…"
        case .unknown, .blocks: return "Unknown"
        }
    }
}

/// One playlist's guide state, as values the views hand
/// the decision below.
struct GuideEpgStateV2: Equatable, Sendable {
    var slug: String
    /// A guide address exists or one is derivable.
    var hasGuide: Bool
    var loaded: Bool
    var failed: Bool
    /// A refetch is owed (a category shown again, a kids
    /// approval) - Loading... even though a guide loaded
    /// before, never Unknown forever.
    var refetchOwed: Bool = false
}

enum GuideEpgLoadingV2 {
    /// Slugs whose rows say Loading…: downloading now, or
    /// owed a first guide that has not failed.
    ///
    /// Dec 11, 2026 (Eric, Apple TV: "the EPG guide are
    /// just always 'loading'"): owed-and-not-failed was
    /// Loading FOREVER whenever no fetch ever ran or an
    /// attempt ended without a stamp - a channel load
    /// that never finished left lastFetchedAt nil and
    /// every guide flow required that stamp, the launch
    /// refresh read the row's own isEnabled while the
    /// Guide shows profile switches, a cancelled or
    /// no-profile-wants-it ingest recorded nothing. The
    /// flows now fetch those cases (GuideLoadRunner),
    /// and an attempt that still ends without data lands
    /// in endedWithoutData: its rows stop saying
    /// Loading this session, and the source detail says
    /// why with a Refresh guide button. Downloading now
    /// always wins - a retry is loading again.
    static func loadingSlugs(
        states: [GuideEpgStateV2], downloading: Set<String>,
        endedWithoutData: Set<String> = []
    ) -> Set<String> {
        downloading.union(states.compactMap {
            $0.hasGuide && !$0.failed && (!$0.loaded || $0.refetchOwed)
                && !endedWithoutData.contains($0.slug) ? $0.slug : nil
        })
    }

    /// The verdict above the grid: what the guide actually
    /// did, in one line - matched count first, then the
    /// playlists still loading, failed, or guide-less by
    /// name. Nil only when there is nothing to report.
    static func verdict(
        matched: Int, total: Int,
        loading: [String], failed: [String], guideLess: [String],
        guideListed: Int = 0, withoutGuideId: Int = 0,
        matchedByNameOrVariant: Int = 0, skippedHidden: Int = 0
    ) -> String? {
        guard total > 0 else { return nil }
        var parts = ["Guide matched \(matched.formatted()) of \(total.formatted()) channels"]
        // Why the number is the number (Dec 10, 2026 - 2,128
        // of 23,596 explained nothing): what the guides
        // themselves list, how many channels carry no id to
        // match on, and what the name/variant stages rescued.
        // Each part only when known, so an old store that has
        // not fetched a guide since this build says less, not
        // something false.
        if guideListed > 0 {
            parts.append("the guides list \(guideListed.formatted()) channels")
        }
        if withoutGuideId > 0 {
            parts.append("\(withoutGuideId.formatted()) of yours carry no guide id")
        }
        if skippedHidden > 0 {
            // The denominator stays every channel in the
            // enabled sources; what changed is named, not
            // hidden inside a smaller total.
            parts.append("\(skippedHidden.formatted()) in categories no profile shows, guide skipped")
        }
        if matchedByNameOrVariant > 0 {
            parts.append("\(matchedByNameOrVariant.formatted()) matched by name or id spelling")
        }
        if !loading.isEmpty {
            parts.append("loading \(loading.joined(separator: ", "))…")
        }
        if !failed.isEmpty {
            parts.append("guide failed for \(failed.joined(separator: ", ")) (Settings has the reason)")
        }
        if !guideLess.isEmpty {
            parts.append("no guide for \(guideLess.joined(separator: ", "))")
        }
        return parts.joined(separator: " · ")
    }
}

/// When a guide may fetch, pure (Dec 11, 2026 always-
/// Loading). Channels in the store are the requirement,
/// not the channel load's completion stamp: a panel
/// load cut off mid-file on the A8 commits tens of
/// thousands of channels and no stamp, and requiring
/// the stamp meant its guide could never fetch while
/// its rows said Loading. A guide fetched against a
/// partial catalog is owed again once the channels
/// finish - the stamp comparison is that debt, so
/// partial-now never means partial-forever.
enum EpgFetchEligibilityV2 {
    static func hasChannelsToGuide(
        channelsLoadedAt: Date?, storedChannels: Int
    ) -> Bool {
        channelsLoadedAt != nil || storedChannels > 0
    }

    static func guidePredatesChannels(
        guideLoadedAt: Date?, channelsLoadedAt: Date?
    ) -> Bool {
        guard let guideLoadedAt, let channelsLoadedAt else { return false }
        return guideLoadedAt < channelsLoadedAt
    }

    /// The source detail's EPG diagnostics, one honest
    /// line: what the last fetch did, or exactly why the
    /// rows say what they say. Dates arrive preformatted
    /// so this stays pure.
    static func diagnosticsLine(
        hasGuide: Bool, downloading: Bool,
        lastFetchText: String?, error: String?,
        refetchOwed: Bool, endedWithoutData: Bool,
        channelsLoadedAt: Date?, storedChannels: Int,
        guideChannelCount: Int, matchedByVariant: Int,
        matchedByName: Int, skippedChannels: Int
    ) -> String {
        if !hasGuide {
            return "Guide: no EPG address for this source, so its rows say Unknown."
        }
        if downloading {
            return "Guide: downloading now."
        }
        if let error {
            return "Guide last failed: \(error) Refresh guide tries again."
        }
        if let lastFetchText {
            var parts = ["Guide loaded \(lastFetchText)"]
            if guideChannelCount > 0 {
                parts.append("the guide lists \(guideChannelCount.formatted()) channels")
            }
            if matchedByVariant + matchedByName > 0 {
                parts.append("\((matchedByVariant + matchedByName).formatted()) matched by name or id spelling")
            }
            if skippedChannels > 0 {
                parts.append("\(skippedChannels.formatted()) in categories no profile shows, skipped")
            }
            if refetchOwed { parts.append("a refetch is owed") }
            return parts.joined(separator: " · ") + "."
        }
        if endedWithoutData {
            return "Guide: the last attempt this session ended without data (stopped, or no profile wants this source), so the rows stopped saying Loading. Refresh guide tries again."
        }
        if !hasChannelsToGuide(channelsLoadedAt: channelsLoadedAt,
                               storedChannels: storedChannels) {
            return "Guide: never fetched - no channels are stored yet to match it against."
        }
        if channelsLoadedAt == nil {
            return "Guide: never fetched yet. The channel load never finished, but \(storedChannels.formatted()) channels are stored, so the guide can fetch against them - Refresh guide, or the next launch, does it."
        }
        return "Guide: never fetched yet - Refresh guide, or the next launch, does it."
    }
}

// MARK: - Programme window

/// Date math for the grid's window, shared by the view
/// and the tests.
enum GuideWindowMath {
    /// Window start: the start of the previous hour, so
    /// now sits one hour into the ruler and the Now
    /// button has somewhere to go.
    static func windowStart(for now: Date) -> Date {
        let hourStart = Calendar.current.dateInterval(of: .hour, for: now)?.start ?? now
        return Calendar.current.date(byAdding: .hour, value: -1, to: hourStart) ?? hourStart
    }

    /// THE one time-to-points rule for the iPhone/iPad grid
    /// (Dec 10, 2026): ruler hour starts, programme block
    /// edges and the red now line are all this function of
    /// the same window start and hour width, so they cannot
    /// drift into different coordinate systems. Points from
    /// the window's left edge, before the scroll offset and
    /// before the channel column. Absolute time interval,
    /// so a DST hour is as wide as it really is (the ruler
    /// labels come from Calendar; positions from elapsed
    /// time - a fall-back window's repeated hour occupies
    /// its real two hours).
    nonisolated static func x(
        for date: Date, windowStart: Date, hourWidth: Double
    ) -> Double {
        date.timeIntervalSince(windowStart) / 3600 * hourWidth
    }

    /// The now line's x in ROW coordinates (channel column
    /// included), given the grid's horizontal scroll offset:
    /// column + divider + x(now) - offset. The arithmetic
    /// was never the Dec 10 bug - the line was drawn in an
    /// overlay ZStack that SwiftUI had centred (offsets do
    /// not count toward a view's size, so the stack was 2pt
    /// wide and .frame(width:) centres by default), which
    /// added half the screen width on top of this number:
    /// 7:42 PM drew at about 11:30 PM on a 1366pt iPad, and
    /// further off the wider the screen. The view now pins
    /// that overlay top-leading, as the blocks and the TV
    /// grid always did; these functions plus their tests pin
    /// the numbers so the next regression has nowhere to hide.
    nonisolated static func nowLineXInRow(
        now: Date, windowStart: Date, hourWidth: Double,
        channelColumnWidth: Double, dividerWidth: Double,
        scrollOffset: Double
    ) -> Double {
        channelColumnWidth + dividerWidth
            + x(for: now, windowStart: windowStart, hourWidth: hourWidth)
            - scrollOffset
    }

    /// The scroll offset the Now button settles on: now one
    /// hour in from the programme area's left edge, clamped
    /// to what the grid can actually scroll.
    nonisolated static func scrollOffsetForNow(
        now: Date, windowStart: Date, hourWidth: Double,
        maxOffset: Double
    ) -> Double {
        min(max(x(for: now, windowStart: windowStart, hourWidth: hourWidth)
                - hourWidth, 0), max(0, maxOffset))
    }

    /// A finger drag as a scroll-offset delta. Content is
    /// drawn at -offset, so the content following the
    /// finger means the offset moves OPPOSITE the drag:
    /// drag left (negative translation), offset grows,
    /// later hours arrive. This was spelled with the
    /// translation added straight in, so the grid ran away
    /// from the finger - found in the same Dec 10 pass as
    /// the centred now line.
    nonisolated static func offsetDelta(forDragTranslation translation: Double) -> Double {
        -translation
    }
}

/// The identity of one window fetch. The grid builds it
/// from inputs that already flow through its Equatable
/// gate (the channels version, the EPG-loading slugs, the
/// clock-derived window start), so a signature change is
/// exactly a "the window the rows should show has
/// changed" event — and scrolling, which changes none of
/// these, can never produce one.
struct GuideWindowSignatureV2: Equatable {
    /// Normalised channel ids (ChannelRow.tvgKey values)
    /// of every channel currently loaded into the grid,
    /// in grid order.
    var channelIds: [String]
    var windowStart: Date
    var hoursShown: Int
    /// Playlists whose guide is still downloading. In
    /// the signature so a load finishing (the slug
    /// leaving the set) refetches once and the programmes
    /// appear — and a load starting does the same.
    var epgLoadingSlugs: Set<String>
    /// The catalog rebuild version. A playlist refresh
    /// replaces stored programmes without necessarily
    /// moving any other input; the rebuild that follows
    /// it bumps this, so the window refetches once and
    /// shows the new data instead of the stale copy.
    var channelsVersion: Int
}

/// The grid's held window: the fetched values plus the
/// signature they belong to. Rows read through
/// programmes(for:) — a dictionary lookup, no fetch —
/// and the grid's .task(id:) calls loadIfNeeded, which
/// fetches only when the signature actually moved (v1:
/// GuideProgrammeWindowStore, over the M3 service).
@MainActor
final class GuideWindowStoreV2: ObservableObject {
    @Published private(set) var programmesByChannel: [String: [ProgrammeRow]] = [:]
    /// The signature the held values were fetched for.
    private(set) var loadedSignature: GuideWindowSignatureV2?
    /// Completed window fetches. The counting seam the
    /// tests drive: rendering any number of rows must
    /// leave this untouched, and a signature must move it
    /// by exactly one.
    private(set) var fetchCount = 0

    /// What one row renders from. A lookup, never a
    /// fetch.
    func programmes(for channelId: String) -> [ProgrammeRow] {
        programmesByChannel[channelId] ?? []
    }

    /// Fetch the window for `signature` unless it is the
    /// one already held. A superseded (cancelled) fetch
    /// assigns nothing and leaves the old signature in
    /// place, so the task that replaced it fetches its
    /// own window in full.
    func loadIfNeeded(
        _ signature: GuideWindowSignatureV2,
        service: GuideCatalogService
    ) async {
        guard signature != loadedSignature else { return }
        // The profile window already fetched this
        // (ProfilePreloadV2): first fetch only, taken
        // once, so landing paints programmes instead of
        // owing 300 channels x 12 hours - and any later
        // signature change refetches for real.
        if loadedSignature == nil,
           let preloaded = ProfilePreloadWindowCacheV2.shared.take(
               matching: signature) {
            programmesByChannel = preloaded
            loadedSignature = signature
            return
        }
        let result = await service.window(
            channelIds: signature.channelIds,
            windowStart: signature.windowStart,
            hoursShown: signature.hoursShown)
        guard !Task.isCancelled else { return }
        programmesByChannel = result.programmesByChannel
        loadedSignature = signature
        fetchCount += 1
    }
}

// MARK: - Profile selection (read-only seam)

/// The Guide's read of the profile layer: which profile
/// is active, and which playlists are switched on for it.
///
/// Profiles themselves are M6's milestone; the Guide
/// needs exactly two answers from that layer, and both
/// are reads. The settings shape decoded here is the
/// app's profile-settings contract (v1's ProfileSettings
/// — the v2 profile row's settingsJSON holds that same
/// encoding; B.6's setup copy carries it field-for-field),
/// and the active-profile rule mirrors v1's ProfileStore:
/// the stored id when it names a profile, else the
/// oldest. The active id lives in UserDefaults under the
/// app's settings keys (B.6: settings are store-
/// independent), read here through the same key names.
enum GuideProfileSelection {

    /// The UserDefaults key holding the active profile's
    /// id (AppSettingsKey.activeProfileId — the app-level
    /// settings contract, B.6).
    static let activeProfileIdKey = "activeProfileId"

    /// The active profile from a fetched list: the stored
    /// id when it names a profile, else the oldest
    /// profile. Nil when there are no profiles at all.
    static func activeProfile(
        profiles: [ViewingProfileV2],
        activeId: String?
    ) -> ViewingProfileV2? {
        if let activeId,
           let match = profiles.first(where: { $0.id == activeId }) {
            return match
        }
        return profiles.sorted { $0.createdAt < $1.createdAt }.first
    }

    /// The profile's settings, decoded from its
    /// settingsJSON. "" (or anything undecodable) means
    /// the app's defaults — a profile that has never
    /// saved anything changes nothing.
    static func settings(of profile: ViewingProfileV2?) -> ProfileSettings {
        guard let profile, !profile.settingsJSON.isEmpty,
              let data = profile.settingsJSON.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(ProfileSettings.self, from: data)
        else { return ProfileSettings() }
        return decoded
    }

    /// Whether one playlist is switched on for a profile:
    /// the profile's map wins, else the playlist's own
    /// isEnabled. Nil profile means "no profiles yet" —
    /// fall back to the playlist's own switch.
    static func isPlaylistEnabled(
        _ playlist: PlaylistV2,
        profile: ViewingProfileV2?
    ) -> Bool {
        // One rule for every read (SourceEnablementV2): an
        // explicit switch wins, a legacy row reads the
        // row, a new source is its adder's alone.
        return SourceEnablementV2.isEnabled(
            explicit: profile.map { settings(of: $0).sourceEnabled[playlist.slug] } ?? nil,
            rowEnabled: playlist.isEnabled,
            addedByProfileId: playlist.addedByProfileId,
            profileId: profile?.id)
    }
}
