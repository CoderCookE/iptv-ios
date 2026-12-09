// tvOS: iPhone / iPad-only for now — compiled out on tvOS (see
// iptv-tv/ and the "Apple TV" section of README.md). The tvOS
// target shares this folder's sources, so this file must not pull
// iOS-only UI into it: share sheet, WKWebView, UIKit-only calls.
// Apple TV gets its own UI in iptv-tv/ instead.
#if os(iOS)
// OnDemandView.swift
//
// On Demand — Checkpoint 4: the unified catalog, genre rails
// fixed in the rails checkpoint.
//
// Films are parsed from the user's own VOD playlists (see
// VodParser) and stored locally, so the tab loads without
// re-downloading. The same title in several sources is one card,
// MP4 preferred. The view is rails plus a full alphabetical list:
// Continue Watching from the stored VodResume rows, one rail per
// genre, then All titles. Search collapses the rails into one flat
// grid of matches.
//
// Genre rails are the web app's twelve — Action, Adventure,
// Animation, Comedy, Crime, Documentary, Drama, Family, Horror,
// Romance, Sci-Fi, Thriller — in that order. A film lands in a
// rail from its own genre data: TMDB genres when the film has been
// enriched (see enrichGenres), else its playlist group label when
// the label literally names a genre. A generic group like "Movies"
// maps to no genre, so no genre is ever invented; a film with no
// known genre appears in All titles, just in no rail. Each rail
// has a View all opening the full alphabetical list for that genre.
// When no film has a genre yet, the rails section says so plainly
// instead of silently showing nothing.
//
// Toggles, all persisted in Settings and honoured here:
// - On Demand sources (Settings → On Demand sources): a film
//   counts only while at least one of its sources belongs to a
//   switched-on source — a VOD playlist or an Archive / API
//   source (its id is the source id on the film's sources). A
//   source switched off drops its titles from the grid, rails,
//   search, Continue Watching, and counts, and the player no
//   longer tries its files; switching it back on restores them,
//   because the stored films are kept while it is off.
// The view is rails plus a full alphabetical list: Continue
// Watching from the stored VodResume rows, For you (suggestions
// built from what is in Continue Watching), Trending (TMDB
// trending for the week), one rail per genre, then All titles.
// A Trending / For you rail with no data says why plainly
// instead of silently missing; both need a TMDB key, and a rail
// turned off in Settings never fetches TMDB data.
// - One toggle per section / rail (Settings → On Demand):
//   Continue Watching, YouTube & Vimeo, Newly added, Highest
//   rated, each genre rail (under a Show genre rails master),
//   each TMDB curated list (under the Show TMDB curated rails
//   master), and each decade rail (under the Show decade rails
//   master). A hidden rail is not rendered, and a hidden TMDB
//   rail is not fetched — loadCurated only fetches the lists
//   still switched on, and genre enrichment skips entirely when
//   every genre rail is hidden (it still primes provider
//   categories, which Settings → Watch providers needs).
// - Local only: only titles the native player can decode (MP4 /
//   HLS / MOV) — WEBM/OGV need a transcode this build doesn't do.
// - Hide WEBM-only: hide titles whose only source is WEBM/OGV.
// - Hide titles with no playable source: hide titles with no
//   video file at all (ingest already excludes those, so this is a
//   safety net).
// - Show adult playlists (Settings → Guide): hides the Adult group
//   when off, as in the Guide.
//
// Nothing is faked: a title with no poster shows a film icon, a
// WEBM-only title is badged "WEBM · MAY NOT PLAY ON iPHONE" before
// anyone taps Play, and a title with no playable source is badged
// "No playable source" instead of getting a Play button.
//
// Mini-player: dismissing the full film player minimizes to a
// slim pinned bar at the bottom of the catalog (see
// MiniPlayerView.swift) — title, play/pause, Stop, tap to reopen
// the sheet. It reads the shared VodPlayerViewModel, so it is the
// same session, not a second player. The bar hides on scroll down
// and returns on scroll up, inside a fixed-height slot so the
// catalog never jumps (the web app's collapsing-header lesson).

import SwiftUI
import SwiftData

/// The resume element of OnDemandView's derivedKey — a
/// STABLE signature of the Continue Watching set: the
/// newest resume's key plus the sorted set of resume keys.
///
/// Why not the newest resume's `updatedAt`, which is what
/// used to sit here: VodPlayerViewModel.saveResume stamps
/// `updatedAt = Date()` about once a second while a film
/// plays, and once more at stop(). As a derivedKey input
/// that volatile timestamp did two kinds of damage:
///
///  - `.task(id: derivedKey)` restarted on every tick, so
///    rebuildDerived ran its full-catalog pass up to once
///    a second for as long as anything played (the 2-second
///    debounce only applies while a load is running) —
///    sustained main-thread work behind the catalog, worst
///    right after closing the player.
///  - The appearance gate keys on the same derivedKey, and
///    a sheet dismissal is an appearance (see
///    AppearanceLoadGate.swift): after any playback the
///    gate's key was always stale, so closing a film
///    detail re-ran the WHOLE appearance load — backfill,
///    catalog check, and all four TMDB rail loads — which
///    is the spike and the rail spinners on modal dismiss.
///
/// This signature changes only when the resume SET
/// changes (a first play adds a row; finishing a film or
/// removing it from Continue Watching deletes one) or a
/// DIFFERENT film becomes the newest — each exactly once
/// per watch session, never per position tick. That is
/// also all the derived catalog needs: its Continue
/// Watching entries hold the live VodResume rows, so a
/// film's progress and the rail's order read current
/// values without a rebuild.
/// The two keys the derived catalog is guarded by (see
/// OnDemandView.rebuildDerived / applySearch):
///
///  - `catalog` — every input the derived catalog itself
///    (visible list, Continue Watching, the rails) is built
///    from. Deliberately WITHOUT the search text.
///  - `full` — the catalog key plus the search text: the
///    identity of the derived data as a whole, still what
///    `.task(id:)` and the appearance gate key on.
///
/// Why two: searchText used to be an element of the single
/// derivedKey, so every keystroke changed the key and
/// rebuildDerived rebuilt EVERYTHING — the visible pass,
/// Continue Watching, the genre/decade/curated rails — on
/// the main actor, though the text can only change which
/// visible films the search list shows. With the split, a
/// keystroke changes only `full`; the catalog rebuild
/// no-ops on its unchanged key, and applySearch re-filters
/// the visible list — one pass, no rails. A catalog change
/// changes both keys, so the search is always reapplied to
/// the new visible list. Pure value building, so the
/// relationships are testable without the view.
struct OnDemandDerivedKeys: Equatable {
    let catalog: String
    let full: String

    static func build(
        filmsCount: Int, resumesCount: Int, importedCount: Int,
        resumeSignature: String, mode: String, searchText: String,
        adultVisible: Bool, hideUnplayable: Bool, hideWebmOnly: Bool,
        localOnly: Bool, sourceSignature: String,
        trendingCount: Int, trendingIdSum: Int,
        curatedSignature: String, epoch: Int
    ) -> OnDemandDerivedKeys {
        let catalog = [
            "\(filmsCount)", "\(resumesCount)", "\(importedCount)",
            resumeSignature, mode,
            adultVisible ? "1" : "0", hideUnplayable ? "1" : "0",
            hideWebmOnly ? "1" : "0", localOnly ? "1" : "0",
            sourceSignature,
            "\(trendingCount)", "\(trendingIdSum)",
            curatedSignature, "\(epoch)"
        ].joined(separator: "|")
        return OnDemandDerivedKeys(
            catalog: catalog, full: catalog + "|q|" + searchText)
    }
}

enum OnDemandResumeSignature {
    static func value(newestFirstKeys: [String]) -> String {
        let newest = newestFirstKeys.first ?? ""
        let all = newestFirstKeys.sorted().joined(separator: ",")
        return "\(newest)#\(all)"
    }
}

/// A plain-value snapshot of one held film, for the derived
/// catalog (see OnDemandView.rebuildDerived). Built ONCE per
/// film per catalog load, alongside the films array itself
/// (pageInCatalog), so a rebuild never touches a live @Model:
/// the Dec 8 Time Profiler export priced rebuildDerived at
/// 2,672ms of main thread in a 38s run, and the cost was
/// per-film, per-rebuild model work — faulting, the
/// string-matching mediaKind getter, a genres decode and a
/// sources decode for every film, every time. Everything a
/// rebuild needs is captured here exactly once: the kind
/// (the model's STORED kind — see VodFilm.kindStored), the
/// decoded genres, and the decoded-source facts the
/// playback toggles test, so the toggles never decode per
/// rebuild either. The one in-place mutation after load —
/// enrichment writing a film's genres — refreshes that
/// film's snapshot in applyEnrichedGenres.
struct DerivedFilmValue {
    let key: String
    let title: String
    let year: Int
    let group: String
    var genres: [String]
    let mediaKind: String
    let isPlayableStored: Bool
    let sourcesJSON: String
    let fileURL: String
    /// Decoded-source facts, from the one decode at
    /// snapshot time.
    let sourcesEmpty: Bool
    let allWebmOrOgv: Bool
    let hasPlayableSource: Bool

    init(_ film: VodFilm) {
        key = film.key
        title = film.title
        year = film.year
        group = film.group
        genres = film.genres
        mediaKind = film.mediaKind
        isPlayableStored = film.isPlayableStored
        sourcesJSON = film.sourcesJSON
        fileURL = film.fileURL
        let sources = film.sources
        sourcesEmpty = sources.isEmpty
        allWebmOrOgv = !sources.isEmpty && sources.allSatisfy { ["webm", "ogv"].contains($0.format) }
        hasPlayableSource = sources.contains { $0.isPlayableInApp }
    }

    /// The model's stored-string slug check, run over the
    /// snapshot's own strings — same body as
    /// VodFilm.hasSourceFromAnySlug, no model access.
    func hasSourceFromAnySlug(_ slugs: Set<String>) -> Bool {
        if sourcesJSON.isEmpty { return !fileURL.isEmpty }
        if sourcesJSON.contains("\"playlistSlug\":\"\"") { return true }
        return slugs.contains { sourcesJSON.contains("\"playlistSlug\":\"\($0)\"") }
    }
}

/// Rail stability for one tab visit (Eric, Dec 8: rail
/// contents changed under him while he was looking at them —
/// items appearing, swapping, reshuffling as catalog pages
/// landed, enrichment batches applied, TMDB lists arrived).
///
/// The rule: once a rail is on screen, its composition (item
/// set and order) is stable until a natural boundary. A
/// rebuild may replace the rails only when:
///   - the visit key changed (the film-load filter
///     signature: sources, mode, toggles — a filter change
///     is a boundary the user caused), or
///   - a load SEQUENCE is in progress — the appearance
///     gate's reload, pull-to-refresh (refreshAll), or the
///     missing-sources load: the boundaries at which new
///     composition is expected.
/// Every other rebuild (a deferred enrichment batch landing,
/// a TMDB list arriving outside a sequence, a resume-driven
/// rebuild) keeps the on-screen rails exactly as they are.
/// NOT frozen, by design: the visible film list itself (the
/// A–Z grid and search read it), and Continue Watching —
/// the one rail that must update when the user comes back
/// from watching something. Posters still load
/// asynchronously inside a frozen rail; only the item set
/// and order are pinned.
struct RailFreeze: Equatable {
    private(set) var appliedKey: String?
    private(set) var inSequence = false

    mutating func beginSequence() { inSequence = true }
    mutating func endSequence() { inSequence = false }

    /// Whether a rebuild under `visitKey` may replace the
    /// rails; records the application when it may.
    mutating func shouldApplyRails(visitKey: String) -> Bool {
        if inSequence || appliedKey != visitKey {
            appliedKey = visitKey
            return true
        }
        return false
    }
}

struct OnDemandView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \UserPlaylist.createdAt) private var playlists: [UserPlaylist]
    @Query(sort: \OnDemandSource.createdAt) private var archiveSources: [OnDemandSource]
    @Query(sort: \ViewingProfile.createdAt) private var profiles: [ViewingProfile]
    /// The film catalog, loaded in pages by loadFilmCatalog
    /// (see FilmCatalog.swift) — no longer an @Query: the query
    /// materialised every stored film on the main context when
    /// this tab's body first evaluated. The derived-catalog
    /// rebuild reads this array exactly as it read the query's.
    @State private var films: [VodFilm] = []
    /// Value snapshots of the held catalog, parallel to
    /// `films` (see DerivedFilmValue): rebuildDerived runs
    /// over these, never over the live models.
    @State private var derivedValues: [DerivedFilmValue] = []
    /// The held films by key, built alongside the snapshots
    /// at load — rebuildDerived used to rebuild this
    /// dictionary from `films` on EVERY rebuild.
    @State private var filmByKey: [String: VodFilm] = [:]
    /// Snapshot position by key, so enrichment can refresh
    /// exactly the snapshots of the films it wrote genres to.
    @State private var derivedIndexByKey: [String: Int] = [:]
    /// True while the paged catalog load is running (the
    /// derived rebuild debounces while it is set).
    @State private var isCatalogLoading = false
    /// True once a full catalog pass has completed; a source
    /// change or a finished refresh resets it so the catalog
    /// is re-paged (rows may have been deleted in Settings —
    /// a held @State array would otherwise keep dead objects).
    @State private var catalogLoaded = false
    /// True once the tab's FIRST catalog chunk and the first
    /// derived rebuild over it have both landed. Until then
    /// the tab shows its first-load state ("Loading your
    /// library…"), never the empty state: the empty state may
    /// only appear when a load has completed and the result
    /// is genuinely empty. Set inside loadFilmCatalog (see
    /// completeFirstBuild) — later loads and reloads never
    /// reset it, so tab switches keep showing cached content.
    @State private var hasCompletedFirstBuild = false
    /// Films the current catalog load counted as toggle-hidden
    /// while paging (see FilmLoadFilter.isToggleHidden). The
    /// hidden films are never held, so rebuildDerived can no
    /// longer count them itself; it adds this to its own pass
    /// count for the "N titles hidden by filters" note.
    @State private var loadToggleHiddenCount = 0
    /// The FilmLoadFilter signature the held catalog was
    /// loaded under. A Settings change (sources, mode, any
    /// toggle) moves the signature, and the catalog is stale
    /// until it has been re-paged under the new one (see
    /// loadFilmCatalog's signature loop).
    @State private var loadedFilterSignature: String?
    @Query(sort: \VodResume.updatedAt, order: .reverse) private var resumes: [VodResume]
    @Query(sort: \ImportedVideo.importedAt) private var importedVideos: [ImportedVideo]

    @AppStorage(AppSettingsKey.moviesOrTV) private var moviesOrTV: String = "movies"
    @AppStorage(AppSettingsKey.localOnly) private var localOnly: Bool = false
    @AppStorage(AppSettingsKey.hideWebmOnly) private var hideWebmOnly: Bool = false
    @AppStorage(AppSettingsKey.hideUnplayable) private var hideUnplayable: Bool = true
    @AppStorage(AppSettingsKey.adultVisible) private var adultVisible: Bool = false

    @State private var searchText: String = ""
    @State private var isLoading: Bool = false
    @State private var loadError: String?
    /// The result of the last pull-to-refresh, e.g. "Free Movies:
    /// 4 added, 1 updated, 0 removed" — or "918 loaded" on a
    /// source's first load. Shown under the progress banner until
    /// the next refresh.
    @State private var refreshMessage: String?
    /// Progress of a playlist refresh in flight, for the banner
    /// under the top controls: phase + counts, so a large Xtream
    /// refresh shows it is working instead of a frozen list.
    /// Shared with the Guide (see PlaylistRefreshStatus): the
    /// refresh runs in its own job, not in this view, so its
    /// progress must survive a tab switch — a refresh started
    /// here keeps showing (and stays cancellable) after the user
    /// leaves On Demand, and a refresh started on the other tab
    /// shows here too. Nil when no VOD playlist is refreshing.
    @StateObject private var refreshStatus = PlaylistRefreshStatus.shared
    /// Dedupe-pass completions that changed the store (see
    /// FilmDedupeCompletion): observed below, because the
    /// pass landing is a catalog change this tab must pick
    /// up — it holds its catalog in @State, paged before the
    /// post-entry pass finished, so without this the merged
    /// duplicates stayed on screen for the whole visit.
    @StateObject private var dedupeCompletion = FilmDedupeCompletion.shared
    private var refreshProgress: PlaylistLoader.PlaylistRefreshProgress? {
        refreshStatus.progress(for: enabledVodPlaylists.map(\.slug))
    }
    /// The refresh job in flight, so the banner's Cancel button
    /// can stop it (see refreshAll / loadMissingFilms): a refresh
    /// that cannot be interrupted was what froze the app.
    /// `refreshGeneration` guards the cleanup — a newer run's
    /// handle is never cleared by an older run finishing.
    @State private var refreshTask: Task<Void, Never>?
    @State private var refreshGeneration = 0
    /// A missing-titles load is already running (see
    /// loadMissingFilms): without this guard two Load taps would
    /// re-fetch every missing source twice.
    @State private var isLoadingMissing: Bool = false
    /// Set when the user dismisses the "sources not loaded yet"
    /// offer for this visit (see missingLoadBar). The offer comes
    /// back on the next launch if the load is still missing.
    @State private var missingLoadDismissed = false
    /// True when an enabled VOD playlist or Archive / API source
    /// has never finished loading — its first load was never run,
    /// or was interrupted (the app was killed or crashed mid-load,
    /// so lastFetchedAt stayed nil). Such sources are NOT
    /// auto-loaded when the tab opens any more; the tab shows
    /// what is already stored and offers the load (see
    /// missingLoadBar) — the same pattern the Guide uses.
    private var hasUnloadedSources: Bool {
        enabledVodPlaylists.contains { $0.lastFetchedAt == nil }
            || enabledArchiveSources.contains { $0.lastFetchedAt == nil }
    }
    @State private var selectedFilm: VodFilm?
    @State private var selectedImportedVideo: ImportedVideo?
    @State private var playingImportedVideo: ImportedVideo?
    /// The shared film player (ContentView owns it): On Demand's
    /// mini-player reads this same view model, so the bar and the
    /// full player sheet are two views of one session.
    @EnvironmentObject private var vodPlayerViewModel: VodPlayerViewModel
    /// Appearance gate for the tab's load task (see
    /// AppearanceLoadGate.swift): cached state wins on tab
    /// switches; loads run on first appearance and on
    /// data-version (derivedKey) changes only.
    @State private var appearanceGate = AppearanceLoadGate()
    /// The launch preload (see AppPreload.swift), warmed behind
    /// the profile picker. The catalog load takes its first
    /// page when one has landed; otherwise it pages as before.
    @EnvironmentObject private var preload: AppPreload
    /// Whether the mini-player is collapsed (hidden) after a
    /// scroll down; a scroll up brings it back. Written from the
    /// catalog scroll offset (see catalogScroll).
    @State private var miniPlayerCollapsed = false
    /// Last vertical scroll offset, for the collapse direction.
    /// Last scroll offset for the mini-player collapse, held
    /// in a reference box (the Guide's ScrollOffsetBox
    /// pattern): the scroll handler writes it EVERY scroll
    /// tick, and as plain @State each write invalidated the
    /// tab's body mid-scroll even when nothing else changed.
    /// The collapse binding itself is written only on change
    /// (MiniPlayerScrollCollapse.update), so the box is the
    /// only per-tick write left — and it is not view state.
    @State private var scrollOffsetBox = ScrollOffsetBox()
    /// The film whose full player sheet the mini-player reopens.
    /// Set from the playing session's key, so tapping the bar
    /// reopens the same film without restarting it.
    @State private var reopenPlayerFilm: VodFilm?
    /// The genre rail whose View all sheet is open, if any.
    @State private var selectedGenreRail: GenreRail?
    /// Whether the Continue Watching View all sheet is open.
    @State private var showAllContinueWatching = false
    /// Genre enrichment (TMDB) in progress, and which films
    /// enrichment has already tried — keyed by film, held
    /// across catalog reloads, so a reload under a new filter
    /// signature never restarts enrichment from zero (see
    /// TmdbEnrichment.swift).
    @State private var isEnrichingGenres = false
    @State private var enrichmentAttempts = EnrichmentAttempts()
    /// The catalog state (filter signature + film count) the
    /// automatic post-entry enrichment pass last ran for —
    /// the pass runs once per state, after the first build
    /// (see EnrichmentGate).
    @State private var enrichmentAutoRanKey: String?
    /// Provider-category priming (TMDB) in progress — its
    /// attempts live in enrichmentAttempts too.
    @State private var isPrimingProviders = false
    /// The launch preload's TMDB warm result, taken with the
    /// warmed film slice (see AppPreload.takeTmdbWarm):
    /// cache-only rail data for this tab's mode, consumed by
    /// loadTrending / loadCurated instead of re-reading the
    /// same cache through the service. Nil when the preload
    /// was not adopted — the normal paths run.
    @State private var warmedTmdb: TmdbWarmResult?
    @AppStorage(AppSettingsKey.showTrending) private var showTrending: Bool = true
    @AppStorage(AppSettingsKey.showSuggestions) private var showSuggestions: Bool = true
    @AppStorage(AppSettingsKey.showFeatured) private var showFeatured: Bool = true
    @AppStorage(AppSettingsKey.showCuratedRails) private var showCuratedRails: Bool = true
    @AppStorage(AppSettingsKey.showDecadeRails) private var showDecadeRails: Bool = true
    /// One toggle per section / rail (Settings → On Demand), all
    /// default on. The three hidden-rail sets hold the ids
    /// switched off in each family (see HiddenRailSet): genre
    /// names, curated-list rawValues, decade labels.
    @AppStorage(AppSettingsKey.showContinueWatching) private var showContinueWatching: Bool = true
    @AppStorage(AppSettingsKey.showImportedVideos) private var showImportedVideos: Bool = true
    @AppStorage(AppSettingsKey.showNewlyAdded) private var showNewlyAdded: Bool = true
    @AppStorage(AppSettingsKey.showHighestRated) private var showHighestRated: Bool = true
    @AppStorage(AppSettingsKey.showGenreRails) private var showGenreRails: Bool = true
    @AppStorage(AppSettingsKey.hiddenGenreRails) private var hiddenGenreRailsRaw: String = ""
    @AppStorage(AppSettingsKey.hiddenCuratedRails) private var hiddenCuratedRailsRaw: String = ""
    @AppStorage(AppSettingsKey.hiddenDecadeRails) private var hiddenDecadeRailsRaw: String = ""
    /// Featured today, JSON-encoded snapshot (see
    /// FeaturedSnapshot): the pick is chosen once per day and
    /// survives reloads, so the hero never churns while its pool
    /// is still loading.
    @AppStorage(AppSettingsKey.featuredToday) private var featuredTodayRaw: String = ""
    /// Today's featured pick, loaded from the snapshot or picked
    /// fresh by loadFeatured().
    @State private var featured: FeaturedSnapshot?
    /// One shuffle seed per visit: rails mix library and TMDB
    /// titles in an order that is stable within a visit and
    /// different on the next visit. Sorting by a hash of
    /// (seed, rail, title key) makes the order depend only on the
    /// seed and the set of titles, so it cannot churn while data
    /// is still arriving (the web app's SESSION_SEED).
    @State private var railShuffleSeed: Int = Int.random(in: 0...Int.max)
    /// TMDB curated lists for the Movies/TV mode in force, keyed
    /// by list raw value (see TmdbService.TmdbCuratedList).
    @State private var curatedTitles: [String: [TmdbTitle]] = [:]
    @State private var isLoadingCurated = false
    @State private var curatedError: String?
    /// TMDB trending for the week, for the Movies/TV mode in force.
    @State private var trendingTitles: [TmdbTitle] = []
    @State private var isLoadingTrending = false
    /// Why Trending is empty when a key is saved, if known.
    @State private var trendingError: String?
    /// For you suggestions, built from Continue Watching (see
    /// loadSuggestions). Empty until the first load runs.
    @State private var suggestionItems: [TmdbRailItem] = []
    @State private var isLoadingSuggestions = false
    /// TMDB recommendations skipped while building For you because
    /// "Hide titles with no playable source" is on and they have
    /// no library film — so the empty note can say the toggle is
    /// the reason, instead of "nothing to suggest yet".
    @State private var suggestionsHiddenByFilter = 0
    /// The derived catalog, cached (see rebuildDerived): the
    /// visible films and every rail built from them, computed
    /// once per data / filter change instead of on every body
    /// evaluation. The properties the body reads — visibleFilms,
    /// searchedFilms, continueWatching, genreRails, decadeRails,
    /// newlyAddedRail, highestRatedRail, trendingItems,
    /// curatedItems — are plain reads of these, so a body pass
    /// costs nothing over the catalog no matter what triggered
    /// it. All start empty: the first build runs in a .task
    /// after the tab is on screen (see bodyWithTasks), never
    /// inside the first body evaluation — Instruments showed the
    /// old per-evaluation computation pegging the main thread
    /// from the moment the tab opened.
    @State private var derivedVisibleFilms: [VodFilm] = []
    @State private var derivedFilterHiddenCount = 0
    @State private var derivedSearchedFilms: [VodFilm] = []
    @State private var derivedContinueWatching: [ContinueWatchingEntry] = []
    @State private var derivedGenreRails: [GenreRail] = []
    @State private var derivedDecadeRails: [GenreRail] = []
    @State private var derivedNewlyAddedRail: GenreRail?
    @State private var derivedHighestRatedRail: GenreRail?
    @State private var derivedTrendingItems: [TmdbRailItem] = []
    @State private var derivedCuratedItems: [String: [TmdbRailItem]] = [:]
    /// The catalogKey the derived catalog was built for (see
    /// OnDemandDerivedKeys). rebuildDerived is a no-op while
    /// it is unchanged, so the loaders that read the cache can
    /// call it first to be sure they are reading current data.
    @State private var lastDerivedKey = ""
    /// The full derivedKey the search list was last filtered
    /// for (see applySearch) — the search-side twin of
    /// lastDerivedKey.
    @State private var lastSearchKey = ""
    /// Rail stability for this tab visit (see RailFreeze):
    /// the frozen rail groups in rebuildDerived are replaced
    /// only at a boundary.
    @State private var railFreeze = RailFreeze()
    /// Bumped when film rows change in place without any count
    /// changing — genre enrichment writing genres onto stored
    /// films, a refresh updating rows in place — so the cache
    /// rebuilds (the Guide's refreshEpoch, same idea). Part of
    /// derivedKey.
    @State private var derivedEpoch = 0
    /// The Trending / For you rail whose View all sheet is open.
    @State private var selectedTmdbRail: TmdbRail?
    /// A TMDB title with no library match, whose details sheet
    /// is open (a library match opens FilmDetailView instead).
    @State private var selectedTmdbTitle: TmdbRailItem?

    /// The active profile: profiles share the playlists, a profile
    /// only decides which sources are switched on for it.
    private var activeProfile: ViewingProfile? {
        ProfileStore.activeProfile(profiles: profiles)
    }

    private var enabledVodPlaylists: [UserPlaylist] {
        playlists.filter { ProfileStore.isPlaylistEnabled($0, profile: activeProfile) && $0.kind.isVod }
    }

    /// Archive / API On Demand sources switched on for the active
    /// profile (their ids live in the same per-source map).
    private var enabledArchiveSources: [OnDemandSource] {
        archiveSources.filter {
            ProfileStore.isSourceEnabled(id: $0.id, fallback: $0.isEnabled, profile: activeProfile)
        }
    }

    /// Every VOD playlist added, on or off — for telling "none
    /// added yet" apart from "all switched off".
    private var vodPlaylists: [UserPlaylist] {
        playlists.filter { $0.kind.isVod }
    }

    /// Whether any On Demand source exists at all, M3U playlist
    /// or Archive / API source.
    private var hasAnySource: Bool {
        !vodPlaylists.isEmpty || !archiveSources.isEmpty
    }

    /// Whether any On Demand source is switched on.
    private var hasEnabledSource: Bool {
        !enabledVodPlaylists.isEmpty || !enabledArchiveSources.isEmpty
    }

    /// Ids of the On Demand sources switched on: VOD playlist
    /// slugs plus Archive / API source ids. A film counts only
    /// while at least one of its sources belongs to one of these.
    /// Sources with no slug are rows stored before per-source
    /// slugs existed; there is no source to check them against, so
    /// they stay visible.
    private var enabledSourceIds: Set<String> {
        Set(enabledVodPlaylists.map(\.slug)).union(enabledArchiveSources.map(\.id))
    }

    /// The Settings state the catalog load applies up front
    /// (see FilmLoadFilter): this tab's enabled sources, the
    /// Movies/TV mode and the four toggles, as one value with
    /// a signature. Built from the same inputs the launch
    /// preload's FilmPreloadBuilder reads, so the warmed slice
    /// and this tab's load carry the same signature and the
    /// slice is adopted. Search is not part of it — search
    /// stays a view over the loaded catalog.
    private var filmLoadFilter: FilmLoadFilter {
        FilmLoadFilter(
            sourceIds: enabledSourceIds,
            mode: moviesOrTV,
            localOnly: localOnly,
            hideWebmOnly: hideWebmOnly,
            hideUnplayable: hideUnplayable,
            adultVisible: adultVisible)
    }

    /// What the derived cache is built from. Cheap to compute
    /// (counts, a stable signature of the resume set — see
    /// OnDemandResumeSignature for why it is NOT the newest
    /// resume's timestamp — the filter signature, id sums
    /// over the small TMDB lists, a rebuild counter) so
    /// evaluating it per body run costs nothing; the expensive
    /// rebuild only runs when it changes, via .task(id:) (see
    /// bodyWithTasks) or a loader calling rebuildDerived first.
    private var derivedKeys: OnDemandDerivedKeys {
        let curatedSignature = curatedTitles.keys.sorted()
            .map { key in "\(key):\(curatedTitles[key]?.count ?? 0):\(curatedTitles[key]?.reduce(0) { $0 &+ $1.id } ?? 0)" }
            .joined(separator: ",")
        return OnDemandDerivedKeys.build(
            filmsCount: films.count, resumesCount: resumes.count,
            importedCount: importedVideos.count,
            resumeSignature: OnDemandResumeSignature.value(newestFirstKeys: resumes.map(\.key)),
            mode: moviesOrTV, searchText: searchText,
            adultVisible: adultVisible, hideUnplayable: hideUnplayable,
            hideWebmOnly: hideWebmOnly, localOnly: localOnly,
            sourceSignature: enabledSourceIds.sorted().joined(separator: ","),
            trendingCount: trendingTitles.count,
            trendingIdSum: trendingTitles.reduce(0) { $0 &+ $1.id },
            curatedSignature: curatedSignature,
            epoch: derivedEpoch)
    }

    /// The catalog key alone (see OnDemandDerivedKeys):
    /// rebuildDerived guards on this, so a search keystroke —
    /// which changes only the full key — never rebuilds the
    /// catalog or its rails.
    private var catalogKey: String { derivedKeys.catalog }

    /// The full key: `.task(id:)` and the appearance gate key
    /// on it, exactly as before the split, so any input change
    /// (search included) still re-enters those paths — where
    /// the guards inside decide what actually rebuilds.
    private var derivedKey: String { derivedKeys.full }

    /// Films that survive the mode and the toggles, before
    /// search — the cached list (see rebuildDerived).
    private var visibleFilms: [VodFilm] { derivedVisibleFilms }

    /// Rebuild the derived catalog from the current @Query data
    /// and filters, once per catalogKey change (the search
    /// text is NOT one of its inputs — see applySearch). It runs on the
    /// main actor — the @Model rows it reads live on the main
    /// context — but never inside a body evaluation: the first
    /// build runs in the .task in bodyWithTasks, after the tab
    /// is on screen (the tab shows its empty state for that
    /// first moment), later builds run in the .task(id:
    /// derivedKey), and the loaders that read the cache
    /// (loadFeatured, loadSuggestions) call it first, where the
    /// key guard makes it a no-op when the cache is current.
    ///
    /// One pass over the catalog produces the visible list and
    /// the toggle-hidden count together; everything else is
    /// built from that one local array. These used to be
    /// computed properties — visibleFilms, filterHiddenCount,
    /// searchedFilms, continueWatching, genreRails, decadeRails,
    /// newlyAddedRail, highestRatedRail, trendingItems,
    /// curatedItems — re-run on EVERY body evaluation, several
    /// of them re-running the whole visible-films filter each,
    /// so a single body pass over a tens-of-thousands-film
    /// catalog cost many full passes, and any state change at
    /// all (a scroll-collapse write, a progress tick, a TMDB
    /// load finishing) paid it again. That per-evaluation cost
    /// is what Instruments showed pegging the main thread from
    /// the moment the tab opened.
    ///
    /// The source/playable checks are answered from the stored
    /// sourcesJSON string where they can be (see
    /// VodFilm.hasSourceFromAnySlug / hasStoredPlayableSource):
    /// `sources` creates a fresh JSONDecoder per access, so the
    /// two checks that genuinely need the decoded sources
    /// (WEBM-only, Local only) decode at most once per film per
    /// rebuild, and only when their toggle is on.
    private func rebuildDerived() {
        let key = catalogKey
        guard key != lastDerivedKey else { return }
        lastDerivedKey = key
        // Pass 1: the visible list and the toggle-hidden count
        // in a single loop — a film that passes the mode,
        // source and adult checks but fails a playback toggle
        // is counted hidden instead of appended. The old code
        // ran this same filter twice per body evaluation (once
        // as visibleFilms, once as filterHiddenCount).
        //
        // The pass runs over the VALUE SNAPSHOTS
        // (derivedValues — see DerivedFilmValue), never over
        // the live @Model objects: the Dec 8 Time Profiler
        // export priced this function at 2,672ms of main
        // thread in a 38s run, and the mechanism was the same
        // as the film detail's — per-film @Model faulting,
        // the string-matching mediaKind getter, a genres
        // decode and a sources decode per film, repeated on
        // EVERY rebuild. Over snapshots, a rebuild is plain
        // value work; the only model touch is mapping the
        // finished lists back through filmByKey (built once
        // per catalog load, not once per rebuild).
        let slugs = enabledSourceIds
        var visibleValues: [DerivedFilmValue] = []
        visibleValues.reserveCapacity(derivedValues.count)
        var hiddenCount = 0
        for value in derivedValues {
            guard value.mediaKind == moviesOrTV else { continue }
            guard value.hasSourceFromAnySlug(slugs) else { continue }
            if !adultVisible, value.group == "Adult" { continue }
            var hidden = false
            if hideUnplayable, !value.isPlayableStored { hidden = true }
            if hideWebmOnly, !value.sourcesEmpty, value.allWebmOrOgv { hidden = true }
            if localOnly, !value.hasPlayableSource { hidden = true }
            if hidden { hiddenCount += 1 } else { visibleValues.append(value) }
        }
        let visible = visibleValues.compactMap { filmByKey[$0.key] }
        derivedVisibleFilms = visible
        // The held catalog was already filtered at load time,
        // so this pass's own hidden count covers only films
        // whose projection changed under it; the load counted
        // the rest as it paged (see loadToggleHiddenCount).
        derivedFilterHiddenCount = loadToggleHiddenCount + hiddenCount
        // Search is NOT applied here: it is the one derived
        // list the search text can change, so it is rebuilt
        // separately (see applySearch) — a keystroke must not
        // pay for this whole pass plus every rail below.
        // Continue Watching: resume rows whose film is visible,
        // or whose imported video still exists, newest first
        // (resumes is already sorted newest first).
        let visibleKeys = Set(visibleValues.map(\.key))
        let videos = Dictionary(uniqueKeysWithValues: importedVideos.map { ($0.key, $0) })
        derivedContinueWatching = resumes.compactMap { resume in
            if visibleKeys.contains(resume.key), let film = filmByKey[resume.key] {
                return ContinueWatchingEntry(key: resume.key, film: film, video: nil, resume: resume)
            }
            if let video = videos[resume.key] {
                return ContinueWatchingEntry(key: resume.key, film: nil, video: video, resume: resume)
            }
            return nil
        }
        // The rail groups are FROZEN between boundaries (see
        // RailFreeze): a rebuild triggered by a background
        // arrival — an enrichment batch, a TMDB list landing
        // outside a load sequence — must not reorder or
        // insert into rails already on screen. The visible
        // list and Continue Watching (both assigned above,
        // outside this freeze) always update: Continue
        // Watching is the named exception — it must reflect
        // what was just watched.
        if railFreeze.shouldApplyRails(visitKey: filmLoadFilter.signature) {
            // The visible films by key, built once per rebuild
            // for the TMDB-item matching — the old railItem
            // did a LINEAR first(where:) over the visible
            // list per TMDB title, recomputing mergeKey (a
            // string scan) for every film on every title.
            let visibleByKey = Dictionary(uniqueKeysWithValues:
                visibleValues.compactMap { value in
                    filmByKey[value.key].map { (value.key, $0) }
                })
            derivedGenreRails = buildGenreRails(from: visibleValues)
            derivedDecadeRails = buildDecadeRails(from: visibleValues)
            derivedNewlyAddedRail = buildNewlyAddedRail(from: visibleValues)
            derivedHighestRatedRail = buildHighestRatedRail(from: visibleValues)
            derivedTrendingItems = buildTrendingItems(from: visibleByKey)
            var curated: [String: [TmdbRailItem]] = [:]
            for list in curatedLists {
                curated[list.rawValue] = buildCuratedItems(for: list, from: visibleByKey)
            }
            derivedCuratedItems = curated
        }
    }

    /// Apply the search text on top of the cached visible
    /// list — the only derived list the text can change (see
    /// OnDemandDerivedKeys for why the keys are split).
    /// Guarded by the FULL key (catalog + text): a catalog
    /// rebuild changes the catalog half, so the current text
    /// is reapplied to the new visible list; a keystroke
    /// changes only the text half, so this one filter pass is
    /// the whole cost of typing. Same filter as the old
    /// in-rebuild search, same results.
    private func applySearch() {
        let key = derivedKey
        guard key != lastSearchKey else { return }
        lastSearchKey = key
        if searchText.isEmpty {
            derivedSearchedFilms = derivedVisibleFilms
        } else {
            derivedSearchedFilms = derivedVisibleFilms.filter {
                $0.title.localizedCaseInsensitiveContains(searchText)
            }
        }
    }

    /// The entry point the tasks and loaders call: rebuild
    /// the catalog if its inputs changed, then (re)apply the
    /// search on top. Either half no-ops when its key is
    /// current.
    private func refreshDerived() {
        rebuildDerived()
        applySearch()
    }

    /// Titles that exist in a switched-on source and match the
    /// Movies/TV mode, but are hidden by a playback toggle (Local
    /// only / Hide WEBM-only / Hide-no-playable-source). Shown as
    /// a plain note in the catalog, so a source that stores 918
    /// titles but shows ~263 in the grid (biskyt is mostly WEBM)
    /// does not read as titles missing.
    /// The cached count (see rebuildDerived, which produces it
    /// in the same single pass as the visible list).
    private var filterHiddenCount: Int { derivedFilterHiddenCount }

    private var activeFilterNames: [String] {
        var names: [String] = []
        if hideUnplayable { names.append("Hide titles with no playable source") }
        if hideWebmOnly { names.append("Hide WEBM-only") }
        if localOnly { names.append("Local only") }
        return names
    }

    /// The search filter, applied on top of the toggles — the
    /// cached list (see rebuildDerived).
    private var searchedFilms: [VodFilm] { derivedSearchedFilms }

    /// Continue Watching: resume rows whose film still exists and
    /// still passes the toggles, or whose imported video still
    /// exists, newest first. Imported videos share the films'
    /// VodResume rows (their keys are "yt|…" / "vimeo|…", films
    /// are "vod|…", so the two never collide) and the same rail —
    /// a video stopped halfway shows up here next to films, with
    /// the same progress and Resume. A row whose film was removed
    /// or whose video was removed is skipped, so a stale row never
    /// renders a dead card.
    /// The cached list (see rebuildDerived).
    private var continueWatching: [ContinueWatchingEntry] { derivedContinueWatching }

    /// One Continue Watching row: a library film or an imported
    /// video, never both. A struct (not a tuple) so the rail's
    /// ForEach has a stable, simple identity.
    private struct ContinueWatchingEntry: Identifiable {
        var id: String { key }
        let key: String
        let film: VodFilm?
        let video: ImportedVideo?
        let resume: VodResume
    }

    /// Genre rails: the web app's twelve genres in fixed order,
    /// each holding the visible films whose own genre data includes
    /// it. A film with several genres appears in several rails, as
    /// in the web app. Built from visibleFilms (mode + toggles
    /// applied, search not applied) so the rails show the full set.
    ///
    /// A film's genres are the TMDB genres stored on it when it
    /// has been enriched, else its playlist group label when the
    /// label literally names a genre (films stored before genres
    /// existed fall back the same way, so no re-import is needed).
    /// Two costs are paid once per film / once per group here, not
    /// repeatedly: `film.genres` decodes the stored genresJSON, so
    /// it is read into a local exactly once per film (the old
    /// helper read it twice — the isEmpty check and the return);
    /// and the group-label fallback runs a dozen-plus substring
    /// scans, so it is memoized per distinct label for this pass —
    /// labels repeat across the catalog, and this builder runs
    /// once per rebuild (see rebuildDerived).
    private func buildGenreRails(from visible: [DerivedFilmValue]) -> [GenreRail] {
        var buckets: [String: [DerivedFilmValue]] = [:]
        var groupGenres: [String: [String]] = [:]
        for value in visible {
            let stored = value.genres
            let genres: [String]
            if !stored.isEmpty {
                genres = stored
            } else if let cached = groupGenres[value.group] {
                genres = cached
            } else {
                let mapped = VodFilmGenres.genres(forGroup: value.group)
                groupGenres[value.group] = mapped
                genres = mapped
            }
            for genre in genres {
                buckets[genre, default: []].append(value)
            }
        }
        return VodFilmGenres.canonical.compactMap { genre in
            guard let values = buckets[genre], !values.isEmpty else { return nil }
            let films = values.sorted { $0.title < $1.title }.compactMap { filmByKey[$0.key] }
            return GenreRail(group: genre, films: films)
        }
    }

    /// The rails switched off in each family (see HiddenRailSet).
    private var hiddenGenreRails: Set<String> { HiddenRailSet.decode(hiddenGenreRailsRaw) }
    private var hiddenCuratedRails: Set<String> { HiddenRailSet.decode(hiddenCuratedRailsRaw) }
    private var hiddenDecadeRails: Set<String> { HiddenRailSet.decode(hiddenDecadeRailsRaw) }

    /// Whether no genre rail can show: the master is off, or
    /// every one of the twelve genres is switched off. The
    /// catalog uses this to tell "hidden on purpose" apart from
    /// "no film has a genre yet" — only the second earns the
    /// empty note, and only the second earns a TMDB fetch (see
    /// enrichGenres).
    private var genreRailsHiddenByToggle: Bool {
        !showGenreRails || VodFilmGenres.canonical.allSatisfy { hiddenGenreRails.contains($0) }
    }

    /// The cached genre rails (see rebuildDerived).
    private var genreRails: [GenreRail] { derivedGenreRails }

    /// Genre rails still switched on: the master, then one rail
    /// per genre not switched off.
    private var visibleGenreRails: [GenreRail] {
        guard showGenreRails else { return [] }
        let hidden = hiddenGenreRails
        return genreRails.filter { !hidden.contains($0.group) }
    }

    /// TMDB curated lists still switched on: the master, then one
    /// list per rawValue not switched off. loadCurated fetches
    /// only these, so a hidden list costs no network.
    private var visibleCuratedLists: [TmdbService.TmdbCuratedList] {
        guard showCuratedRails else { return [] }
        let hidden = hiddenCuratedRails
        return curatedLists.filter { !hidden.contains($0.rawValue) }
    }

    /// The cached decade rails (see rebuildDerived).
    private var decadeRails: [GenreRail] { derivedDecadeRails }

    /// Decade rails still switched on: the master, then one rail
    /// per decade label ("1990s") not switched off.
    private var visibleDecadeRails: [GenreRail] {
        guard showDecadeRails else { return [] }
        let hidden = hiddenDecadeRails
        return decadeRails.filter { !hidden.contains($0.group) }
    }

    /// Whether a TMDB key is saved — genre enrichment needs one.
    private var hasTmdbKey: Bool { KeychainHelper.tmdbAPIKey != nil }

    /// One genre rail. A struct (not a tuple) so the catalog's
    /// ForEach has a stable, simple identity.
    private struct GenreRail: Identifiable {
        var id: String { group }
        let group: String
        let films: [VodFilm]
    }

    /// Imported videos matching the search, if any.
    private var searchedImportedVideos: [ImportedVideo] {
        guard !searchText.isEmpty else { return importedVideos }
        return importedVideos.filter {
            $0.title.localizedCaseInsensitiveContains(searchText)
        }
    }

    private var isSearching: Bool { !searchText.isEmpty }

    var body: some View {
        // Split into staged sub-expressions so the type checker
        // sees each piece on its own (Xcode: "unable to type-check
        // this expression in reasonable time" at line 312). The
        // modifier order is unchanged — each stage applies the
        // next modifiers to the previous stage's result.
        bodyWithSheets
    }

    /// Stage 1: the NavigationStack, title, search and toolbar.
    private var bodyBase: some View {
        NavigationStack {
            VStack(spacing: 0) {
                topControls
                missingLoadBar
                refreshProgressBar
                if let refreshMessage {
                    Text(refreshMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 4)
                }
                catalogContent
                miniPlayerSlot
            }
        }
        .navigationTitle("On Demand")
        .searchable(text: $searchText, prompt: "Search films and shows")
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    Task { await refreshAll() }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .disabled(isLoading)
            }
        }
    }

    /// Stage 2: the TMDB rail loads. Opening the tab starts
    /// NOTHING that touches the film store: loadMissingFilms and
    /// enrichGenres used to run here (and loadMissingFilms again
    /// on every .onAppear return), so tapping the tab auto-started
    /// a resume of any interrupted source load — for the large
    /// Xtream playlist, tens of thousands of films ingested in
    /// 5,000-row saves, each invalidating the films query while
    /// the catalog recomputed over the growing store — and an
    /// enrichment pass that walked the whole catalog twice,
    /// decoding every film's genres. The tab froze before it was
    /// usable, the same failure the Guide's launch fix removed.
    /// Now the tab opens from the stored cache; a source whose
    /// first load never finished is offered in missingLoadBar and
    /// loads only when the user taps Load, and enrichment runs
    /// after that load (or from pull-to-refresh). The TMDB rail
    /// loads stay: they read the TMDB cache / network into @State
    /// and never write the film store. The derived catalog's
    /// first build also runs here, in the .task — after the tab
    /// is on screen, never inside the first body evaluation.
    private var bodyWithTasks: some View {
        bodyBase
            .task {
                // Cached state wins on tab appearance: this
                // .task re-runs on EVERY appearance, so without
                // the gate every tab switch back re-ran the
                // backfill pass and all four TMDB rail loads
                // over an already-built catalog. The gate keys
                // on derivedKey — the view's data version — so
                // first appearance loads, a data change reloads
                // once, and a plain tab switch back runs
                // nothing. (The loads themselves keep their own
                // guards too: the catalog pages only when not
                // loaded, the rebuild is key-guarded.)
                let appearanceKey = derivedKey
                guard appearanceGate.shouldLoad(forKey: appearanceKey) else { return }
                defer {
                    railFreeze.endSequence()
                    if !Task.isCancelled { appearanceGate.markLoaded(appearanceKey) }
                }
                // A gated appearance reload is a rail boundary
                // (see RailFreeze): the loads below may replace
                // the rails; rebuilds after this task ends may
                // not.
                railFreeze.beginSequence()
                // Backfill the film projection for
                // pre-projection rows FIRST (the catalog load's
                // filters read the stored projection fields, so
                // they must be current before paging), then page
                // the film catalog in (bounded slices, yielding
                // between them — never one fault-in of the whole
                // store), then build the derived catalog so the
                // rail loads below read a current cache. The
                // SHARED entry point: the launch preload runs
                // this same backfill behind the profile picker
                // (see AppPreload), so this call joins that run
                // if it's still going, and finds the rows
                // already filled when it isn't.
                await PlaylistLoader.backfillFilmProjectionsShared(context: modelContext)
                await loadFilmCatalog()
                refreshDerived()
                await loadTrending()
                await loadCurated()
                await loadFeatured()
                await loadSuggestions()
                // Enrichment LAST, and deferred: the tab is
                // built and interactive before any enrichment
                // starts (see runDeferredEnrichmentIfNeeded).
                await runDeferredEnrichmentIfNeeded()
            }
            .task(id: derivedKey) {
                // Rebuild once per data / filter change (see
                // rebuildDerived). Debounced while a load is
                // running: an ingest changes films.count on
                // every 5,000-row save, so an undebounced
                // rebuild would still run the full pass per
                // batch over a growing catalog. This task is
                // cancelled and restarted by the next key
                // change, so during a load rebuilds happen at
                // most about once per 2 seconds, films still
                // pop in as chunks land, and the final key
                // change rebuilds once more with the complete
                // data. A cancelled wait rebuilds nothing.
                if refreshProgress != nil || isLoading || isCatalogLoading {
                    do {
                        try await Task.sleep(nanoseconds: 2_000_000_000)
                    } catch {
                        return
                    }
                }
                refreshDerived()
            }
    }

    /// Stage 3: the source-change handlers.
    private var bodyWithSourceChanges: some View {
        bodyWithTasks
            .onChange(of: enabledVodPlaylists.map(\.slug)) { _, _ in
                Task {
                    // A source change rebuilds the TMDB rails against
                    // the new source set (see invalidateForSourceChange).
                    // It does NOT auto-load the changed source: a
                    // newly enabled source whose first load never
                    // finished is offered in missingLoadBar instead.
                    _ = await TmdbService.invalidateForSourceChange(container: modelContext.container)
                    // The held catalog may reference rows a
                    // deleted source took with it: re-page it.
                    await reloadFilmCatalog()
                    await loadTrending()
                    await loadSuggestions()
                }
            }
            .onChange(of: enabledArchiveSources.map(\.id)) { _, _ in
                Task {
                    _ = await TmdbService.invalidateForSourceChange(container: modelContext.container)
                    await reloadFilmCatalog()
                    await loadTrending()
                    await loadSuggestions()
                }
            }
            .onChange(of: dedupeCompletion.changedPasses) { _, _ in
                Task {
                    // A dedupe pass that changed the store is
                    // a load boundary (see RailFreeze): the
                    // held catalog was paged before the pass
                    // landed and still carries the merged-away
                    // rows, so re-page it and rebuild ONCE,
                    // inside a sequence so the rails pick up
                    // the deduped composition too — not just
                    // the visible list. Skipped while a catalog
                    // load is in flight: that load pages from
                    // the same converging store itself, and the
                    // next changed pass (every refresh runs
                    // one) re-signals.
                    guard !isCatalogLoading else { return }
                    railFreeze.beginSequence()
                    await reloadFilmCatalog()
                    refreshDerived()
                    railFreeze.endSequence()
                }
            }
            .onChange(of: hideUnplayable) { _, _ in
                // The toggle is part of the load filter now, so
                // the catalog re-pages under the new signature.
                // Trending is filtered at display, but For you is
                // built once in loadSuggestions, so rebuild it when
                // the toggle changes. Featured's pool follows the
                // same rule, so re-pick it too.
                Task {
                    await reloadFilmCatalog()
                    await loadSuggestions()
                    await loadFeatured()
                }
            }
            .onChange(of: localOnly) { _, _ in
                // Load-filter change (see filmLoadFilter): the
                // catalog re-pages under the new signature.
                Task { await reloadFilmCatalog() }
            }
            .onChange(of: hideWebmOnly) { _, _ in
                Task { await reloadFilmCatalog() }
            }
            .onChange(of: adultVisible) { _, _ in
                Task { await reloadFilmCatalog() }
            }
    }

    /// Stage 4: the mode and rail-visibility handlers.
    private var bodyWithToggleChanges: some View {
        bodyWithSourceChanges
            .onChange(of: moviesOrTV) { _, _ in
                Task {
                    // The mode is part of the load filter: the
                    // catalog re-pages under the new signature
                    // before the rails reload against it.
                    await reloadFilmCatalog()
                    await loadTrending()
                    await loadCurated()
                    await loadFeatured()
                    await loadSuggestions()
                }
            }
            .onChange(of: showTrending) { _, _ in
                Task { await loadTrending() }
            }
            .onChange(of: showCuratedRails) { _, _ in
                Task { await loadCurated() }
            }
            .onChange(of: hiddenCuratedRailsRaw) { _, _ in
                // A list switched off stops being fetched; one
                // switched back on is fetched now, not on the
                // next return to the tab.
                Task { await loadCurated() }
            }
            .onChange(of: showFeatured) { _, _ in
                Task { await loadFeatured() }
            }
            .onChange(of: showSuggestions) { _, _ in
                Task { await loadSuggestions() }
            }
    }

    /// Stage 5: the film / rail detail sheets.
    private var bodyWithFilmSheets: some View {
        bodyWithToggleChanges
            .sheet(item: $selectedFilm) { film in
                FilmDetailView(film: film)
            }
            .sheet(item: $selectedGenreRail) { rail in
                FilmGridSheet(title: rail.group, films: rail.films)
            }
            .sheet(item: $selectedTmdbRail) { rail in
                TmdbRailGridSheet(title: rail.title, items: rail.items)
            }
            .sheet(item: $selectedTmdbTitle) { item in
                TmdbTitleSheet(item: item)
            }
    }

    /// Stage 6: the remaining sheets and the player cover.
    private var bodyWithSheets: some View {
        bodyWithFilmSheets
            .onChange(of: vodPlayerViewModel.isActive) { _, isActive in
                // A new session starts expanded: a bar that was
                // collapsed by scrolling the previous session must
                // not come back hidden.
                if isActive { miniPlayerCollapsed = false }
            }
            .fullScreenCover(item: $reopenPlayerFilm) { film in
                // Reopened from the mini-player: VodPlayerView's
                // .task sees the film is already playing and does
                // not restart it (resumeFrom is nil here — it only
                // matters when playback actually starts).
                VodPlayerView(film: film, resumeFrom: nil)
            }
            .sheet(isPresented: $showAllContinueWatching) {
                ContinueWatchingGridSheet(entries: continueWatching) { video in
                    playingImportedVideo = video
                }
            }
            .sheet(item: $selectedImportedVideo) { video in
                ImportedVideoDetailView(video: video) { playingImportedVideo = $0 }
            }
            .fullScreenCover(item: $playingImportedVideo) { video in
                ImportedVideoPlayerView(video: video)
            }
    }


    /// The top controls of the On Demand tab — the Movies/TV picker
    /// and the Local only toggle. Split out of `body` so the type
    /// checker sees each piece on its own (Xcode: "unable to
    /// type-check this expression in reasonable time" at line 232).
    /// No layout or behaviour change.
    private var topControls: some View {
        Group {
            Picker("Movies or TV", selection: $moviesOrTV) {
                Text("Movies").tag("movies")
                Text("TV").tag("tv")
            }
            .pickerStyle(.segmented)
            .padding(.horizontal)
            .padding(.top, 8)

            Toggle("Local only", isOn: $localOnly)
                .padding(.horizontal)
                .padding(.top, 8)
                .padding(.bottom, 12)
        }
    }

    /// The main content under the top controls: one of the empty /
    /// loading states, or the catalog. Split out of `body` for the
    /// same type-check reason. No layout or behaviour change.
    private var catalogContent: some View {
        Group {
            if !hasCompletedFirstBuild {
                firstLoadView
            } else if !hasAnySource {
                noFilmsView
            } else if !hasEnabledSource {
                sourcesOffView
            } else if isLoading, films.isEmpty, loadError == nil {
                loadingView
            } else if searchedFilms.isEmpty, searchedImportedVideos.isEmpty {
                noTitlesView
            } else {
                catalogScroll
            }
        }
    }

    /// The first-load state: shown until the first catalog
    /// chunk and the first derived rebuild have landed (see
    /// hasCompletedFirstBuild). The tab used to fall through
    /// to the empty "No titles to show" state for that window
    /// and then pop the catalog in; now the empty states above
    /// can only appear once a load has completed and found
    /// nothing. First appearance only — the flag is never
    /// reset, so returning to the tab shows cached content.
    private var firstLoadView: some View {
        ProgressView("Loading your library…")
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var noFilmsView: some View {
        ContentUnavailableView {
            Label("No films yet", systemImage: "film")
        } description: {
            Text("This app ships with no films. Add an On Demand source in Settings → On Demand sources to see its titles here.")
        }
    }

    private var sourcesOffView: some View {
        ContentUnavailableView {
            Label("On Demand sources are off", systemImage: "film.slash")
        } description: {
            Text("Every On Demand source is switched off. Turn one back on in Settings → On Demand sources to see its titles again.")
        }
    }

    private var loadingView: some View {
        ProgressView("Loading films…")
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var noTitlesView: some View {
        ContentUnavailableView {
            Label("No titles to show", systemImage: "film.slash")
        } description: {
            Text(emptyReason)
        } actions: {
            if loadError != nil {
                Button("Try again") { Task { await refreshAll() } }
            }
        }
    }

    private var emptyReason: String {
        if let loadError {
            return loadError
        }
        if isSearching {
            return "No title matches “\(searchText)”."
        }
        if localOnly {
            return "Local only is on, and no title in these playlists is playable in the app (MP4 / HLS / MOV, or MKV / WEBM through the VLC player). Turn it off to see the rest."
        }
        if hideWebmOnly {
            return "Hide WEBM-only is on, and every title here is WEBM-only. Turn it off to see them, badged."
        }
        return "These playlists loaded but have no titles stored yet. Pull to refresh to try again."
    }

    /// The mini-player's fixed-height slot at the bottom of On
    /// Demand, above the tab bar. It only exists while a film is
    /// playing; while it exists it is always 56pt tall, and the
    /// bar hides inside it on scroll down (opacity + slide,
    /// clipped) instead of by shrinking — so the catalog never
    /// jumps while scrolling. Appearing / disappearing when
    /// playback starts or stops is animated, so that shift is a
    /// slide, not a jump. Tapping the bar reopens the full player
    /// sheet for the film that is playing.
    private var miniPlayerSlot: some View {
        Group {
            if vodPlayerViewModel.isActive, let title = vodPlayerViewModel.currentTitle {
                MiniPlayerView(
                    title: title,
                    isPlaying: vodPlayerViewModel.isPlaying,
                    isLoading: vodPlayerViewModel.isLoading,
                    onTogglePlayPause: { vodPlayerViewModel.togglePlayPause() },
                    onStop: { vodPlayerViewModel.stop() },
                    onOpenPlayer: {
                        reopenPlayerFilm = films.first { $0.key == vodPlayerViewModel.currentKey }
                    }
                )
                .frame(height: miniPlayerHeight)
                .opacity(miniPlayerCollapsed ? 0 : 1)
                .offset(y: miniPlayerCollapsed ? miniPlayerHeight : 0)
                .allowsHitTesting(!miniPlayerCollapsed)
                .clipped()
                .animation(.easeOut(duration: 0.2), value: miniPlayerCollapsed)
            }
        }
        .animation(.easeInOut(duration: 0.25), value: vodPlayerViewModel.isActive)
    }

    // MARK: - Catalog

    private var catalogScroll: some View {
        ScrollView(.vertical, showsIndicators: true) {
            LazyVStack(alignment: .leading, spacing: 20) {
                if !isSearching, showFeatured, let featured {
                    featuredHero(featured)
                }
                if !isSearching, showContinueWatching, !continueWatching.isEmpty {
                    continueWatchingRail
                }
                if !isSearching, showImportedVideos, !importedVideos.isEmpty {
                    importedVideosRail
                }
                if !isSearching, showSuggestions {
                    if suggestionItems.isEmpty {
                        suggestionsEmptyNote
                    } else {
                        suggestionsRail
                    }
                }
                if !isSearching, showTrending {
                    if trendingItems.isEmpty {
                        trendingEmptyNote
                    } else {
                        trendingRail
                    }
                }
                if !isSearching, showCuratedRails, !visibleCuratedLists.isEmpty {
                    curatedRails
                }
                if isSearching {
                    Text("Results (\(searchedFilms.count))")
                        .font(.headline)
                        .padding(.horizontal)
                    filmGrid(searchedFilms)
                    if showImportedVideos, !searchedImportedVideos.isEmpty {
                        Text("YouTube & Vimeo (\(searchedImportedVideos.count))")
                            .font(.headline)
                            .padding(.horizontal)
                        importedVideosGrid(searchedImportedVideos)
                    }
                } else {
                    if filterHiddenCount > 0 {
                        Text("\(filterHiddenCount) title\(filterHiddenCount == 1 ? "" : "s") hidden by \(activeFilterNames.joined(separator: ", ")) — turn it off in Settings to see them.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal)
                    }
                    if visibleGenreRails.isEmpty {
                        // The empty note only when the rails are
                        // switched on but no film has a genre yet
                        // — a rail hidden on purpose earns no note
                        // and no "add a key" nudge.
                        if !genreRailsHiddenByToggle {
                            genreRailsEmptyNote
                        }
                    } else {
                        ForEach(visibleGenreRails) { rail in
                            genreRail(rail)
                        }
                    }
                    ForEach(visibleDecadeRails) { rail in
                        genreRail(rail)
                    }
                    if showNewlyAdded, let newlyAddedRail {
                        orderedRail(newlyAddedRail)
                    }
                    if showHighestRated, let highestRatedRail {
                        orderedRail(highestRatedRail)
                    }
                    Text("All titles (\(searchedFilms.count))")
                        .font(.headline)
                        .padding(.horizontal)
                    filmGrid(searchedFilms)
                }
            }
            .padding(.vertical, 8)
        }
        .refreshable { await refreshAll() }
        .onScrollGeometryChange(for: CGFloat.self, of: { $0.contentOffset.y }) { _, newOffset in
            MiniPlayerScrollCollapse.update(
                collapsed: $miniPlayerCollapsed,
                lastOffset: &scrollOffsetBox.lastOffset,
                offsetY: newOffset)
        }
    }

    private var continueWatchingRail: some View {
        VStack(alignment: .leading, spacing: 8) {
            RailHeader(title: "Continue Watching") { showAllContinueWatching = true }
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 12) {
                    ForEach(continueWatching) { entry in
                        continueWatchingCard(entry)
                    }
                }
                .padding(.horizontal)
            }
        }
    }

    /// One Continue Watching card: a film opens its details, an
    /// imported video opens its details — both show the same
    /// progress bar and time-left line. Split out of the rail so
    /// the type checker sees each card on its own.
    @ViewBuilder
    private func continueWatchingCard(_ entry: ContinueWatchingEntry) -> some View {
        if let film = entry.film {
            Button { selectedFilm = film } label: {
                VStack(alignment: .leading, spacing: 4) {
                    FilmPoster(film: film, width: 120, height: 180)
                    Text(film.title)
                        .font(.subheadline)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    Text(resumeLabel(for: entry.resume))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    ProgressView(value: resumeProgress(for: entry.resume))
                        .progressViewStyle(.linear)
                        .tint(.accentColor)
                }
                .frame(width: 120, alignment: .leading)
            }
            .buttonStyle(.plain)
            .contextMenu {
                Button("Remove from Continue Watching", systemImage: "trash", role: .destructive) {
                    RecentlyWatchedStore.remove(key: entry.key, from: modelContext)
                }
            }
        } else if let video = entry.video {
            Button { selectedImportedVideo = video } label: {
                VStack(alignment: .leading, spacing: 4) {
                    FilmPosterURL(urlString: video.posterURL, width: 120, height: 68)
                    Text(video.title)
                        .font(.subheadline)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    Text(resumeLabel(for: entry.resume))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    ProgressView(value: resumeProgress(for: entry.resume))
                        .progressViewStyle(.linear)
                        .tint(.accentColor)
                }
                .frame(width: 120, alignment: .leading)
            }
            .buttonStyle(.plain)
            .contextMenu {
                Button("Remove from Continue Watching", systemImage: "trash", role: .destructive) {
                    RecentlyWatchedStore.remove(key: entry.key, from: modelContext)
                }
            }
        }
    }

    /// One genre rail, with a View all opening the full
    /// alphabetical list for that genre. The rail cards are
    /// shuffled with the visit's seed (see shuffledSeeded), so
    /// the same titles change places on the next visit; View all
    /// keeps the full alphabetical list.
    private func genreRail(_ rail: GenreRail) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            RailHeader(title: rail.group, count: rail.films.count) { selectedGenreRail = rail }
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 12) {
                    ForEach(shuffledSeeded(rail.films, salt: "genre:\(rail.group)", keyOf: \.key)) { film in
                        FilmCard(film: film) { selectedFilm = film }
                    }
                }
                .padding(.horizontal)
            }
        }
    }

    /// One ordered library rail (Newly added / Highest rated),
    /// with a View all opening the same list. Unlike a genre
    /// rail, the order here is the point (newest first / best
    /// rated first), so the cards are NOT shuffled.
    private func orderedRail(_ rail: GenreRail) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            RailHeader(title: rail.group, count: rail.films.count) { selectedGenreRail = rail }
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 12) {
                    ForEach(rail.films) { film in
                        FilmCard(film: film) { selectedFilm = film }
                    }
                }
                .padding(.horizontal)
            }
        }
    }

    // MARK: - Decade rails, Newly added, Highest rated

    /// Decade rails: the web app's other library axis beside
    /// genre — a rail per decade present in the visible library
    /// ("1990s", "1980s", …), newest decade first, each holding
    /// that decade's visible films. A decade needs at least 4
    /// visible titles to earn a rail (the web app's threshold),
    /// and a film's decade comes from its own year — no decade
    /// is ever invented for a title with no year. Rendered with
    /// genreRail, so the cards shuffle per visit and View all
    /// keeps the alphabetical list.
    private func buildDecadeRails(from visible: [DerivedFilmValue]) -> [GenreRail] {
        var buckets: [Int: [DerivedFilmValue]] = [:]
        for value in visible where value.year > 0 {
            buckets[(value.year / 10) * 10, default: []].append(value)
        }
        return buckets.keys.sorted(by: >).compactMap { decade in
            guard let values = buckets[decade], values.count >= 4 else { return nil }
            let films = values.sorted { $0.title < $1.title }.compactMap { filmByKey[$0.key] }
            return GenreRail(group: "\(decade)s", films: films)
        }
    }

    /// Newly added to the library: the visible library's newest
    /// releases first. The catalog carries no add-date, so
    /// release year is the order (the web app's rule) — the rail
    /// is a recency browse, not a claim about when a title was
    /// ingested. Ordered, never shuffled.
    /// The cached rail (see rebuildDerived).
    private var newlyAddedRail: GenreRail? { derivedNewlyAddedRail }

    private func buildNewlyAddedRail(from visible: [DerivedFilmValue]) -> GenreRail? {
        let values = visible.sorted {
            $0.year != $1.year ? $0.year > $1.year : $0.title < $1.title
        }
        guard !values.isEmpty else { return nil }
        let films = values.prefix(20).compactMap { filmByKey[$0.key] }
        return GenreRail(group: "Newly added to the library", films: films)
    }

    /// TMDB ratings for library titles, from the Trending and
    /// curated lists already loaded — no extra network. Keyed by
    /// the same title+year merge key the parser uses.
    private var tmdbRatingsByKey: [String: Double] {
        var out: [String: Double] = [:]
        let lists = trendingTitles + curatedTitles.values.flatMap { $0 }
        for title in lists {
            guard let rating = title.voteAverage, rating > 0 else { continue }
            let key = VodParser.mergeKey(title: title.displayTitle, year: title.year)
            if out[key] == nil || rating > out[key]! { out[key] = rating }
        }
        return out
    }

    /// Highest rated in the library: visible films TMDB rates,
    /// best rated first, via the Trending / curated-list matches
    /// (the web app's rule — the library stores no rating of its
    /// own). A film with no TMDB rating yet is not in the rail;
    /// when no visible film has a rating the rail is hidden.
    /// Ordered, never shuffled.
    /// The cached rail (see rebuildDerived).
    private var highestRatedRail: GenreRail? { derivedHighestRatedRail }

    private func buildHighestRatedRail(from visible: [DerivedFilmValue]) -> GenreRail? {
        let ratings = tmdbRatingsByKey
        let rated = visible.compactMap { value -> (DerivedFilmValue, Double)? in
            guard let rating = ratings[value.key] else { return nil }
            return (value, rating)
        }.sorted {
            $0.1 != $1.1 ? $0.1 > $1.1 : $0.0.title < $1.0.title
        }
        guard !rated.isEmpty else { return nil }
        let films = rated.prefix(20).compactMap { filmByKey[$0.0.key] }
        return GenreRail(group: "Highest rated in the library", films: films)
    }

    // MARK: - Trending & For you (TMDB rails)

    /// Trending titles as rail items: a title already in the
    /// library is shown once, as the library film, so it can be
    /// played in-app; the rest open their TMDB details sheet.
    /// When "Hide titles with no playable source" is on, a
    /// trending title with no library film has no playable source
    /// in the app — it is a TMDB-only title — so it is filtered
    /// out here instead of sticking around as if it could play.
    /// (The old code mapped every trending title, so the rail
    /// never respected the toggle.) When the toggle is off, TMDB-only
    /// titles show as before, opening their details sheet.
    /// The cached items (see rebuildDerived).
    private var trendingItems: [TmdbRailItem] { derivedTrendingItems }

    private func buildTrendingItems(from visibleByKey: [String: VodFilm]) -> [TmdbRailItem] {
        let items = trendingTitles.map { railItem(for: $0, mediaKind: moviesOrTV == "tv" ? "tv" : "movie", visibleByKey: visibleByKey) }
        guard hideUnplayable else { return items }
        return items.filter { $0.libraryFilm != nil }
    }

    /// How many trending titles the "Hide titles with no playable
    /// source" toggle is hiding — for the empty note, so it can
    /// say the toggle is the reason instead of "TMDB returned no
    /// trending titles".
    private var trendingHiddenByFilter: Int {
        guard hideUnplayable else { return 0 }
        return trendingTitles.count - trendingItems.count
    }

    /// Seed-driven shuffle: the same items in a different order
    /// on each visit, stable within a visit. A hash of
    /// (seed, rail, key) orders the items, so the order cannot
    /// churn while data is still arriving.
    private func shuffledSeeded<T>(_ items: [T], salt: String, keyOf: (T) -> String) -> [T] {
        let seed = railShuffleSeed
        func hash(_ s: String) -> UInt32 {
            var x: UInt32 = 2_166_136_261
            for byte in s.utf8 {
                x ^= UInt32(byte)
                x = x &* 1_677_761_9
            }
            return x
        }
        return items.sorted {
            hash("\(seed)|\(salt)|\(keyOf($0))") < hash("\(seed)|\(salt)|\(keyOf($1))")
        }
    }

    /// One TMDB title as a rail item, matched against the library
    /// by the same title+year merge key the parser uses. Only a
    /// film that survives the mode and the toggles (visibleFilms)
    /// can match, so a switched-off source never surfaces here.
    private func railItem(for title: TmdbTitle, mediaKind: String, visibleByKey: [String: VodFilm]) -> TmdbRailItem {
        let kind = title.mediaType ?? mediaKind
        let library = visibleByKey[VodParser.mergeKey(title: title.displayTitle, year: title.year)]
        return TmdbRailItem(
            tmdbId: title.id,
            mediaKind: kind,
            title: title.displayTitle,
            year: title.year,
            posterURL: title.posterURL,
            rating: title.voteAverage,
            libraryFilm: library
        )
    }

    /// Tapping a rail card opens the library film when the title
    /// is in the library, else its TMDB details sheet.
    private func openRailItem(_ item: TmdbRailItem) {
        if let film = item.libraryFilm {
            selectedFilm = film
        } else {
            selectedTmdbTitle = item
        }
    }

    private var trendingRail: some View {
        VStack(alignment: .leading, spacing: 8) {
            RailHeader(title: "Trending", count: trendingItems.count) {
                selectedTmdbRail = TmdbRail(title: "Trending", items: trendingItems)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 12) {
                    ForEach(trendingItems) { item in
                        TmdbRailCard(item: item) { openRailItem(item) }
                    }
                }
                .padding(.horizontal)
            }
        }
    }

    private var suggestionsRail: some View {
        VStack(alignment: .leading, spacing: 8) {
            RailHeader(title: "For you", count: suggestionItems.count) {
                selectedTmdbRail = TmdbRail(title: "For you", items: suggestionItems)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 12) {
                    ForEach(suggestionItems) { item in
                        TmdbRailCard(item: item) { openRailItem(item) }
                    }
                }
                .padding(.horizontal)
            }
        }
    }

    /// Shown in place of the Trending rail when it has no titles.
    /// Says plainly why instead of silently missing.
    private var trendingEmptyNote: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Trending")
                .font(.headline)
            if !hasTmdbKey {
                Text("Trending is TMDB's most-watched titles this week. Add a TMDB API key in Settings → TMDB API key to see it here.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else if isLoadingTrending {
                Text("Loading trending titles from TMDB…")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else if trendingHiddenByFilter > 0 {
                Text("Trending is hidden because “Hide titles with no playable source” is on and none of this week's trending titles are in a switched-on source — they are TMDB-only titles with nothing to play in the app. Turn it off in Settings → On Demand to see them, or switch on a source that carries them.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else if let trendingError {
                Text(trendingError)
                    .font(.subheadline)
                    .foregroundStyle(.red)
                Button("Try again") { Task { await loadTrending() } }
                    .font(.subheadline)
            } else {
                Text("TMDB returned no trending titles for this week.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Button("Try again") { Task { await loadTrending() } }
                    .font(.subheadline)
            }
        }
        .padding(.horizontal)
    }

    /// Shown in place of the For you rail when it has no titles.
    private var suggestionsEmptyNote: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("For you")
                .font(.headline)
            if !hasTmdbKey {
                Text("For you suggests titles based on what you have been watching. Add a TMDB API key in Settings → TMDB API key to see it here.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else if isLoadingSuggestions {
                Text("Finding suggestions…")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else if continueWatching.isEmpty {
                Text("For you is built from what you have been watching. Watch a film first — it will show up in Continue Watching, and suggestions will follow.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else if suggestionsHiddenByFilter > 0 {
                Text("For you is hidden because “Hide titles with no playable source” is on and the suggested titles are not in a switched-on source — they are TMDB-only titles with nothing to play in the app. Turn it off in Settings → On Demand to see them.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                Text("Nothing to suggest yet for what you have been watching.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Button("Try again") { Task { await loadSuggestions() } }
                    .font(.subheadline)
            }
        }
        .padding(.horizontal)
    }

    /// Load Trending for the Movies/TV mode in force. Never runs
    /// when the rail is turned off or no key is saved, so a hidden
    /// section fetches nothing. An empty result with a saved key
    /// is checked (a rejected key is the usual cause) so the empty
    /// note can say why instead of guessing.
    private func loadTrending() async {
        guard showTrending, hasTmdbKey else {
            trendingTitles = []
            trendingError = nil
            return
        }
        guard !isLoadingTrending else { return }
        isLoadingTrending = true
        defer { isLoadingTrending = false }
        // The launch preload may have warmed exactly this
        // data from the TMDB cache behind the profile picker:
        // take it instead of re-reading the same cache through
        // the service. (loadCurated consumes the warm result;
        // here it is only read.) An empty warm — nothing was
        // cached — falls through to the normal path.
        if let warm = warmedTmdb, warm.mode == moviesOrTV, !warm.trending.isEmpty {
            trendingTitles = warm.trending
            trendingError = nil
            return
        }
        let titles = await TmdbService.trending(mediaKind: moviesOrTV, container: modelContext.container)
        trendingTitles = titles
        if titles.isEmpty {
            if let error = await TmdbService.checkKey() {
                trendingError = error.localizedDescription
            } else {
                trendingError = "TMDB returned no trending titles for this week."
            }
        } else {
            trendingError = nil
        }
    }

    // MARK: - Featured today

    /// Today's featured pick, as a rail item: the library film
    /// when the pick is in a switched-on source, else the TMDB
    /// title alone (its details sheet has no in-app Play).
    private var featuredItem: TmdbRailItem? {
        guard let featured else { return nil }
        let library = featured.libraryKey.flatMap { key in
            visibleFilms.first { $0.key == key }
        }
        return TmdbRailItem(
            tmdbId: featured.tmdbId,
            mediaKind: featured.mediaKind,
            title: featured.title,
            year: featured.year,
            posterURL: featured.posterURL,
            rating: featured.rating > 0 ? featured.rating : nil,
            libraryFilm: library
        )
    }

    /// The Featured today hero: poster, title, year and rating,
    /// synopsis when TMDB has one, and the "Why today" line.
    /// Tapping opens the library film's details when the pick is
    /// in the library, else its TMDB details sheet.
    private func featuredHero(_ snap: FeaturedSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Featured today")
                .font(.headline)
                .padding(.horizontal)
            Button {
                if let item = featuredItem { openRailItem(item) }
            } label: {
                HStack(alignment: .top, spacing: 12) {
                    FilmPosterURL(urlString: snap.posterURL, width: 120, height: 180)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(snap.title)
                            .font(.headline)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                        HStack(spacing: 6) {
                            if snap.year > 0 { Text(String(snap.year)) }
                            if snap.rating > 0 {
                                Text(String(format: "★ %.1f", snap.rating))
                            }
                            if featuredItem?.libraryFilm != nil {
                                Text("In library").badgePill(.green)
                            }
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        if !snap.overview.isEmpty {
                            Text(snap.overview)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .lineLimit(3)
                        }
                        Text("Why today: \(snap.why)")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal)
            }
            .buttonStyle(.plain)
        }
    }

    /// Pick Featured today: one title per day from a curated
    /// pool — Trending this week and Top rated TMDB titles
    /// (poster, synopsis and a rating of 6+ required) plus
    /// playable library titles with a poster. A TMDB title the
    /// library carries features the library copy, so Play stays
    /// in-app. The pick is deterministic from the date, skips
    /// yesterday's pick from the same pool (never the same title
    /// two days running), and is stored as a snapshot for today
    /// so it is chosen once per day and survives reloads — the
    /// live pool shifts while lists are still loading, so
    /// re-deriving from it mid-load would churn the hero. With
    /// "Hide titles with no playable source" on, a TMDB-only
    /// entry cannot be featured (same rule as Trending). Never
    /// runs when the hero is turned off or no key is saved, so a
    /// hidden section fetches nothing — it only reads lists
    /// Trending and the curated rails already loaded.
    private func loadFeatured() async {
        guard showFeatured, hasTmdbKey else {
            featured = nil
            return
        }
        let today = dateKey(Date())
        if let data = featuredTodayRaw.data(using: .utf8),
           let snap = try? JSONDecoder().decode(FeaturedSnapshot.self, from: data),
           snap.date == today, snap.mode == moviesOrTV {
            featured = snap
            return
        }
        let kind = moviesOrTV == "tv" ? "tv" : "movie"
        // Read the derived cache, built first if it is stale
        // (a no-op when it is current — see rebuildDerived).
        refreshDerived()
        let visible = visibleFilms
        var pool: [FeaturedSnapshot] = []
        var seenTitles: Set<String> = []
        func pushTmdb(_ titles: [TmdbTitle], why: String) {
            for title in titles {
                guard title.mediaType == nil || title.mediaType == kind else { continue }
                guard let poster = title.posterPath, !poster.isEmpty,
                      let overview = title.overview, !overview.isEmpty,
                      (title.voteAverage ?? 0) >= 6 else { continue }
                let library = visible.first {
                    $0.key == VodParser.mergeKey(title: title.displayTitle, year: title.year)
                }
                if hideUnplayable, library == nil { continue }
                let tk = "\(title.displayTitle.lowercased())|\(title.year)"
                guard !seenTitles.contains(tk) else { continue }
                seenTitles.insert(tk)
                pool.append(FeaturedSnapshot(
                    date: today, mode: moviesOrTV,
                    key: "tmdb|\(kind)|\(title.id)", why: why,
                    tmdbId: title.id, mediaKind: kind,
                    title: title.displayTitle, year: title.year,
                    posterURL: title.posterURL,
                    rating: title.voteAverage ?? 0,
                    overview: overview,
                    libraryKey: library?.key
                ))
            }
        }
        pushTmdb(trendingTitles, why: "Trending this week")
        let topList = kind == "tv" ? TmdbService.TmdbCuratedList.topTV : TmdbService.TmdbCuratedList.topMovie
        pushTmdb(curatedTitles[topList.rawValue] ?? [], why: "Top rated")
        for film in visible where film.isPlayableInApp && !film.posterURL.isEmpty {
            guard film.durationSec >= 1800 || film.mediaKind == "tv" else { continue }
            let tk = "\(film.title.lowercased())|\(film.year)"
            guard !seenTitles.contains(tk) else { continue }
            seenTitles.insert(tk)
            pool.append(FeaturedSnapshot(
                date: today, mode: moviesOrTV,
                key: "lib|\(film.key)", why: "From the free library",
                tmdbId: 0, mediaKind: film.mediaKind,
                title: film.title, year: film.year,
                posterURL: film.posterURL, rating: 0, overview: "",
                libraryKey: film.key
            ))
        }
        guard !pool.isEmpty else {
            featured = nil
            return
        }
        pool.sort { $0.key < $1.key }
        let yesterday = dateKey(Date().addingTimeInterval(-86_400))
        var idx = featuredHash(today) % pool.count
        let yIdx = featuredHash(yesterday) % pool.count
        if pool.count > 1, idx == yIdx { idx = (idx + 1) % pool.count }
        let snap = pool[idx]
        featured = snap
        if let data = try? JSONEncoder().encode(snap),
           let json = String(data: data, encoding: .utf8) {
            featuredTodayRaw = json
        }
    }

    /// "2026-12-06" for a date, local time.
    private func dateKey(_ date: Date) -> String {
        let parts = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    /// Small deterministic hash for the Featured pick (same shape
    /// as the web app's date hash): the same date always picks
    /// the same pool index.
    private func featuredHash(_ s: String) -> Int {
        var h = 0
        for scalar in s.unicodeScalars {
            h = (h &* 31 &+ Int(scalar.value)) & 0x7fffffff
        }
        return abs(h)
    }

    // MARK: - TMDB curated rails

    /// The curated lists for the Movies/TV mode in force.
    private var curatedLists: [TmdbService.TmdbCuratedList] {
        TmdbService.TmdbCuratedList.forMode(moviesOrTV)
    }

    /// One curated list's titles as rail items, with the same
    /// Hide-no-playable-source rule as Trending: with the toggle
    /// on, a TMDB-only title has no playable source in the app,
    /// so it is filtered out instead of sticking around.
    /// The cached items for one list (see rebuildDerived).
    private func curatedItems(for list: TmdbService.TmdbCuratedList) -> [TmdbRailItem] {
        derivedCuratedItems[list.rawValue] ?? []
    }

    private func buildCuratedItems(for list: TmdbService.TmdbCuratedList, from visibleByKey: [String: VodFilm]) -> [TmdbRailItem] {
        let items = (curatedTitles[list.rawValue] ?? []).map {
            railItem(for: $0, mediaKind: list.mediaKind, visibleByKey: visibleByKey)
        }
        guard hideUnplayable else { return items }
        return items.filter { $0.libraryFilm != nil }
    }

    /// Whether any switched-on curated rail has titles to show.
    private var hasCuratedItems: Bool {
        visibleCuratedLists.contains { !curatedItems(for: $0).isEmpty }
    }

    /// The curated rails for the mode in force, in the web app's
    /// order (Popular, Top rated, Now playing, Upcoming / Popular,
    /// Top rated, Airing today, On the air). Each rail has a View
    /// all; a list that comes back empty renders no rail, and
    /// when every list is empty the section says why plainly
    /// instead of silently missing. The rail cards are shuffled
    /// with the visit's seed (see shuffledSeeded), so library
    /// matches mix among the TMDB titles and change places on
    /// the next visit; View all keeps the TMDB order.
    private var curatedRails: some View {
        Group {
            if !hasTmdbKey {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Popular & Top rated")
                        .font(.headline)
                    Text("TMDB's Popular, Top rated, Now playing, and Upcoming lists need a TMDB API key — add one in Settings → TMDB API key to see them here.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal)
            } else if isLoadingCurated, !hasCuratedItems {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Popular & Top rated")
                        .font(.headline)
                    Text("Loading curated lists from TMDB…")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal)
            } else if !hasCuratedItems {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Popular & Top rated")
                        .font(.headline)
                    if hideUnplayable {
                        Text("The curated lists are hidden because “Hide titles with no playable source” is on and none of their titles are in a switched-on source — they are TMDB-only titles with nothing to play in the app. Turn it off in Settings → On Demand to see them.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else if let curatedError {
                        Text(curatedError)
                            .font(.subheadline)
                            .foregroundStyle(.red)
                        Button("Try again") { Task { await loadCurated() } }
                            .font(.subheadline)
                    } else {
                        Text("TMDB returned no titles for these lists.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Button("Try again") { Task { await loadCurated() } }
                            .font(.subheadline)
                    }
                }
                .padding(.horizontal)
            } else {
                ForEach(visibleCuratedLists, id: \.rawValue) { list in
                    let items = curatedItems(for: list)
                    if !items.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            RailHeader(title: list.label, count: items.count) {
                                selectedTmdbRail = TmdbRail(title: list.label, items: items)
                            }
                            ScrollView(.horizontal, showsIndicators: false) {
                                LazyHStack(spacing: 12) {
                                    ForEach(shuffledSeeded(items, salt: "curated:\(list.rawValue)", keyOf: \.id)) { item in
                                        TmdbRailCard(item: item) { openRailItem(item) }
                                    }
                                }
                                .padding(.horizontal)
                            }
                        }
                    }
                }
            }
        }
    }

    /// Load the curated lists for the Movies/TV mode in force.
    /// Never runs when the rails are turned off, no list is
    /// switched on, or no key is saved, so a hidden section
    /// fetches nothing — only the lists still switched on are
    /// requested. Each list is cached 24 hours by TmdbService,
    /// so a repeat visit costs no network.
    private func loadCurated() async {
        guard showCuratedRails, hasTmdbKey, !visibleCuratedLists.isEmpty else {
            curatedTitles = [:]
            curatedError = nil
            return
        }
        guard !isLoadingCurated else { return }
        isLoadingCurated = true
        defer { isLoadingCurated = false }
        // Consume the preload's warm result here (loadTrending
        // only reads it): lists the warm covers come from it,
        // the rest go through the service as usual.
        let warm = warmedTmdb
        warmedTmdb = nil
        var loaded: [String: [TmdbTitle]] = [:]
        for list in visibleCuratedLists {
            if let warm, warm.mode == moviesOrTV,
               let titles = warm.curated[list.rawValue], !titles.isEmpty {
                loaded[list.rawValue] = titles
            } else {
                loaded[list.rawValue] = await TmdbService.curatedList(list, container: modelContext.container)
            }
        }
        curatedTitles = loaded
        if loaded.values.allSatisfy(\.isEmpty) {
            if let error = await TmdbService.checkKey() {
                curatedError = error.localizedDescription
            } else {
                curatedError = "TMDB returned no titles for these lists."
            }
        } else {
            curatedError = nil
        }
    }

    /// Build For you from Continue Watching: library titles related
    /// to the seeds first (same group or neighbouring decade, so
    /// the rail always has something playable in-app), then TMDB
    /// recommendations for each seed, mixed in after them. A title
    /// already in the library is shown once, as the library film.
    /// Never runs when the rail is turned off, no key is saved, or
    /// nothing has been watched yet — there is no seed to build
    /// from, so there is nothing to fetch.
    private func loadSuggestions() async {
        guard showSuggestions, hasTmdbKey else {
            suggestionItems = []
            suggestionsHiddenByFilter = 0
            return
        }
        guard !isLoadingSuggestions else { return }
        // Read the derived cache, built first if it is stale
        // (a no-op when it is current — see rebuildDerived).
        refreshDerived()
        let seeds = Array(continueWatching.prefix(3).compactMap(\.film))
        guard !seeds.isEmpty else {
            suggestionItems = []
            suggestionsHiddenByFilter = 0
            return
        }
        isLoadingSuggestions = true
        defer { isLoadingSuggestions = false }
        suggestionsHiddenByFilter = 0
        // Capture once: the old code re-ran the visible-films
        // filter for every seed and every recommendation.
        let visible = visibleFilms
        let visibleByKey = Dictionary(uniqueKeysWithValues: visible.map { ($0.key, $0) })
        var out: [TmdbRailItem] = []
        var seenLibraryKeys: Set<String> = []
        var seenItemIds: Set<String> = []
        for seed in seeds {
            for other in visible where other.key != seed.key {
                guard !seenLibraryKeys.contains(other.key) else { continue }
                let sameGroup = other.group == seed.group
                let nearDecade = seed.year > 0 && other.year > 0 && abs(other.year - seed.year) <= 10
                guard sameGroup || nearDecade else { continue }
                seenLibraryKeys.insert(other.key)
                let item = TmdbRailItem(
                    tmdbId: 0,
                    mediaKind: seed.mediaKind == "tv" ? "tv" : "movie",
                    title: other.title,
                    year: other.year,
                    posterURL: other.posterURL,
                    rating: nil,
                    libraryFilm: other
                )
                seenItemIds.insert(item.id)
                out.append(item)
                if out.count >= 10 { break }
            }
            if out.count >= 10 { break }
        }
        for seed in seeds {
            let recs = await TmdbService.recommendations(
                title: seed.title, year: seed.year, mediaKind: seed.mediaKind,
                container: modelContext.container)
            for title in recs {
                let item = railItem(for: title, mediaKind: seed.mediaKind == "tv" ? "tv" : "movie", visibleByKey: visibleByKey)
                guard !seenItemIds.contains(item.id) else { continue }
                // Same rule as Trending: with "Hide titles with no
                // playable source" on, a TMDB-only recommendation
                // has no playable source in the app, so it is
                // skipped (and counted, so the empty note can say
                // the toggle is the reason) instead of sticking
                // around. Library-derived items above already come
                // from visibleFilms, so they always have one.
                if hideUnplayable, item.libraryFilm == nil {
                    suggestionsHiddenByFilter += 1
                    continue
                }
                if let library = item.libraryFilm {
                    guard !seenLibraryKeys.contains(library.key) else { continue }
                    seenLibraryKeys.insert(library.key)
                }
                seenItemIds.insert(item.id)
                out.append(item)
                if out.count >= 20 { break }
            }
            if out.count >= 20 { break }
        }
        suggestionItems = out
    }

    /// Shown in place of the genre rails when no visible film has
    /// a known genre yet. Says plainly why, and what fixes it —
    /// the rails are never silently missing.
    private var genreRailsEmptyNote: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("No genre rails yet")
                .font(.headline)
            if !hasTmdbKey {
                Text("Genre rails are built from each title's genres. These titles have no genre stored — their playlists group them only as “Movies” or similar. Add a TMDB API key in Settings → TMDB API key and pull to refresh, and the rails will fill in from TMDB.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else if isEnrichingGenres {
                Text("Loading genres from TMDB…")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                Text("TMDB has no genre for these titles yet. Try pulling to refresh to load genres, or add a TMDB API key in Settings → TMDB API key if you haven't.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Button("Load genres") {
                    Task { await enrichGenres() }
                }
                .font(.subheadline)
            }
        }
        .padding(.horizontal)
    }

    private func filmGrid(_ films: [VodFilm]) -> some View {
        LazyVGrid(
            columns: [GridItem(.flexible()), GridItem(.flexible())],
            spacing: 16
        ) {
            ForEach(films) { film in
                FilmCard(film: film, fixedWidth: nil) { selectedFilm = film }
            }
        }
        .padding(.horizontal)
    }

    // MARK: - YouTube & Vimeo (Checkpoint 7)

    /// The imported-videos rail: videos the user pasted in from
    /// YouTube or Vimeo, in import order. Tapping one opens its
    /// details, with Play in the native player.
    private var importedVideosRail: some View {
        VStack(alignment: .leading, spacing: 8) {
            RailHeader(title: "YouTube & Vimeo")
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 12) {
                    ForEach(importedVideos) { video in
                        ImportedVideoCard(video: video) { selectedImportedVideo = video }
                    }
                }
                .padding(.horizontal)
            }
        }
    }

    private func importedVideosGrid(_ videos: [ImportedVideo]) -> some View {
        LazyVGrid(
            columns: [GridItem(.flexible()), GridItem(.flexible())],
            spacing: 16
        ) {
            ForEach(videos) { video in
                ImportedVideoCard(video: video, fixedWidth: nil) { selectedImportedVideo = video }
            }
        }
        .padding(.horizontal)
    }

    /// The missing-load offer: shown when a source has never
    /// finished loading (see hasUnloadedSources) and no load is
    /// running. Opening the tab never starts a load by itself —
    /// a tens-of-thousands-of-films first load that was
    /// interrupted used to restart inside the tab's .task (and
    /// again on every return to the tab) and freeze it before it
    /// could be used. The stored films — including a partial
    /// first load — are already on screen; tapping Load runs the
    /// same tracked, cancellable job the progress bar shows, and
    /// the refresh diffs against the stored rows, so a resumed
    /// load keeps what is already there. Genre enrichment runs
    /// after the load, as it did after the old auto-load.
    private var missingLoadBar: some View {
        Group {
            if hasUnloadedSources, !missingLoadDismissed,
               refreshProgress == nil, !isLoading {
                HStack(spacing: 12) {
                    Text("Some sources haven't finished loading yet.")
                        .font(.subheadline)
                        .lineLimit(2)
                    Spacer()
                    Button("Load") {
                        Task {
                            await loadMissingFilms()
                            await enrichGenres()
                        }
                    }
                    Button("Not now") { missingLoadDismissed = true }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color(.secondarySystemBackground))
            }
        }
    }

    /// A refresh in flight: phase, counts, and Cancel. Shown under
    /// the top controls so it is visible while the catalog is still
    /// loading — a large Xtream refresh used to show nothing but a
    /// frozen list. Cancel stops the tracked job (see refreshAll);
    /// the catalog keeps whatever was already stored and the
    /// playlist says how far it got.
    private var refreshProgressBar: some View {
        Group {
            if let progress = refreshProgress {
                HStack(spacing: 12) {
                    if progress.total > 0 {
                        ProgressView(value: Double(progress.completed), total: Double(progress.total))
                            .frame(width: 120)
                    } else {
                        ProgressView()
                    }
                    Text(progress.message)
                        .font(.subheadline)
                        .lineLimit(2)
                    Spacer()
                    Button("Cancel") {
                        refreshTask?.cancel()
                        PlaylistLoader.cancelRefreshes(for: enabledVodPlaylists)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color(.secondarySystemBackground))
            }
        }
    }

    // MARK: - Loading

    /// Fetch any enabled VOD playlist or Archive / API source
    /// whose first load never finished. Called only when the
    /// user taps Load on the offer bar (see missingLoadBar) —
    /// never automatically when the tab opens. The playlist
    /// refreshes run as the tracked job, so the progress bar
    /// shows them and Cancel stops them (see refreshAll). A
    /// cancel records no error: the old films stay and the
    /// offer returns.
    /// Page the film catalog into `films` under the current
    /// Settings filter (see FilmLoadFilter), one bounded
    /// filtered slice at a time, yielding between slices so
    /// the tab stays interactive while a large catalog
    /// arrives. Only films passing the filter are ever held,
    /// so the derived rebuild and its rails run over the
    /// visible set only.
    ///
    /// The load is keyed by the filter's signature: it runs
    /// when the catalog is not loaded, or not loaded under
    /// the current signature (a Settings change — sources,
    /// mode, a toggle — reloads exactly once under the new
    /// filter). If the settings change again WHILE a pass is
    /// paging, the loop goes once more under the newest
    /// filter rather than leaving a stale set held.
    private func loadFilmCatalog() async {
        guard !isCatalogLoading else { return }
        if catalogLoaded, loadedFilterSignature == filmLoadFilter.signature { return }
        isCatalogLoading = true
        defer { isCatalogLoading = false }
        while true {
            let filter = filmLoadFilter
            await pageInCatalog(filter: filter)
            loadedFilterSignature = filter.signature
            catalogLoaded = true
            if filmLoadFilter.signature == filter.signature { break }
            catalogLoaded = false
        }
    }

    /// One full filtered pass over the store for `filter`,
    /// assigning `films` as slices land (the first chunk
    /// completes the tab's first build — see
    /// completeFirstBuild). The previous catalog stays on
    /// screen until the first slice of the new pass replaces
    /// it: a filter-change reload never blanks the tab.
    private func pageInCatalog(filter: FilmLoadFilter) async {
        var loaded: [VodFilm] = []
        var loadedValues: [DerivedFilmValue] = []
        var loadedByKey: [String: VodFilm] = [:]
        var loadedIndex: [String: Int] = [:]
        // Absorb one slice into the held catalog AND its
        // value snapshots / by-key maps, in the same pass —
        // the snapshots are built incrementally per slice,
        // never re-mapped over the whole array per slice
        // (that would hand the paging loop the quadratic cost
        // rebuildDerived just lost).
        func absorb(_ newFilms: [VodFilm]) {
            for film in newFilms {
                loadedIndex[film.key] = loadedValues.count
                loadedValues.append(DerivedFilmValue(film))
                loadedByKey[film.key] = film
            }
            loaded.append(contentsOf: newFilms)
        }
        func publish() {
            films = loaded
            derivedValues = loadedValues
            filmByKey = loadedByKey
            derivedIndexByKey = loadedIndex
        }
        var hidden = 0
        var offset = 0
        // Adopt the launch preload's warmed slice when it was
        // built under this same filter (see AppPreload.swift):
        // the scan then continues from where the preload's
        // slice stopped, over the same title sort. A missing,
        // already-taken or differently-filtered preload
        // changes nothing — paging starts from the beginning.
        if let adopted = preload.takeFilmPreload(matching: filter.signature) {
            absorb(adopted.films)
            hidden = adopted.toggleHiddenCount
            offset = adopted.nextOffset
            publish()
            loadToggleHiddenCount = hidden
            // The preload's TMDB warm was computed over this
            // same slice under this same signature: take it
            // too, so the rail loads below start from the
            // warmed cache data instead of re-reading it.
            if let warm = preload.takeTmdbWarm(matching: filter.signature) {
                warmedTmdb = warm
            }
            completeFirstBuild()
            if adopted.isComplete { return }
        }
        while true {
            // The scan itself runs on the background catalog
            // store (FilmCatalogStore — its own actor and
            // context): the title-sorted offset paging over
            // the whole store is the expensive part, and on
            // this main context it hung the tab (see
            // FilmCatalogStore's header). Only the slice's
            // keys cross back; the films are materialised
            // here by key, page-sized and indexed.
            let values = await FilmCatalogStores.store(for: modelContext.container)
                .filteredPage(filter: filter, offset: offset)
            absorb(FilmCatalog.fetchByKeys(values.keys, in: modelContext))
            hidden += values.toggleHiddenCount
            offset = values.nextOffset
            publish()
            loadToggleHiddenCount = hidden
            completeFirstBuild()
            if values.isExhausted { break }
            await Task.yield()
        }
        // An exhausted pass over an empty result still
        // completes the first build: the empty state is only
        // honest once a load has actually run.
        completeFirstBuild()
    }

    /// The tab's first build: the first derived rebuild over
    /// the first loaded chunk. Until it has run, the tab
    /// shows its first-load state instead of the empty state
    /// (see hasCompletedFirstBuild). Runs at most once.
    private func completeFirstBuild() {
        guard !hasCompletedFirstBuild else { return }
        refreshDerived()
        hasCompletedFirstBuild = true
    }

    /// Re-page the held catalog (see loadFilmCatalog for why
    /// a reset is needed at all: source changes, finished
    /// refreshes, filter changes). The old catalog is NOT
    /// cleared first — it stays on screen until the new
    /// pass's first slice replaces it.
    private func reloadFilmCatalog() async {
        catalogLoaded = false
        loadedFilterSignature = nil
        await loadFilmCatalog()
        derivedEpoch += 1
    }

    private func loadMissingFilms() async {
        guard !isLoadingMissing else { return }
        isLoadingMissing = true
        defer { isLoadingMissing = false }
        // A user-started missing-sources load is a rail
        // boundary (see RailFreeze) for its whole run.
        railFreeze.beginSequence()
        defer { railFreeze.endSequence() }
        // "Missing" is any source whose first load never
        // finished (lastFetchedAt still nil) — including one
        // with films already stored from an interrupted load:
        // the refresh diffs against the stored rows, so resuming
        // keeps them and only applies what changed (see
        // PlaylistRefreshDiff). The old test — no stored film
        // from the source AND lastFetchedAt nil — hid exactly
        // the interrupted case this now resumes, and answering
        // it scanned the whole film catalog per candidate source.
        let missing = enabledVodPlaylists.filter { $0.lastFetchedAt == nil }
        let missingSources = enabledArchiveSources.filter { $0.lastFetchedAt == nil }
        guard !missing.isEmpty || !missingSources.isEmpty else { return }
        // The full-screen loading state only when there is
        // nothing stored to show: a resumed load keeps the
        // stored films on screen, with the progress bar above
        // them, instead of blanking the catalog.
        isLoading = films.isEmpty
        defer { isLoading = false }
        refreshTask?.cancel()
        refreshGeneration += 1
        let generation = refreshGeneration
        let job = Task {
            for playlist in missing {
                do {
                    _ = try await PlaylistLoader.refreshVod(playlist, context: modelContext)
                } catch is CancellationError {
                    break
                } catch {
                    playlist.lastFetchError = error.localizedDescription
                    loadError = error.localizedDescription
                    try? modelContext.save()
                }
            }
        }
        refreshTask = job
        await job.value
        if generation == refreshGeneration { refreshTask = nil }
        for source in missingSources {
            do {
                _ = try await OnDemandSourceLoader.refresh(source, context: modelContext)
            } catch {
                source.lastFetchError = error.localizedDescription
                loadError = error.localizedDescription
                try? modelContext.save()
            }
        }
        // Rows may have been updated in place without any count
        // changing: rebuild the derived catalog (see derivedEpoch).
        derivedEpoch += 1
        // The load may have deleted rows the held catalog array
        // still references: page it in fresh.
        await reloadFilmCatalog()
    }

    private func refreshAll() async {
        isLoading = true
        loadError = nil
        refreshMessage = nil
        defer { isLoading = false }
        // Pull-to-refresh / explicit reload is a rail
        // boundary (see RailFreeze) for its whole run.
        railFreeze.beginSequence()
        defer { railFreeze.endSequence() }
        // The playlist refresh runs as the tracked job: the
        // progress bar's Cancel button stops it (see cancelRefresh),
        // and a newer refresh joins the one still running instead
        // of starting — and cancelling — a second parse of the
        // same huge playlist (see runOncePerSlug). Cancelling the
        // view's job alone only stops waiting for the refresh;
        // the refresh itself keeps going in the background.
        refreshTask?.cancel()
        refreshGeneration += 1
        let generation = refreshGeneration
        let job = Task {
            _ = await PlaylistLoader.refreshAllVodReporting(enabledVodPlaylists, context: modelContext, onReport: { report in
                let line = "\(report.playlistName): \(report.summary)"
                refreshMessage = refreshMessage.map { $0 + " · " + line } ?? line
            })
        }
        refreshTask = job
        await job.value
        if generation == refreshGeneration { refreshTask = nil }
        if let failed = enabledVodPlaylists.first(where: { $0.lastFetchError != nil }) {
            loadError = failed.lastFetchError
        } else if let failed = enabledArchiveSources.first(where: { $0.lastFetchError != nil }) {
            loadError = failed.lastFetchError
        }
        // A cancelled playlist refresh does not start the Archive
        // refresh and TMDB enrichment on top of it.
        guard !job.isCancelled else { return }
        await OnDemandSourceLoader.refreshAll(enabledArchiveSources, context: modelContext)
        if let failed = enabledArchiveSources.first(where: { $0.lastFetchError != nil }) {
            loadError = failed.lastFetchError
        }
        // Rows may have been updated in place without any count
        // changing: rebuild the derived catalog (see derivedEpoch).
        derivedEpoch += 1
        await enrichGenres()
        // The refresh may have deleted rows the held catalog
        // still references: page it in fresh.
        await reloadFilmCatalog()
        await loadTrending()
        await loadCurated()
        await loadFeatured()
        await loadSuggestions()
    }

    /// The automatic enrichment pass, run once per catalog
    /// state at the END of the appearance load — after the
    /// first build has landed and the rail loads are done, so
    /// enrichment never runs during first build or first
    /// appearance. A short idle delay keeps it clear of the
    /// entry interaction; the pass itself is the same bounded,
    /// backgrounded enrichGenres the explicit triggers run
    /// (see TmdbEnrichment.swift). EnrichmentGate keys the
    /// pass to the catalog state, so a plain tab switch back
    /// re-runs nothing and passes cannot chain.
    private func runDeferredEnrichmentIfNeeded() async {
        guard hasTmdbKey else { return }
        let key = EnrichmentGate.autoPassKey(
            signature: filmLoadFilter.signature, filmCount: films.count)
        guard EnrichmentGate.shouldRunAutoPass(
            firstBuildDone: hasCompletedFirstBuild,
            key: key, lastRunKey: enrichmentAutoRanKey)
        else { return }
        enrichmentAutoRanKey = key
        do {
            try await Task.sleep(nanoseconds: 750_000_000)
        } catch {
            return
        }
        // Post-entry sequencing (Eric's 200% CPU spike at
        // pop-in, Dec 8): at entry, three store passes could
        // run CONCURRENTLY — the profile gate's dedupe pass
        // (rewriting the film store), this tab's catalog
        // paging (reading it), and this enrichment pass
        // (reading genre state for the whole catalog, then
        // batch-saving it) — saturating every core and
        // contending on the one SQLite store, with a full
        // derived rebuild stacked on each finisher. The
        // passes are now sequenced: enrichment waits for the
        // dedupe before it starts. The shared entry point is
        // single-flight, so this JOINS the gate's in-flight
        // pass when one is running, and runs the pass itself
        // when none is (by then a light scan — and the
        // catalog this pass enriches is the deduped one).
        // The refresh path was already sequenced the same
        // way (refreshAll runs refresh → dedupe → enrich →
        // reload in order); this gives the entry path the
        // same discipline. Behaviour and results are
        // unchanged — only the concurrency changes.
        await PlaylistLoader.dedupeFilmsShared(context: modelContext)
        await enrichGenres()
    }

    /// Fill in genre rails from TMDB, as background passes
    /// over value snapshots (see TmdbEnrichment.swift): first
    /// the genres already in the TMDB cache (one batched
    /// store pass, no network), then details for up to 30
    /// films that still have no genre, throttled by
    /// TmdbService. Results are applied in ONE batch — one
    /// save, one derived-epoch bump, one rebuild — not per
    /// film. A film with no TMDB match keeps no genre and
    /// stays in All titles only.
    ///
    /// Attempts are claimed through enrichmentAttempts,
    /// keyed by film and held across catalog reloads: a film
    /// already checked (cache or network) is never re-claimed
    /// because the catalog re-paged under a new signature.
    ///
    /// Skipped entirely when every genre rail is switched off
    /// (see genreRailsHiddenByToggle) — a hidden section
    /// fetches nothing, and re-enabling a rail re-runs the
    /// pass. Ends by priming provider categories (see
    /// primeProviderCategories), so the same pass also teaches
    /// Settings which providers are free — that still runs
    /// with the rails hidden, because Settings → Watch
    /// providers needs it either way.
    private func enrichGenres() async {
        guard !isEnrichingGenres else { return }
        guard hasTmdbKey else { return }
        isEnrichingGenres = true
        defer { isEnrichingGenres = false }
        if !genreRailsHiddenByToggle {
            let container = modelContext.container
            // Snapshot on the main actor; the passes touch no
            // model objects.
            let genreless = films.filter { $0.genres.isEmpty }
            let inputs = genreless.map {
                FilmEnrichmentInput(key: $0.key, title: $0.title, year: $0.year, mediaKind: $0.mediaKind)
            }
            // Cache-hit half: claim first (a film checked once
            // is not re-checked on the next pass or the next
            // catalog reload), then ONE batched store read.
            let cacheClaimed = enrichmentAttempts.claimCacheChecks(inputs)
            let cached = await TmdbEnrichment.cachedGenresPass(films: cacheClaimed, container: container)
            applyEnrichedGenres(cached)
            // Network half: films still genre-less after the
            // cache half, claimed up to the per-pass cap. The
            // pool is every genre-less input the cache results
            // did not cover — including films whose cache check
            // was claimed on an earlier pass (a miss then; the
            // claim exists so the cache is not re-walked, not
            // to block their one network fetch, which the
            // fetch claim below meters across passes).
            let stillGenreless = inputs.filter { cached[$0.key] == nil }
            let fetchClaimed = enrichmentAttempts.claimGenreFetches(
                stillGenreless, limit: TmdbEnrichment.genreFetchCap)
            if !fetchClaimed.isEmpty {
                let fetched = await TmdbEnrichment.fetchGenresPass(films: fetchClaimed, container: container)
                applyEnrichedGenres(fetched)
            }
        }
        await primeProviderCategories()
    }

    /// Apply one enrichment pass's results to the held films
    /// in a single batch: every genre written, ONE save, ONE
    /// derived-epoch bump (one rebuild) — however many films
    /// the pass enriched. The old per-film shape saved after
    /// every film and re-rendered the whole tab each time.
    private func applyEnrichedGenres(_ genresByKey: [String: [String]]) {
        guard !genresByKey.isEmpty else { return }
        var applied = false
        for film in films {
            guard let genres = genresByKey[film.key], film.genres.isEmpty else { continue }
            film.setGenres(genres)
            // Keep the value snapshot in step: rebuildDerived
            // reads genres from the snapshot, not the model.
            if let index = derivedIndexByKey[film.key], derivedValues.indices.contains(index) {
                derivedValues[index].genres = genres
            }
            applied = true
        }
        guard applied else { return }
        try? modelContext.save()
        // The genres were written onto stored rows in place —
        // no count changed, so bump the derived epoch or the
        // cached rails would keep the pre-enrichment genres.
        derivedEpoch += 1
    }

    /// Learn provider categories in the background, so
    /// Settings → Watch providers can group providers by type
    /// (Free, Ads, Subscription, Rent, Buy) even for providers
    /// the user has never opened a title on. TMDB's provider
    /// directory carries no category — the only place a
    /// category is learned is a title's watch-providers
    /// response, and until now that only happened when the
    /// user opened a film. So a free provider like Hoopla
    /// (TMDB provider 212, in the US Free list for e.g.
    /// Barton Fink and Night of the Living Dead) sat under
    /// "Other" in Settings until a Hoopla title was opened,
    /// and looked absent as a free source.
    /// This pass fetches watch providers for up to 30 films
    /// per pass (same cap as genre enrichment) and throws the
    /// entries away — the point is the side effect:
    /// TmdbService records each provider's category, which is
    /// what Settings groups by. Cache-first (search 30 days,
    /// providers 7 days) and throttled by TmdbService, so
    /// repeat passes cost no network; a film is tried once
    /// per app run (attempts are keyed by film — see
    /// enrichmentAttempts). No category is ever invented —
    /// only what TMDB returns for that title.
    /// Hoopla itself is not an in-app playable source (library
    /// card + DRM, its own app only) — this only makes it show
    /// up under Free in Where to watch and Settings, linking
    /// out to Hoopla's own title search.
    private func primeProviderCategories() async {
        guard !isPrimingProviders else { return }
        guard hasTmdbKey else { return }
        isPrimingProviders = true
        defer { isPrimingProviders = false }
        let inputs = films.map {
            FilmEnrichmentInput(key: $0.key, title: $0.title, year: $0.year, mediaKind: $0.mediaKind)
        }
        let claimed = enrichmentAttempts.claimProviderPrimes(
            inputs, limit: TmdbEnrichment.providerPrimeCap)
        guard !claimed.isEmpty else { return }
        _ = await TmdbEnrichment.primeProvidersPass(films: claimed, container: modelContext.container)
    }

    // MARK: - Resume helpers

    private func resumeProgress(for resume: VodResume) -> Double {
        guard resume.durationSeconds > 0 else { return 0 }
        return min(1, max(0, resume.positionSeconds / resume.durationSeconds))
    }

    private func resumeLabel(for resume: VodResume) -> String {
        let remaining = resume.durationSeconds - resume.positionSeconds
        if remaining > 0 {
            return "\(formatDuration(Int(remaining))) left"
        }
        return "Started"
    }

    /// The full Continue Watching list, opened by its "View all".
    /// Films and imported videos share the grid, in the same
    /// newest-first order as the rail; tapping one opens its
    /// details from inside the sheet. Nested (not file-scope)
    /// because it reads OnDemandView's private
    /// ContinueWatchingEntry.
    private struct ContinueWatchingGridSheet: View {
        let entries: [ContinueWatchingEntry]
        /// Called with the video when the viewer taps Play in an
        /// imported video's details — the caller presents the
        /// player.
        let onPlayVideo: (ImportedVideo) -> Void

        @Environment(\.modelContext) private var modelContext
        @State private var selectedFilm: VodFilm?
        @State private var selectedVideo: ImportedVideo?
        @State private var showingClearAll = false

        var body: some View {
            NavigationStack {
                List {
                    if entries.isEmpty {
                        Text("Nothing in Continue Watching — films and videos you stop part-way through will show up here.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(entries) { entry in
                            continueWatchingRow(entry)
                        }
                        .onDelete(perform: deleteEntries)
                    }
                }
                .navigationTitle("Continue Watching (\(entries.count))")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    if !entries.isEmpty {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Clear all", role: .destructive) {
                                showingClearAll = true
                            }
                        }
                    }
                }
                .confirmationDialog("Clear Continue Watching?", isPresented: $showingClearAll) {
                    Button("Clear all", role: .destructive) {
                        RecentlyWatchedStore.clearContinueWatching(from: modelContext)
                    }
                    Button("Cancel", role: .cancel) { }
                } message: {
                    Text("Removes every film and video from Continue Watching. The titles stay in the library.")
                }
                .sheet(item: $selectedFilm) { film in
                    FilmDetailView(film: film)
                }
                .sheet(item: $selectedVideo) { video in
                    ImportedVideoDetailView(video: video) { onPlayVideo($0) }
                }
            }
        }

        /// One Continue Watching row: poster, title, time left,
        /// and progress. A List (not the grid the other View-all
        /// sheets use) so a row can be swiped left to delete it.
        /// Tapping a row opens its details, as the grid did.
        private func continueWatchingRow(_ entry: ContinueWatchingEntry) -> some View {
            Button {
                if let film = entry.film {
                    selectedFilm = film
                } else if let video = entry.video {
                    selectedVideo = video
                }
            } label: {
                HStack(spacing: 12) {
                    if let film = entry.film {
                        FilmPoster(film: film, width: 60, height: 90)
                    } else if let video = entry.video {
                        FilmPosterURL(urlString: video.posterURL, width: 90, height: 68)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(entry.film?.title ?? entry.video?.title ?? "")
                            .font(.subheadline)
                            .lineLimit(2)
                        Text(continueWatchingRowLabel(for: entry.resume))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        ProgressView(value: continueWatchingRowProgress(for: entry.resume))
                            .progressViewStyle(.linear)
                            .tint(.accentColor)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
            .buttonStyle(.plain)
            .contextMenu {
                Button("Remove from Continue Watching", systemImage: "trash", role: .destructive) {
                    RecentlyWatchedStore.remove(key: entry.key, from: modelContext)
                }
            }
        }

        /// "1h 23m left" / "Started", from the resume row alone
        /// (OnDemandView's resumeLabel is private to the outer
        /// view, so this sheet computes the same line itself).
        private func continueWatchingRowLabel(for resume: VodResume) -> String {
            let remaining = resume.durationSeconds - resume.positionSeconds
            if remaining > 0 {
                return "\(formatDuration(Int(remaining))) left"
            }
            return "Started"
        }

        private func continueWatchingRowProgress(for resume: VodResume) -> Double {
            guard resume.durationSeconds > 0 else { return 0 }
            return min(1, max(0, resume.positionSeconds / resume.durationSeconds))
        }

        /// Swipe-to-delete: only the entry's resume row (and any
        /// Recently Watched row for the same key) is deleted — the
        /// film / video itself stays in the library.
        private func deleteEntries(at offsets: IndexSet) {
            for index in offsets {
                RecentlyWatchedStore.remove(key: entries[index].key, from: modelContext)
            }
        }
    }
}

// MARK: - Shared bits

/// "1h 23m", "45 min", or "—" when the runtime is unknown.
func formatDuration(_ seconds: Int) -> String {
    guard seconds > 0 else { return "—" }
    if seconds < 3600 {
        return "\(seconds / 60) min"
    }
    let hours = seconds / 3600
    let minutes = (seconds % 3600) / 60
    return minutes == 0 ? "\(hours)h" : "\(hours)h \(minutes)m"
}

struct FilmPoster: View {
    let film: VodFilm
    let width: CGFloat
    let height: CGFloat

    var body: some View {
        // Cached, so scrolling a rail back and forth never
        // re-downloads or flashes the placeholder again.
        CachedPosterImage(urlString: film.posterURL, width: width, height: height)
    }
}

/// The full alphabetical list for one rail, opened by its
/// "View all". Tapping a film opens its details from inside the
/// sheet, so the rail never needs to leave the list to browse.
struct FilmGridSheet: View {
    let title: String
    let films: [VodFilm]

    @State private var selectedFilm: VodFilm?

    var body: some View {
        NavigationStack {
            ScrollView(.vertical, showsIndicators: true) {
                LazyVGrid(
                    columns: [GridItem(.flexible()), GridItem(.flexible())],
                    spacing: 16
                ) {
                    ForEach(films) { film in
                        FilmCard(film: film, fixedWidth: nil) { selectedFilm = film }
                    }
                }
                .padding()
            }
            .navigationTitle("\(title) (\(films.count))")
            .navigationBarTitleDisplayMode(.inline)
            .sheet(item: $selectedFilm) { film in
                FilmDetailView(film: film)
            }
        }
    }
}

/// One TMDB title in a Trending / For you rail. A title already
/// in the library is shown once, as the library film, so it can be
/// played in-app; a title with no library match opens its TMDB
/// details sheet. The id is the library key when there is a library
/// film, else the TMDB id — library-first suggestions carry no TMDB
/// id (0), so the TMDB id alone would not be unique.
struct TmdbRailItem: Identifiable {
    var id: String {
        if let libraryFilm { return "lib|\(libraryFilm.key)" }
        return "tmdb|\(tmdbId)|\(mediaKind)"
    }
    let tmdbId: Int
    /// "movie" or "tv".
    let mediaKind: String
    let title: String
    let year: Int
    let posterURL: String
    let rating: Double?
    let libraryFilm: VodFilm?
}

/// One Trending / For you rail, for its View all sheet.
struct TmdbRail: Identifiable {
    var id: String { title }
    let title: String
    let items: [TmdbRailItem]
}

/// Featured today's pick, stored as a JSON snapshot in
/// AppSettingsKey.featuredToday so it is chosen once per day.
/// `key` is the pool key ("tmdb|movie|123" or "lib|<film key>");
/// `libraryKey` is the VodFilm key when the pick is in the
/// library, else nil. `overview` is empty for a library-only
/// pick (the library stores no synopsis).
struct FeaturedSnapshot: Codable, Equatable {
    var date: String
    var mode: String
    var key: String
    var why: String
    var tmdbId: Int
    var mediaKind: String
    var title: String
    var year: Int
    var posterURL: String
    var rating: Double
    var overview: String
    var libraryKey: String?
}

/// One card in a Trending / For you rail: poster, title, year and
/// TMDB rating, badged "In library" when the title can be played
/// in-app. Tapping is the caller's job (see OnDemandView.openRailItem).
struct TmdbRailCard: View {
    let item: TmdbRailItem
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 4) {
                FilmPosterURL(urlString: item.posterURL, width: 120, height: 180)
                Text(item.title)
                    .font(.subheadline)
                    .fontWeight(.semibold)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                Text(metaLine)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                // "In library" as a pill when playable in-app;
                // nothing when not, in a fixed-height row so rail
                // cards end at the same height instead of staggering.
                Group {
                    if item.libraryFilm != nil {
                        Text("In library").badgePill(.green)
                    } else {
                        Text("").badgePill(.clear)
                    }
                }
                .frame(height: 18, alignment: .leading)
            }
            .frame(width: 120, alignment: .leading)
        }
        .buttonStyle(.plain)
    }

    private var metaLine: String {
        var parts: [String] = []
        if item.year > 0 { parts.append(String(item.year)) }
        if let rating = item.rating, rating > 0 {
            parts.append(String(format: "★ %.1f", rating))
        }
        return parts.isEmpty ? "TMDB" : parts.joined(separator: " · ")
    }
}

/// The full list for a Trending / For you rail, opened by its
/// "View all". Tapping a card opens the library film's details
/// from inside the sheet, or the TMDB title's details sheet.
struct TmdbRailGridSheet: View {
    let title: String
    let items: [TmdbRailItem]

    @State private var selectedFilm: VodFilm?
    @State private var selectedTmdbTitle: TmdbRailItem?

    var body: some View {
        NavigationStack {
            ScrollView(.vertical, showsIndicators: true) {
                LazyVGrid(
                    columns: [GridItem(.flexible()), GridItem(.flexible())],
                    spacing: 16
                ) {
                    ForEach(items) { item in
                        TmdbRailCard(item: item) {
                            if let film = item.libraryFilm {
                                selectedFilm = film
                            } else {
                                selectedTmdbTitle = item
                            }
                        }
                    }
                }
                .padding()
            }
            .navigationTitle("\(title) (\(items.count))")
            .navigationBarTitleDisplayMode(.inline)
            .sheet(item: $selectedFilm) { film in
                FilmDetailView(film: film)
            }
            .sheet(item: $selectedTmdbTitle) { item in
                TmdbTitleSheet(item: item)
            }
        }
    }
}

/// Details for a TMDB title with no library match, picked from a
/// Trending / For you rail: poster, synopsis, genres, director,
/// cast, rating, and Where to watch, all from TMDB. There is no
/// in-app Play — the title is not in the library — and the sheet
/// says so plainly instead of offering a Play button that cannot
/// work. Nothing is shown until TMDB answers; a title TMDB has
/// nothing for shows its title alone.
struct TmdbTitleSheet: View {
    let item: TmdbRailItem

    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext

    @State private var details: TmdbDetails?
    @State private var providers: [WatchProviderEntry] = []
    @State private var loaded = false
    @State private var loadError: String?

    var body: some View {
        NavigationStack {
            List {
                headerSection
                detailsSection
                whereToWatchSection
            }
            .navigationTitle(item.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
            .task { await load() }
        }
    }

    private var headerSection: some View {
        Section {
            HStack(spacing: 12) {
                FilmPosterURL(urlString: details?.posterURL ?? item.posterURL, width: 90, height: 135)
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.title).font(.headline)
                    if item.year > 0 {
                        Text(String(item.year))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    if let rating = details?.voteAverage ?? item.rating, rating > 0 {
                        Text(String(format: "★ %.1f on TMDB", rating))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    Text("Not in your library — no in-app Play for this title.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    @ViewBuilder
    private var detailsSection: some View {
        if let details {
            Section {
                if let overview = details.overview, !overview.isEmpty {
                    Text(overview).font(.subheadline)
                }
                if !details.genresList.isEmpty {
                    Text(details.genresList.joined(separator: " · "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let director = details.director {
                    Text("Directed by \(director)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if !details.topCast.isEmpty {
                    Text("Cast: \(details.topCast.joined(separator: ", "))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        } else if loaded, let loadError {
            Section {
                Text(loadError)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        } else if loaded {
            Section {
                Text("TMDB has no details for this title.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var whereToWatchSection: some View {
        if providers.isEmpty {
            Section("Where to watch") {
                Text(loaded ? "TMDB has no streaming, rental, or purchase listing for this title." : "Loading where to watch…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } else {
            Section("Where to watch") {
                Text("Each link opens the service itself (its title search).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            // One real section per type — Free, Ads, Subscription,
            // Rent, Buy — instead of one flat list with bold
            // category rows. A provider in more than one category
            // appears under each one it actually offers, labelled
            // by that section's header.
            ForEach(groupedProviders, id: \.category) { group in
                Section {
                    ForEach(group.entries) { entry in
                        HStack(spacing: 10) {
                            if !entry.provider.logoURL.isEmpty {
                                CachedPosterImage(urlString: entry.provider.logoURL, width: 32, height: 32, cornerRadius: 6)
                            }
                            Text(entry.provider.providerName)
                                .font(.subheadline)
                            Spacer()
                            if let url = WatchProviders.serviceURL(for: entry.provider, title: item.title) {
                                Link("Open", destination: url)
                            } else if let url = WatchProviders.tmdbWatchURL(tmdbId: item.tmdbId, mediaKind: item.mediaKind) {
                                Link("Open via TMDB", destination: url)
                            }
                        }
                    }
                } header: {
                    Text(group.category.rawValue)
                }
            }
        }
    }

    /// Providers grouped by type, in the canonical order Free,
    /// Ads, Subscription, Rent, Buy, Other (see
    /// WatchProviderCategory). A provider in more than one
    /// category appears once per category it actually offers.
    private var groupedProviders: [(category: WatchProviderCategory, entries: [WatchProviderEntry])] {
        let grouped = Dictionary(grouping: providers, by: { WatchProviderCategory.canonical($0.category) })
        return WatchProviderCategory.ordered.compactMap { category in
            guard let entries = grouped[category] else { return nil }
            return (category: category, entries: entries.sorted { ($0.provider.displayPriority ?? 99) < ($1.provider.displayPriority ?? 99) })
        }
    }

    private func load() async {
        guard !loaded else { return }
        loaded = true
        guard item.tmdbId > 0 else { return }
        let (fetchedDetails, fetchedProviders) = await TmdbService.titleDetails(id: item.tmdbId, mediaKind: item.mediaKind, container: modelContext.container)
        details = fetchedDetails
        providers = fetchedProviders
        if fetchedDetails == nil, fetchedProviders.isEmpty,
           let error = await TmdbService.checkKey() {
            loadError = error.localizedDescription
        }
    }
}

struct FilmCard: View {
    let film: VodFilm
    /// Fixed width in horizontal rails; nil lets the card fill its
    /// grid column. The old card was always 120pt wide even in the
    /// two-column grid, leaving a strip of dead space down every
    /// column — the main reason the grid looked unfinished.
    var fixedWidth: CGFloat? = 120
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 6) {
                if let fixedWidth {
                    FilmPoster(film: film, width: fixedWidth, height: fixedWidth * 1.5)
                } else {
                    CachedPosterImage(urlString: film.posterURL)
                        .frame(maxWidth: .infinity)
                        .aspectRatio(2 / 3, contentMode: .fit)
                        .clipped()
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                }
                Text(film.title)
                    .font(.subheadline)
                    .fontWeight(.semibold)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                Text(filmMetaLine)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                // A fixed-height badge row, so cards with a badge
                // and cards without one end at the same height and
                // grid rows don't stagger.
                Group {
                    if film.isWebmOnly {
                        Text("WEBM only").badgePill(.orange)
                    } else if !film.isPlayable {
                        Text("No playable source").badgePill(.red)
                    } else {
                        Text("").badgePill(.clear)
                    }
                }
                .frame(height: 18, alignment: .leading)
            }
            .frame(width: fixedWidth, alignment: .leading)
        }
        .buttonStyle(.plain)
    }

    private var filmMetaLine: String {
        var parts: [String] = []
        // The episode label first: an episode's distinguisher
        // is its Sxx Eyy segment at the END of the title,
        // which the card's two-line title truncates away for
        // a long show name — five episodes of one show
        // rendered as five identical cards (Eric, Dec 8).
        // The meta line is one line and always fits, so the
        // episode is always visible there.
        if let episode = VodParser.episodeLabel(in: film.title) {
            parts.append(episode)
        }
        if film.year > 0 { parts.append(String(film.year)) }
        if film.durationSec > 0 { parts.append(formatDuration(film.durationSec)) }
        if film.sources.count > 1 { parts.append("\(film.sources.count) sources") }
        return parts.isEmpty ? film.group : parts.joined(separator: " · ")
    }
}

/// A film's details, with Play in-app first. When a resume row exists
/// the viewer picks Resume (from the saved position) or From start.
///
/// Checkpoint 5: TMDB details (synopsis, cast, director, genres,
/// rating, poster) load cache-first when a key is saved in Settings;
/// Where to watch lists every enabled provider, grouped by category,
/// linking to the service itself; "You might also like" mixes TMDB
/// recommendations with library titles sharing genres/decade and is
/// hidden entirely when there is nothing related. Nothing is faked:
/// with no key, the view says so and shows the playlist data alone.
struct FilmDetailView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Query private var resumes: [VodResume]
    @Query(sort: \UserPlaylist.createdAt) private var playlists: [UserPlaylist]
    @Query(sort: \OnDemandSource.createdAt) private var archiveSources: [OnDemandSource]
    @Query(sort: \ViewingProfile.createdAt) private var profiles: [ViewingProfile]

    let film: VodFilm

    @AppStorage(AppSettingsKey.showTmdbDetails) private var showTmdbDetails: Bool = true
    @AppStorage(AppSettingsKey.showWhereToWatch) private var showWhereToWatch: Bool = true

    @State private var showPlayer = false
    @State private var playFrom: Double? = nil
    /// The source tapped in the playable-sources section below,
    /// tried first by the player; nil for the ordinary Play /
    /// Resume buttons (the film's ranked order).
    @State private var preferredSourceURL: String? = nil
    @State private var tmdbDetails: TmdbDetails?
    @State private var watchProviders: [WatchProviderEntry] = []
    @State private var relatedTitles: [TmdbTitle] = []
    @State private var tmdbLoaded = false
    /// Last 4 of the key the TMDB load above ran with. The load
    /// re-runs when the key changes, so saving a key after opening
    /// a film still takes effect without reopening the film.
    @State private var tmdbLoadedForKey: String?
    /// Why TMDB gave nothing back, when a key is saved — e.g. the
    /// saved key is rejected (401). Shown plainly; nil means no
    /// failure was found. Never contains the key itself.
    @State private var tmdbError: String?
    @State private var selectedRelatedFilm: VodFilm?

    /// Live VPN state, for the lock shown when every source of
    /// this film is VPN-only and no VPN is detected.
    @StateObject private var vpnMonitor = VpnMonitor.shared
    /// The shared film player, for the minimize behaviour below.
    @EnvironmentObject private var vodPlayer: VodPlayerViewModel

    /// True when every source of this film comes from a VPN-only
    /// playlist and no VPN is detected: the film is shown locked
    /// and its Play buttons are replaced by a plain message. A film
    /// with any unlocked source (another playlist, an Archive /
    /// API source, or a legacy source with no playlist) is not
    /// locked — the player tries the unlocked sources.
    private var isVpnLocked: Bool {
        !film.sources.isEmpty && film.sources.allSatisfy { source in
            guard !source.playlistSlug.isEmpty,
                  let playlist = playlists.first(where: { $0.slug == source.playlistSlug })
            else { return false }
            return playlist.vpnOnly && !vpnMonitor.isVpnDetected
        }
    }

    private var resume: VodResume? {
        let key = film.key
        return resumes.first { $0.key == key }
    }

    /// TMDB poster wins when one is cached; otherwise the playlist poster.
    private var posterURL: String {
        if let tmdb = tmdbDetails?.posterURL, !tmdb.isEmpty { return tmdb }
        return film.posterURL
    }

    /// The active profile: profiles share the playlists, a profile
    /// only decides which sources are switched on for it.
    private var activeProfile: ViewingProfile? {
        ProfileStore.activeProfile(profiles: profiles)
    }

    /// Ids of the On Demand sources switched on — VOD playlist
    /// slugs plus Archive / API source ids — the same rule as the
    /// catalog: a related title whose only sources are switched
    /// off is not offered here, and the player never tries those
    /// files. Profile-aware: the active profile's map wins.
    private var enabledSourceIds: Set<String> {
        Set(playlists.filter { ProfileStore.isPlaylistEnabled($0, profile: activeProfile) && $0.kind.isVod }.map(\.slug))
            .union(archiveSources.filter {
                ProfileStore.isSourceEnabled(id: $0.id, fallback: $0.isEnabled, profile: activeProfile)
            }.map(\.id))
    }

    /// The related items, computed ONCE per (film,
    /// recommendations, enabled sources) by the background
    /// RelatedFilmsStore and cached here (see
    /// RelatedFilms.swift). This used to be a computed
    /// property over an @Query of EVERY stored film: body
    /// re-filtered the whole library — decoding every film's
    /// sources, calling the string-matching mediaKind getter
    /// per film — on every evaluation, which the Dec 8 Time
    /// Profiler export priced at 7,396ms of main thread in a
    /// 38s run, the app's single biggest main-thread cost.
    /// Body now only renders this cache.
    @State private var relatedCache: [RelatedItem] = []

    /// What the related computation last ran for: this film,
    /// the TMDB recommendations' identity, and the enabled
    /// source set. The .task(id:) below re-runs when it
    /// changes (recommendations landing is the usual cause).
    private var relatedTaskKey: String {
        let tmdb = relatedTitles.map { "\($0.id)" }.joined(separator: ",")
        let sources = enabledSourceIds.sorted().joined(separator: ",")
        return "\(film.key)|\(tmdb)|\(sources)"
    }

    private var hasTmdbKey: Bool { KeychainHelper.tmdbAPIKey != nil }

    var body: some View {
        NavigationStack {
            List {
                detailSection
                librarySourcesSection
                if resume != nil {
                    removeFromContinueWatchingSection
                }
                if showWhereToWatch {
                    whereToWatchSection
                }
                if !relatedCache.isEmpty {
                    relatedSection
                }
                sourcesSection
            }
            .navigationTitle(film.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
            .task { await loadTmdb() }
            .task(id: relatedTaskKey) { await computeRelated() }
            .sheet(item: $selectedRelatedFilm) { related in
                FilmDetailView(film: related)
            }
            .fullScreenCover(isPresented: $showPlayer) {
                // One routing decision (PlaybackRouting): a
                // film whose session routes to VLC (its best
                // playable source is an MKV / TS / AVI / MPEG /
                // WEBM file) opens the VLC player; anything
                // else opens the AVPlayer player, with its
                // AirPlay and mini-player.
                if PlaybackRouting.sessionEngine(sources: film.sources, preferredSourceURL: preferredSourceURL) == .vlc {
                    VlcPlayerView(film: film, resumeFrom: playFrom, preferredSourceURL: preferredSourceURL)
                } else {
                    VodPlayerView(film: film, resumeFrom: playFrom, preferredSourceURL: preferredSourceURL)
                }
            }
            .onChange(of: showPlayer) { _, isPresented in
                // Minimized while playing: the cover went away
                // but the session is still live, so the detail
                // sheet goes away too and the On Demand catalog —
                // with its mini-player — is what the user lands
                // on. Stopped or failed: the session is over, so
                // the detail sheet stays, with Play to start again.
                if !isPresented, vodPlayer.isActive {
                    dismiss()
                }
            }
        }
    }

    /// The first section — header, TMDB details, warnings, and
    /// Play. Split out of `body` so the type checker sees each
    /// piece on its own (Xcode: "unable to type-check this
    /// expression in reasonable time" at the old single body).
    /// No layout or behaviour change.
    private var detailSection: some View {
        Section {
            filmHeaderView
            tmdbDetailsView
            playActionsView
        }
    }

    /// Remove this film from Continue Watching, without
    /// removing the film from the library: only its resume row
    /// (and any Recently Watched row for the same key) is
    /// deleted, so the film stays in All titles and the rails.
    private var removeFromContinueWatchingSection: some View {
        Section {
            Button(role: .destructive) {
                RecentlyWatchedStore.remove(key: film.key, from: modelContext)
                dismiss()
            } label: {
                Label("Remove from Continue Watching", systemImage: "trash")
            }
        } footer: {
            Text("Removes this film from Continue Watching. The film stays in the library.")
        }
    }

    private var filmHeaderView: some View {
        HStack(spacing: 12) {
            FilmPosterURL(urlString: posterURL, width: 90, height: 135)
            VStack(alignment: .leading, spacing: 4) {
                Text(film.title).font(.headline)
                if film.year > 0 {
                    Text(String(film.year))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Text(film.group)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                if film.durationSec > 0 {
                    Text(formatDuration(film.durationSec))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                if let rating = tmdbDetails?.voteAverage, rating > 0 {
                    Text(String(format: "★ %.1f on TMDB", rating))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    @ViewBuilder
    private var tmdbDetailsView: some View {
        if showTmdbDetails, let details = tmdbDetails {
            if let overview = details.overview, !overview.isEmpty {
                Text(overview).font(.subheadline)
            }
            if !details.genresList.isEmpty {
                Text(details.genresList.joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let director = details.director {
                Text("Directed by \(director)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if !details.topCast.isEmpty {
                Text("Cast: \(details.topCast.joined(separator: ", "))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } else if showTmdbDetails, tmdbLoaded, !hasTmdbKey {
            Text("Add a TMDB API key in Settings → TMDB API key for a synopsis, cast, and where to watch.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        if showTmdbDetails, let tmdbError {
            Text(tmdbError)
                .font(.caption)
                .foregroundStyle(.red)
            Button("Try again") {
                Task {
                    tmdbLoaded = false
                    await loadTmdb()
                }
            }
            .font(.caption)
        }
    }

    @ViewBuilder
    private var playActionsView: some View {
        // The not-playable note, derived from ALL the film's
        // sources (see FilmPlayabilityNote): it names the
        // formats actually present — a WEBM+MKV film says both,
        // an MKV-only film says MKV. (It used to be a hard-coded
        // "(WEBM only)" string whatever the sources were.)
        if let note = FilmPlayabilityNote.text(sources: film.sources) {
            Label(note, systemImage: "exclamationmark.triangle")
                .font(.subheadline)
                .foregroundStyle(.orange)
        }
        if !film.isPlayable {
            Label("No playable source — this title has no video file saved.", systemImage: "exclamationmark.triangle")
                .font(.subheadline)
                .foregroundStyle(.red)
        }
        if isVpnLocked {
            Label(VpnMonitor.vpnRestrictedMessage, systemImage: "lock.fill")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        } else if film.isPlayableInApp {
            if let resume {
                Button {
                    preferredSourceURL = nil
                    playFrom = resume.positionSeconds
                    showPlayer = true
                } label: {
                    Label("Resume — \(formatDuration(Int(resume.durationSeconds - resume.positionSeconds))) left", systemImage: "play.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                Button {
                    preferredSourceURL = nil
                    playFrom = nil
                    showPlayer = true
                } label: {
                    Label("From start", systemImage: "arrow.counterclockwise")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            } else {
                Button {
                    preferredSourceURL = nil
                    playFrom = nil
                    showPlayer = true
                } label: {
                    Label("Play", systemImage: "play.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
            }
        }
        if film.sources.count > 1 {
            Text("\(film.sources.count) sources — the player tries them in order if one fails.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var relatedSection: some View {
        Section("You might also like") {
            ForEach(relatedCache) { item in
                relatedRow(item)
            }
        }
    }

    @ViewBuilder
    private func relatedRow(_ item: RelatedItem) -> some View {
        Button {
            if let film = item.libraryFilm {
                selectedRelatedFilm = film
            }
        } label: {
            HStack(spacing: 12) {
                FilmPosterURL(urlString: item.posterURL, width: 45, height: 68)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title).font(.subheadline)
                    Text(item.subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if item.libraryFilm != nil {
                    Text("In library")
                        .font(.caption2)
                        .bold()
                        .foregroundStyle(.secondary)
                }
            }
        }
        .buttonStyle(.plain)
        .disabled(item.libraryFilm == nil)
    }

    /// The film's OWN sources — the section Where to watch
    /// never had. Every source on a switched-on, non-VPN-locked
    /// playlist is listed (see LibrarySources.rows): a natively
    /// playable one gets a "Play — <playlist>" row (tapping it
    /// plays THAT source first; the player's ranked order
    /// remains the fallback order), and an unplayable one gets a
    /// visible row naming the playlist and format with a plain
    /// "Can't play on iPhone" label and no Play action — so a
    /// film whose only sources are WEBM/MKV still shows its
    /// sources instead of presenting as if it had none.
    /// VPN-locked sources are left out, as before — the detail
    /// already shows the lock message for the all-locked case.
    @ViewBuilder
    private var librarySourcesSection: some View {
        let vpnLockedSlugs: Set<String> = vpnMonitor.isVpnDetected
            ? []
            : Set(playlists.filter { $0.vpnOnly }.map(\.slug))
        let rows = LibrarySources.rows(
            sources: film.sources, enabledSourceIds: enabledSourceIds,
            vpnLockedSlugs: vpnLockedSlugs)
        if !rows.isEmpty {
            Section("From your library") {
                ForEach(rows, id: \.url) { row in
                    if row.isPlayable, let source = film.sources.first(where: { $0.url == row.url }) {
                        Button {
                            preferredSourceURL = source.url
                            playFrom = resume?.positionSeconds
                            showPlayer = true
                        } label: {
                            HStack {
                                Label("Play — \(sourceLabel(for: source))", systemImage: "play.circle.fill")
                                Spacer()
                                Text(source.format.uppercased())
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    } else if let source = film.sources.first(where: { $0.url == row.url }) {
                        HStack {
                            Label(sourceLabel(for: source), systemImage: "film")
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text("\(FilmPlayabilityNote.displayName(for: row.format)) · Can't play on iPhone")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }

    /// The display name for one of the film's sources: its
    /// playlist's name, falling back to the URL's host.
    private func sourceLabel(for source: VodFilmSource) -> String {
        if !source.playlistSlug.isEmpty,
           let playlist = playlists.first(where: { $0.slug == source.playlistSlug }) {
            return playlist.name
        }
        if let host = URL(string: source.url)?.host, !host.isEmpty { return host }
        return "Library source"
    }

    private var sourcesSection: some View {
        Section("Sources") {
            ForEach(film.sources, id: \.url) { source in
                HStack {
                    Text(source.format.uppercased())
                        .font(.caption)
                        .bold()
                    Text(source.url)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
        }
    }

    // MARK: - Where to watch

    /// Always expanded: every provider group and enabled provider
    /// visible on open, no expander, no "+N more". No provider data
    /// means an honest line in the open section. In-app Play is
    /// first (above); this is secondary, labelled "Also available on…".
    @ViewBuilder
    private var whereToWatchSection: some View {
        if !hasTmdbKey {
            Section("Where to watch") {
                Text("Add a TMDB API key in Settings → TMDB API key to see where this title streams, rents, or is free.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } else if let tmdbError {
            Section("Where to watch") {
                Text(tmdbError)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        } else if tmdbLoaded, watchProviders.isEmpty {
            Section("Where to watch") {
                Text("TMDB has no streaming, rental, or purchase listing for this title.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } else {
            Section("Where to watch") {
                Text("Also available on… — each link opens the service itself (its title search).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            // One real section per type — Free, Ads, Subscription,
            // Rent, Buy — instead of one flat list with bold
            // category rows. A provider in more than one category
            // appears under each one it actually offers, labelled
            // by that section's header.
            ForEach(groupedProviders, id: \.category) { group in
                Section {
                    ForEach(group.entries) { entry in
                        providerRow(entry)
                    }
                } header: {
                    Text(group.category.rawValue)
                }
            }
        }
    }

    /// Providers grouped by type, in the canonical order Free,
    /// Ads, Subscription, Rent, Buy, Other (see
    /// WatchProviderCategory). A provider in more than one
    /// category appears once per category it actually offers.
    private var groupedProviders: [(category: WatchProviderCategory, entries: [WatchProviderEntry])] {
        let grouped = Dictionary(grouping: watchProviders, by: { WatchProviderCategory.canonical($0.category) })
        return WatchProviderCategory.ordered.compactMap { category in
            guard let entries = grouped[category] else { return nil }
            return (category: category, entries: entries.sorted { ($0.provider.displayPriority ?? 99) < ($1.provider.displayPriority ?? 99) })
        }
    }

    @ViewBuilder
    private func providerRow(_ entry: WatchProviderEntry) -> some View {
        let serviceURL = WatchProviders.serviceURL(for: entry.provider, title: film.title)
        let fallbackURL = tmdbDetails.map { WatchProviders.tmdbWatchURL(tmdbId: $0.id, mediaKind: film.mediaKind) } ?? nil
        HStack(spacing: 10) {
            if !entry.provider.logoURL.isEmpty {
                CachedPosterImage(urlString: entry.provider.logoURL, width: 32, height: 32, cornerRadius: 6)
            }
            Text(entry.provider.providerName)
                .font(.subheadline)
            Spacer()
            if let url = serviceURL {
                Link("Open", destination: url)
            } else if let url = fallbackURL {
                Link("Open via TMDB", destination: url)
            }
        }
    }

    // MARK: - You might also like

    private struct RelatedItem: Identifiable {
        var id: String { title + String(year) }
        let title: String
        let year: Int
        let posterURL: String
        let subtitle: String
        let libraryFilm: VodFilm?
    }

    /// Compute the related items once, in the detail's task
    /// (see relatedTaskKey): TMDB recommendations first, then
    /// library titles sharing the genre group or decade. A
    /// TMDB title already in the library is shown once, as
    /// the library film (so it can be played in-app). The
    /// library scan itself runs on the background
    /// RelatedFilmsStore over light values (see
    /// RelatedFilms.swift); only the handful of films the
    /// finished items point at are materialised here, by key.
    private func computeRelated() async {
        let target = RelatedTargetValue(
            key: film.key, kind: film.mediaKind, group: film.group, year: film.year)
        let tmdbKeys = Set(relatedTitles.map {
            VodParser.mergeKey(title: $0.displayTitle, year: $0.year)
        })
        let result = await RelatedFilmsStores.store(for: modelContext.container)
            .compute(target: target, enabledSourceIds: enabledSourceIds, tmdbKeys: tmdbKeys)
        if Task.isCancelled { return }
        let neededKeys = Set(result.matchesByKey.keys)
            .union(result.related.prefix(8).map(\.key))
        let filmsByKey = Dictionary(uniqueKeysWithValues:
            FilmCatalog.fetchByKeys(Array(neededKeys), in: modelContext).map { ($0.key, $0) })

        var out: [RelatedItem] = []
        var seenKeys: Set<String> = [film.key]
        for title in relatedTitles.prefix(8) {
            let key = VodParser.mergeKey(title: title.displayTitle, year: title.year)
            if let value = result.matchesByKey[key], let library = filmsByKey[value.key] {
                guard !seenKeys.contains(library.key) else { continue }
                seenKeys.insert(library.key)
                out.append(RelatedItem(title: value.title, year: value.year, posterURL: value.posterURL, subtitle: value.group, libraryFilm: library))
            } else {
                let subtitle = title.year > 0 ? String(title.year) : "TMDB"
                out.append(RelatedItem(title: title.displayTitle, year: title.year, posterURL: title.posterURL, subtitle: subtitle, libraryFilm: nil))
            }
        }
        for value in result.related.prefix(8) where !seenKeys.contains(value.key) {
            seenKeys.insert(value.key)
            let subtitle = value.year > 0 ? "\(value.year) · \(value.group)" : value.group
            out.append(RelatedItem(title: value.title, year: value.year, posterURL: value.posterURL, subtitle: subtitle, libraryFilm: filmsByKey[value.key]))
            if out.count >= 10 { break }
        }
        relatedCache = out
    }

    // MARK: - Loading

    private func loadTmdb() async {
        // Reload when the saved key changes: a film opened before
        // the key was saved must not stay empty for this view's
        // lifetime, and a failed attempt must not poison a later
        // attempt with a different key.
        let keyNow = KeychainHelper.tmdbAPIKeyLastFour
        guard !(tmdbLoaded && tmdbLoadedForKey == keyNow) else { return }
        tmdbLoaded = true
        tmdbLoadedForKey = keyNow
        tmdbError = nil
        async let details = TmdbService.details(title: film.title, year: film.year, mediaKind: film.mediaKind, container: modelContext.container)
        async let providers = TmdbService.watchProviders(title: film.title, year: film.year, mediaKind: film.mediaKind, container: modelContext.container)
        async let recommendations = TmdbService.recommendations(title: film.title, year: film.year, mediaKind: film.mediaKind, container: modelContext.container)
        tmdbDetails = await details
        watchProviders = await providers
        relatedTitles = await recommendations
        // A key is saved but nothing came back at all: find out why
        // instead of silently showing playlist data alone. The
        // usual cause is a rejected key (401) — e.g. the v4 read
        // token pasted instead of the v3 API key.
        if hasTmdbKey, tmdbDetails == nil, watchProviders.isEmpty, relatedTitles.isEmpty,
           let error = await TmdbService.checkKey() {
            tmdbError = error.localizedDescription
        }
    }
}

private extension TmdbDetails {
    var genresList: [String] { (genres ?? []).map(\.name) }
}

// MARK: - YouTube & Vimeo cards (Checkpoint 7)

struct ImportedVideoCard: View {
    let video: ImportedVideo
    /// Fixed width in the horizontal rail; nil lets the card fill
    /// its grid column, like FilmCard.
    var fixedWidth: CGFloat? = 120
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 6) {
                if let fixedWidth {
                    FilmPosterURL(urlString: video.posterURL, width: fixedWidth, height: 68)
                } else {
                    CachedPosterImage(urlString: video.posterURL)
                        .frame(maxWidth: .infinity)
                        .aspectRatio(16 / 9, contentMode: .fit)
                        .clipped()
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                }
                Text(video.title)
                    .font(.subheadline)
                    .fontWeight(.semibold)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                Text(videoMetaLine)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(width: fixedWidth, alignment: .leading)
        }
        .buttonStyle(.plain)
    }

    private var videoMetaLine: String {
        var parts = [video.platform.label]
        if video.durationSec > 0 { parts.append(formatDuration(video.durationSec)) }
        if !video.playlistTitle.isEmpty { parts.append(video.playlistTitle) }
        return parts.joined(separator: " · ")
    }
}

/// An imported video's details: Play in the native player (the
/// stream is resolved fresh at play time), or Remove it from the
/// library. The stream itself is never stored — only the video's
/// metadata — because direct stream links expire. When the video
/// was stopped part-way through, the viewer picks Resume (from
/// the saved position) or From start (which clears the saved
/// position), the same choice a library film offers.
struct ImportedVideoDetailView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Query private var resumes: [VodResume]

    let video: ImportedVideo
    /// Called with the video when the viewer taps Play.
    let onPlay: (ImportedVideo) -> Void

    /// This video's saved position, if it was stopped part-way
    /// through — the VodResume row for the video's key.
    private var resume: VodResume? {
        let key = video.key
        return resumes.first { $0.key == key }
    }

    /// Delete this video's resume row, if any. "From start"
    /// clears it, and removing the video takes its row with it —
    /// a row for a deleted video would otherwise sit in the
    /// store, invisible but never cleaned up.
    private func deleteResumeRow() {
        let key = video.key
        if let existing = try? modelContext.fetch(FetchDescriptor<VodResume>(
            predicate: #Predicate { $0.key == key }
        )).first {
            modelContext.delete(existing)
            try? modelContext.save()
        }
    }

    var body: some View {
        NavigationStack {
            List {
                headerSection
                if resume != nil {
                    removeFromContinueWatchingSection
                }
                removeSection
            }
            .navigationTitle(video.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
        }
    }

    /// Poster, title, platform, duration, Play button, and the
    /// open-on-platform link. Split out of `body` so the type
    /// checker sees each piece on its own — the same class of
    /// large-expression problem as OnDemandView.body above.
    /// No layout or behaviour change.
    private var headerSection: some View {
        Section {
            HStack(spacing: 12) {
                FilmPosterURL(urlString: video.posterURL, width: 90, height: 68)
                VStack(alignment: .leading, spacing: 4) {
                    Text(video.title).font(.headline)
                    Text(video.platform.label)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    if video.durationSec > 0 {
                        Text(formatDuration(video.durationSec))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    if !video.playlistTitle.isEmpty {
                        Text("From \(video.playlistTitle)")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            playActionsView
            Text("Plays in the native player, through the local proxy on this device. The stream is resolved fresh each time you press Play. If YouTube won't give the native player a stream, a YouTube video falls back to YouTube's privacy-enhanced embed instead. Where you left off is saved about once a second while the native player is playing, so a video stopped halfway shows up in Continue Watching.")
                .font(.caption)
                .foregroundStyle(.secondary)
            if let url = URL(string: video.watchURL) {
                Link("Open on \(video.platform.label)", destination: url)
                    .font(.subheadline)
            }
        }
    }

    /// Play, or Resume / From start when a saved position
    /// exists. Resume plays from the saved position (the player
    /// reads the row itself); From start deletes the row first,
    /// so the video starts at the beginning and the old position
    /// is gone.
    @ViewBuilder
    private var playActionsView: some View {
        if let resume {
            Button {
                dismiss()
                onPlay(video)
            } label: {
                Label("Resume — \(formatDuration(Int(resume.durationSeconds - resume.positionSeconds))) left", systemImage: "play.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            Button {
                deleteResumeRow()
                dismiss()
                onPlay(video)
            } label: {
                Label("From start", systemImage: "arrow.counterclockwise")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
        } else {
            Button {
                dismiss()
                onPlay(video)
            } label: {
                Label("Play", systemImage: "play.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
        }
    }

    /// Remove this video from Continue Watching, without
    /// removing the video from the library: only its resume row
    /// (and any Recently Watched row for the same key) is
    /// deleted. Distinct from "Remove this video" below, which
    /// deletes the video itself.
    private var removeFromContinueWatchingSection: some View {
        Section {
            Button(role: .destructive) {
                RecentlyWatchedStore.remove(key: video.key, from: modelContext)
                dismiss()
            } label: {
                Label("Remove from Continue Watching", systemImage: "trash")
            }
        } footer: {
            Text("Removes this video from Continue Watching. The video stays in your library.")
        }
    }

    private var removeSection: some View {
        Section {
            Button(role: .destructive) {
                deleteResumeRow()
                modelContext.delete(video)
                try? modelContext.save()
                dismiss()
            } label: {
                Label("Remove this video", systemImage: "trash")
            }
        }
    }
}

/// A poster from an arbitrary URL (TMDB or playlist), for detail rows
/// that need a poster without a VodFilm.
struct FilmPosterURL: View {
    let urlString: String
    let width: CGFloat
    let height: CGFloat

    var body: some View {
        CachedPosterImage(urlString: urlString, width: width, height: height)
    }
}

#Preview {
    OnDemandView()
        .environmentObject(PlayerViewModel())
        .environmentObject(VodPlayerViewModel())
        .environmentObject(AppPreload())
        .modelContainer(for: [UserPlaylist.self, OnDemandSource.self, Favorite.self, RecentlyWatched.self, VodResume.self, VodFilm.self, TmdbCacheEntry.self, WatchProviderPref.self, EpgProgramme.self, ImportedVideo.self, ViewingProfile.self], inMemory: true)
}

#endif // os(iOS)
